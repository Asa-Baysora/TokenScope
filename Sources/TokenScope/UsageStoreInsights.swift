import Foundation

// On-demand analytics over the live 28-day window (`events`). Everything here is computed
// when called — no timers, no publishing, no caches — from the sorted `events` array via
// `EventRange` binary search, so a view can call it from its body at O(slice) cost.
// Shadowed events are excluded everywhere (same rule as `events(in:)`).

struct ModelDelegation: Equatable {
    let model: String
    var main = UsageBreakdown()
    var subagent = UsageBreakdown()
}

/// Main-thread vs subagent usage for Claude Code (other providers have no such split).
struct DelegationSummary: Equatable {
    var main = UsageBreakdown()
    var subagent = UsageBreakdown()
    /// Sorted by total calls, descending.
    var byModel: [ModelDelegation] = []
    /// The model with the most main-thread calls (ties: more output tokens); the reference for
    /// the counterfactual below. nil when there are no main-thread calls.
    var mainModel: String?
    /// ESTIMATE, not an observation. nil when `mainModel` is unpriced, there are no (non-advisor)
    /// subagent calls, or any of those calls is unpriced (the two sides would not be comparable).
    var subagentCounterfactual: SubagentCounterfactual?
}

/// What the subagents' own calls would have cost had they run at the main model's API list rates,
/// next to what the same tokens cost at the models that actually ran them (both list-price
/// estimates; nothing here is a bill). Advisor consults are excluded from BOTH sides: they are a
/// different model's side calls, and repricing them at the main model's rates is meaningless.
struct SubagentCounterfactual: Equatable {
    var calls = 0
    var atMainModelRates = 0.0
    var atOwnRates = 0.0
}

struct BranchUsage: Equatable {
    let branch: String          // "(no branch)" when the transcript line had none
    var usage = UsageBreakdown()
}

struct ProjectUsage: Equatable {
    let project: String         // ProjectResolver name; "(no project)" for events without a cwd
    var usage = UsageBreakdown()
    /// Sorted by calls, descending.
    var branches: [BranchUsage] = []
}

struct ActiveSession: Equatable, Identifiable {
    var id: String { "\(provider.rawValue):\(sessionId)" }
    let sessionId: String
    let provider: UsageOrigin
    let project: String?
    let branch: String?
    /// Most recent model used in the session.
    let lastModel: String
    /// Human title when known (`UsageStore.sessionNames`); nil otherwise (the UI owns fallbacks).
    let name: String?
    /// Display title, same fallback rule as the sessions list (`UsageStore.sessionTitle`); the
    /// "<project> · HH:mm" fallback uses the session's first event inside the queried span.
    var title = ""
    var freshTokens = 0         // input + output across the matching events
    var cacheTokens = 0         // cache reads + writes (shown only when the app-wide token definition includes cache)
    var estimatedCalls = 0      // calls whose output is estimated (a floor): totals show "~"
    var calls = 0
    var lastActivity: Date
}

struct AdvisorSummary: Equatable {
    /// Number of advisor consults (events whose model carries the " (advisor)" suffix).
    var consults = 0
    /// Where the consults were made. Advisor iteration events inherit the calling message's
    /// `isSubagent`, so a consult is counted in whichever thread made it.
    var inMainThread = 0
    var inSubagents = 0
    var usage = UsageBreakdown()
    /// Mean prompt size per consult: fresh input + cache read + cache write. nil with no consults.
    var averageContextTokens: Double?
    /// Consults per base model (advisor suffix stripped), descending.
    var byModel: [(model: String, consults: Int)] = []

    static func == (a: AdvisorSummary, b: AdvisorSummary) -> Bool {
        a.consults == b.consults && a.inMainThread == b.inMainThread && a.inSubagents == b.inSubagents && a.usage == b.usage && a.averageContextTokens == b.averageContextTokens
            && a.byModel.map(\.model) == b.byModel.map(\.model) && a.byModel.map(\.consults) == b.byModel.map(\.consults)
    }
}

extension UsageStore {
    static let noProjectLabel = "(no project)"
    static let noBranchLabel = "(no branch)"

    /// Non-shadowed events with `from <= timestamp < to` (binary-searched).
    func events(from: Date, to: Date) -> [UsageEvent] {
        let ev = events
        let lo = EventRange.firstIndex(in: ev, timestamp: { $0.timestamp }, atOrAfter: from)
        let hi = EventRange.firstIndex(in: ev, timestamp: { $0.timestamp }, atOrAfter: to)
        guard lo < hi else { return [] }
        return ev[lo..<hi].filter { !$0.shadowed }
    }

    // MARK: per-period totals

    func breakdown(in period: StatsPeriod, provider: UsageOrigin? = nil) -> UsageBreakdown {
        var b = UsageBreakdown()
        for e in events(in: period) where provider == nil || e.provider == provider { b.add(e) }
        return b
    }

    // MARK: previous period

