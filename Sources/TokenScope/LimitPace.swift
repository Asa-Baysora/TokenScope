import Foundation

/// One poll result for one limit window.
struct LimitSample: Equatable {
    let at: Date
    /// 0…100 (the window's `utilization`).
    let utilization: Double
    /// The window's real reset time as reported by that poll.
    let resetsAt: Date?
}

/// Bounded in-memory history of one limit window (never persisted). Appended ONLY when
/// a poll returns — no timers. A reset (different `resetsAt`, or utilization falling)
/// starts a fresh history, so the ring never mixes two windows.
struct LimitSampleRing: Equatable {
    static let maxSamples = 360
    /// `resetsAt` values closer than this are the same window (the server's reset time jitters).
    static let resetJitter: TimeInterval = 60
    /// A utilization drop bigger than this (points) means the window reset.
    static let resetDrop = 1.0

    private(set) var samples: [LimitSample] = []

    mutating func append(_ s: LimitSample) {
        if let last = samples.last, Self.isReset(from: last, to: s) { samples.removeAll(keepingCapacity: true) }
        samples.append(s)
        if samples.count > Self.maxSamples { samples.removeFirst(samples.count - Self.maxSamples) }
    }

    static func isReset(from a: LimitSample, to b: LimitSample) -> Bool {
        if let ra = a.resetsAt, let rb = b.resetsAt, abs(ra.timeIntervalSince(rb)) > resetJitter { return true }
        return b.utilization < a.utilization - resetDrop
    }
}

/// Burn rate of one limit window and when it would hit 100%.
struct LimitPace: Equatable {
    /// Least-squares slope over the lookback, in percentage points per hour (> 0).
    let slopePerHour: Double
    /// Projected time utilization reaches 100% at the current slope (the last sample's
    /// time when already ≥ 100).
    let projectedFullAt: Date
    /// True when the projection lands before the window's `resetsAt` (i.e. the limit would
    /// actually bind); nil when the reset time is unknown.
    let reachesBeforeReset: Bool?

    /// Lookback for the slope and the minimum span the samples must cover.
    static let lookback: TimeInterval = 60 * 60
    static let minSpan: TimeInterval = 30 * 60
    static let minSamples = 3

    /// nil ("no projection") when: fewer than `minSamples` samples in the last hour, they
    /// cover less than 30 minutes, they span a reset (different `resetsAt` or a utilization
    /// drop), or the slope is ≤ 0 (idle / flat). `resetsAt` is the window's current reset time.
    static func project(samples: [LimitSample], resetsAt: Date?) -> LimitPace? {
        guard let newest = samples.max(by: { $0.at < $1.at }) else { return nil }
        let recent = samples.filter { $0.at >= newest.at.addingTimeInterval(-lookback) }
            .sorted { $0.at < $1.at }
        guard recent.count >= minSamples,
              let first = recent.first, newest.at.timeIntervalSince(first.at) >= minSpan else { return nil }
        for (a, b) in zip(recent, recent.dropFirst()) where LimitSampleRing.isReset(from: a, to: b) { return nil }

        // Least squares of utilization against hours since the first sample.
        let xs = recent.map { $0.at.timeIntervalSince(first.at) / 3600 }
        let ys = recent.map(\.utilization)
        let n = Double(recent.count)
        let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
        var sxx = 0.0, sxy = 0.0
        for i in xs.indices { sxx += (xs[i] - mx) * (xs[i] - mx); sxy += (xs[i] - mx) * (ys[i] - my) }
        guard sxx > 0 else { return nil }
        let slope = sxy / sxx
        guard slope > 0 else { return nil }

        let remaining = max(0, 100 - newest.utilization)
        let full = newest.at.addingTimeInterval(remaining / slope * 3600)
        return LimitPace(slopePerHour: slope, projectedFullAt: full,
                         reachesBeforeReset: resetsAt.map { full < $0 })
    }
}
