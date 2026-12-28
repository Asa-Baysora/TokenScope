import Foundation

/// Pure presentation logic for the pinned limit rail. The UI supplies only
/// windows that actually exist; this layer orders them and identifies the
/// nearest cap without reserving provider-specific holes.
enum LimitRailProvider: String, Equatable {
    case codex
    case claude
}

enum LimitRailPeriod: String, Equatable {
    case primary
    case secondary
}

enum LimitSeverity: Equatable {
    case healthy
    case warning
    case danger

    init(utilization: Double) {
        if utilization < 60 { self = .healthy }
        else if utilization <= 85 { self = .warning }
        else { self = .danger }
    }
}

struct LimitRailReading: Identifiable, Equatable {
    let id: String
    let provider: LimitRailProvider
    let period: LimitRailPeriod
    let label: String
    let utilization: Double
    let resetsAt: Date?
    /// The reading is old news: its source reported an error (expired cookie,
    /// 401/403, backoff) or its reset time already passed, so the percentage is
    /// the LAST value seen, not the current one. Render dimmed, never as live.
    var stale = false
    /// Short human reason for tooltips ("Session expired…"); nil when unknown.
    var staleNote: String? = nil
    /// Burn-rate projection (Claude windows only, from `LimitsManager.pace(for:)`); nil = no
    /// honest projection. Ignored while `stale`.
    var pace: LimitPace? = nil

    var severity: LimitSeverity { LimitSeverity(utilization: utilization) }
    var fraction: Double { min(max(utilization / 100, 0), 1) }
}

enum LimitRailPresentation {
    /// Codex comes first, then Claude; each provider's shorter/primary window
    /// comes first. Filtering before this call makes missing windows collapse
    /// naturally with no empty cells.
    static func ordered(_ readings: [LimitRailReading]) -> [LimitRailReading] {
        readings.sorted {
            let lhs = sortKey($0)
            let rhs = sortKey($1)
            return lhs == rhs ? $0.id < $1.id : lhs < rhs
        }
    }

    /// The one staleness rule shared by the rail and the menu-bar gauges: the
    /// source has an error, or the window's reset time is already in the past.
    static func isStale(resetsAt: Date?, sourceHasError: Bool, now: Date = Date()) -> Bool {
        if sourceHasError { return true }
        if let resetsAt, resetsAt <= now { return true }
        return false
    }

    /// Reset line under a rail cell: "resets in 1h 59m" under 24 h, otherwise
    /// "resets Fri 09:00" (weekday + local 24-hour time). `nil` date → "reset —".
    /// Locale/zone are injected so the checks are deterministic.
    static func resetText(_ date: Date?, now: Date = Date(),
                          calendar: Calendar = .current) -> String {
        guard let date else { return "reset —" }
        let secs = date.timeIntervalSince(now)
        if secs <= 0 { return "resetting" }
        if secs < 24 * 3600 {
            let mins = Int(secs / 60)
            return mins < 60 ? "resets in \(mins)m" : "resets in \(mins / 60)h \(mins % 60)m"
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "EEE HH:mm"
        return "resets " + f.string(from: date)
    }

    /// "→100% ~15:40" under a rail cell (local time; weekday + time when not today). nil when
    /// there is no pace or the reading is stale. `warn` = the projection lands before the reset,
    /// i.e. the limit would actually bind (the view colors it amber); otherwise it is informational.
    static func paceText(_ pace: LimitPace?, stale: Bool, now: Date = Date(),
                         calendar: Calendar = .current) -> (text: String, warn: Bool)? {
        guard !stale, let pace else { return nil }
        let warn = pace.reachesBeforeReset == true
        if pace.projectedFullAt <= now { return ("→100% now", warn) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        // Another day: weekday + time, without the "~" (a four-cell rail has ~85 pt per line).
        let sameDay = calendar.isDate(pace.projectedFullAt, inSameDayAs: now)
        f.dateFormat = sameDay ? "HH:mm" : "EEE HH:mm"
        return ("→100% " + (sameDay ? "~" : "") + f.string(from: pace.projectedFullAt), warn)
    }

    /// Ties intentionally keep the first display-ordered cell stable.
    /// Stale readings never win: an old percentage is not "nearest".
    static func nearestID(in readings: [LimitRailReading]) -> String? {
        ordered(readings.filter { !$0.stale }).reduce(nil as LimitRailReading?) { best, candidate in
            guard let best else { return candidate }
            return candidate.utilization > best.utilization ? candidate : best
        }?.id
    }

    private static func sortKey(_ reading: LimitRailReading) -> Int {
        let provider = reading.provider == .codex ? 0 : 2
        let period = reading.period == .primary ? 0 : 1
        return provider + period
    }
}