    /// The window that sits "before" `period`, or nil when it is not fully inside the live
    /// window: Today → the same wall-clock span yesterday (`now` minus one CALENDAR day, clamped
    /// to yesterday's own bounds, so a 23/25-hour DST day neither overlaps today nor drifts an
    /// hour); 7 / 28 days → the immediately preceding window of equal length (ending where the
    /// current one starts). nil too when any part of the window lies before `eventsCutoff` or
    /// before ANY history watermark (Claude per root / floor, Codex): events below a watermark
    /// were folded out of the live window, so the comparison would be partial. The 28-day period
    /// therefore never has one.
    func previousPeriodRange(for period: StatsPeriod, now: Date = Date(),
                             calendar cal: Calendar = .current) -> DateInterval? {
        let dayStart = cal.startOfDay(for: now)
        let start = period == .today
            ? dayStart
            : (cal.date(byAdding: .day, value: -(period.days - 1), to: dayStart) ?? dayStart)
        let length = now.timeIntervalSince(start)
        guard length > 0 else { return nil }
        let prevStart: Date, prevEnd: Date
        if period == .today {
            guard let y = cal.date(byAdding: .day, value: -1, to: dayStart),
                  let sameClock = cal.date(byAdding: .day, value: -1, to: now) else { return nil }
            prevStart = y; prevEnd = min(max(sameClock, y), dayStart)
        } else {
            prevStart = start.addingTimeInterval(-length); prevEnd = start
        }
        guard prevStart >= HistoryFold.cutoff(now: now, calendar: cal), prevEnd > prevStart else { return nil }
        let watermark = ([historyCompleteThrough, codexHistoryCompleteThrough]
            + Array(rootHistoryCompleteThrough.values)).max() ?? .distantPast
        guard prevStart >= watermark else { return nil }
        return DateInterval(start: prevStart, end: prevEnd)
    }

    func previousPeriodTotals(for period: StatsPeriod, provider: UsageOrigin? = nil,
                              now: Date = Date(), calendar: Calendar = .current) -> UsageBreakdown? {
        guard let r = previousPeriodRange(for: period, now: now, calendar: calendar) else { return nil }
        var b = UsageBreakdown()
        for e in events(from: r.start, to: r.end) where provider == nil || e.provider == provider { b.add(e) }
        return b
    }

    /// Token totals of the previous window WITHOUT pricing (the summary comparison line only needs
    /// tokens; `previousPeriodTotals` prices every event and costs ~2x as much).
    func previousPeriodTokenTotals(for period: StatsPeriod, provider: UsageOrigin? = nil,
                                   now: Date = Date(), calendar: Calendar = .current) -> UsageBreakdown? {
        guard let r = previousPeriodRange(for: period, now: now, calendar: calendar) else { return nil }
        var b = UsageBreakdown()
        for e in events(from: r.start, to: r.end) where provider == nil || e.provider == provider { b.addTokens(e) }
        return b
    }

    // MARK: delegation

    func delegation(in period: StatsPeriod) -> DelegationSummary {
        var d = DelegationSummary()
        var models: [String: ModelDelegation] = [:]
        var mainCalls: [String: (calls: Int, out: Int)] = [:]
        let claude = events(in: period).filter { $0.provider == .claudeCode }
        for e in claude {
            var m = models[e.model] ?? ModelDelegation(model: e.model)
            if e.isSubagent { d.subagent.add(e); m.subagent.add(e) }
            else {
                d.main.add(e); m.main.add(e)
                // An advisor consult is a different model's side call, not "the model running the session".
                if e.model.hasSuffix(ClaudeTranscriptParser.advisorModelSuffix) { models[e.model] = m; continue }
                var c = mainCalls[e.model] ?? (0, 0); c.calls += 1; c.out += e.outputTokens; mainCalls[e.model] = c
            }
            models[e.model] = m
        }
        d.byModel = models.values.sorted {
            ($0.main.calls + $0.subagent.calls, $1.model) > ($1.main.calls + $1.subagent.calls, $0.model)
        }
        d.mainModel = mainCalls.max { a, b in (a.value.calls, a.value.out, b.key) < (b.value.calls, b.value.out, a.key) }?.key
        if let main = d.mainModel, let rates = Pricing.rates(forModel: main) {
            var c = SubagentCounterfactual()
            var unpriced = false
            for e in claude where e.isSubagent && !e.model.hasSuffix(ClaudeTranscriptParser.advisorModelSuffix) {
                guard let own = Pricing.cost(of: e) else { unpriced = true; break }
                c.calls += 1
                c.atOwnRates += own
                c.atMainModelRates += Pricing.cost(of: e, at: rates) ?? 0
            }
            if !unpriced, c.calls > 0 { d.subagentCounterfactual = c }
        }
        return d
    }

    // MARK: projects

