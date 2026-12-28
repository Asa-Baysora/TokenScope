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

/// What is wrong with a limit SOURCE (not with one window): set by the polling managers.
enum LimitSourceFault: Equatable {
    /// Cookie rejected / signed out / no org: nothing will work until the user reconnects.
    case authentication
    /// A poll failed for another reason (network, HTTP 5xx, bad payload). `backedOff` = the manager
    /// is in its failure-backoff state (several consecutive failures), not just one blip after wake.
    case failing(backedOff: Bool)
}

/// Why a rail reading is shown as old news. Each cause has its own wording and tap behavior.
enum LimitStaleCause: Equatable {
    case authentication   // "stale · reconnect", tap opens Settings → Connections
    case resetPassed      // "reset passed · awaiting update", nothing to reconnect, tap does nothing
    case updateFailed     // "last update failed" (after the manager's backoff threshold)

    var railLine: String {
        switch self {
        case .authentication: return "stale · reconnect"
        case .resetPassed: return "reset passed · awaiting update"
        case .updateFailed: return "last update failed"
        }
    }
    /// Tapping the cell opens Settings → Connections (where the error text lives).
    var opensConnections: Bool { self != .resetPassed }
}

struct LimitRailReading: Identifiable, Equatable {
    let id: String
    let provider: LimitRailProvider
    let period: LimitRailPeriod
    let label: String
    let utilization: Double
    let resetsAt: Date?
    /// The reading is old news (see `LimitStaleCause`): the percentage is the LAST value seen, not
    /// the current one. Render dimmed, never as live. nil = live.
    var staleCause: LimitStaleCause? = nil
    var stale: Bool { staleCause != nil }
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

    /// The one staleness rule shared by the rail and the menu-bar gauges. Order matters:
    /// 1. an authentication fault always wins (reconnect is the only fix);
    /// 2. a reset time in the past with no newer reading is "reset passed" (a local source has
    ///    nothing to reconnect; the next observation replaces it);
    /// 3. transient poll failures only count once the manager is in its failure-backoff state, so
    ///    one failed poll after wake does not gray the rail.
    static func staleCause(resetsAt: Date?, fault: LimitSourceFault?, now: Date = Date()) -> LimitStaleCause? {
        if fault == .authentication { return .authentication }
        if let resetsAt, resetsAt <= now { return .resetPassed }
        if fault == .failing(backedOff: true) { return .updateFailed }
        return nil
    }

    static func isStale(resetsAt: Date?, fault: LimitSourceFault?, now: Date = Date()) -> Bool {
        staleCause(resetsAt: resetsAt, fault: fault, now: now) != nil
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

    /// "→100% ~15:40" under a rail cell (local time; weekday + time when not today, date only when
    /// more than 6 days away so a weekday is never ambiguous). Shown ONLY when the projection lands
    /// before the window resets (`reachesBeforeReset == true`, i.e. the limit would actually bind);
    /// otherwise — after the reset, unknown reset, no pace, or a stale reading — nil: a moment that
    /// can never happen is not worth a line.
    static func paceText(_ pace: LimitPace?, stale: Bool, now: Date = Date(),
                         calendar: Calendar = .current) -> String? {
        guard !stale, let pace, pace.reachesBeforeReset == true else { return nil }
        if pace.projectedFullAt <= now { return "→100% now" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        if pace.projectedFullAt.timeIntervalSince(now) > 6 * 86400 {
            f.dateFormat = "d MMM"
            return "→100% " + f.string(from: pace.projectedFullAt)
        }
        // Another day: weekday + time, without the "~" (a four-cell rail has ~85 pt per line).
        let sameDay = calendar.isDate(pace.projectedFullAt, inSameDayAs: now)
        f.dateFormat = sameDay ? "HH:mm" : "EEE HH:mm"
        return "→100% " + (sameDay ? "~" : "") + f.string(from: pace.projectedFullAt)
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