    /// Usage per resolved project (git root; see `ProjectResolver`), with a per-branch split.
    /// Sorted by cost then tokens, descending, ties by name.
    func projects(in period: StatsPeriod, provider: UsageOrigin? = nil) -> [ProjectUsage] {
        var by: [String: ProjectUsage] = [:]
        var branches: [String: [String: BranchUsage]] = [:]
        for e in events(in: period) where provider == nil || e.provider == provider {
            let cost = Pricing.cost(of: e)    // once per event, shared by the project and branch rows
            let name = e.projectName ?? Self.noProjectLabel
            by[name, default: ProjectUsage(project: name)].usage.add(e, cost: cost)
            let bn = e.gitBranch ?? Self.noBranchLabel
            branches[name, default: [:]][bn, default: BranchUsage(branch: bn)].usage.add(e, cost: cost)
        }
        return by.values.map { p -> ProjectUsage in
            var p = p
            p.branches = (branches[p.project] ?? [:]).values.sorted { ($0.usage.calls, $1.branch) > ($1.usage.calls, $0.branch) }
            return p
        }.sorted { ($0.usage.costUSD, $0.usage.allTokens, $1.project) > ($1.usage.costUSD, $1.usage.allTokens, $0.project) }
    }

    /// The single biggest named project by tokens (`includeCache` = the app-wide token definition),
    /// without building per-project breakdowns: one dictionary pass, cheap enough for the summary
    /// page (the full `projects(in:)` costs several times more — measured ~4.7x — and is only needed by the Projects drill-in).
    func topProject(in period: StatsPeriod, includeCache: Bool) -> (project: String, tokens: Int, estimatedCalls: Int)? {
        var by: [String: (tokens: Int, estimated: Int)] = [:]
        for e in events(in: period) {
            guard let name = e.projectName, !name.isEmpty else { continue }
            // One hash per event: mutate in place instead of get + set.
            by[name, default: (0, 0)].tokens += e.inputTokens + e.outputTokens
                + (includeCache ? e.cacheReadTokens + e.cacheCreationTokens : 0)
            if e.tokenAccuracy == .estimated { by[name, default: (0, 0)].estimated += 1 }
        }
        return by.max { ($0.value.tokens, $1.key) < ($1.value.tokens, $0.key) }
            .map { ($0.key, $0.value.tokens, $0.value.estimated) }
    }

    // MARK: active sessions

    /// Sessions with any non-shadowed event at or after `cutoff` (e.g. `Date() - 15*60`),
    /// newest activity first. Only the tail of `events` after the binary-searched start is read.
    func activeSessions(since cutoff: Date) -> [ActiveSession] {
        let ev = events
        let lo = EventRange.firstIndex(in: ev, timestamp: { $0.timestamp }, atOrAfter: cutoff)
        var by: [String: ActiveSession] = [:]
        var firsts: [String: UsageEvent] = [:]
        for e in ev[lo...] where !e.shadowed {
            guard let sid = e.sessionId else { continue }
            let key = "\(e.provider.rawValue):\(sid)"
            if firsts[key] == nil { firsts[key] = e }
            var s = by[key] ?? ActiveSession(sessionId: sid, provider: e.provider, project: e.projectName,
                                             branch: e.gitBranch, lastModel: e.model,
                                             name: sessionNames[sid], lastActivity: e.timestamp)
            s.freshTokens += e.inputTokens + e.outputTokens
            s.cacheTokens += e.cacheReadTokens + e.cacheCreationTokens
            if e.tokenAccuracy == .estimated { s.estimatedCalls += 1 }
            s.calls += 1
            if e.timestamp >= s.lastActivity {
                s.lastActivity = e.timestamp
                s = ActiveSession(sessionId: s.sessionId, provider: s.provider, project: s.project ?? e.projectName,
                                  branch: e.gitBranch ?? s.branch, lastModel: e.model, name: s.name,
                                  freshTokens: s.freshTokens, cacheTokens: s.cacheTokens,
                                  estimatedCalls: s.estimatedCalls, calls: s.calls, lastActivity: e.timestamp)
            }
            by[key] = s
        }
        return by.map { key, s -> ActiveSession in
            var s = s
            if let first = firsts[key] { s.title = sessionTitle(for: s.sessionId, sample: first) }
            return s
        }.sorted { ($0.lastActivity, $0.id) > ($1.lastActivity, $1.id) }
    }

    // MARK: advisor

    func advisorTotals(in period: StatsPeriod) -> AdvisorSummary {
        var a = AdvisorSummary()
        var per: [String: Int] = [:]
        var context = 0
        for e in events(in: period) where e.model.hasSuffix(ClaudeTranscriptParser.advisorModelSuffix) {
            a.consults += 1
            if e.isSubagent { a.inSubagents += 1 } else { a.inMainThread += 1 }
            a.usage.add(e)
            context += e.inputTokens + e.cacheReadTokens + e.cacheCreationTokens
            per[Pricing.baseModelID(e.model), default: 0] += 1
        }
        if a.consults > 0 { a.averageContextTokens = Double(context) / Double(a.consults) }
        a.byModel = per.map { (model: $0.key, consults: $0.value) }.sorted { ($0.consults, $1.model) > ($1.consults, $0.model) }
        return a
    }
}
