import Foundation

/// Token + cost split for one slice of usage (a period, a project, a delegation bucket…).
/// All counts are exact sums of the underlying events; `costUSD` adds ONLY events that
/// `Pricing` can price (API-equivalent list prices) and `unpricedCalls` counts the rest of
/// the billable providers, so a cost total is never silently a guess.
struct UsageBreakdown: Equatable {
    /// Input tokens that were neither cache reads nor cache writes.
    var freshInput = 0
    var output = 0
    var cacheRead = 0
    /// Cache writes with the 5-minute TTL (total writes minus the 1-hour share).
    var cacheWrite5m = 0
    var cacheWrite1h = 0
    /// A SUBSET of `output` (thinking tokens); never add it to totals again.
    var reasoning = 0
    var calls = 0
    /// Calls whose output is estimated (a floor): totals including them should show "~".
    var estimatedCalls = 0
    /// Sum of `Pricing.cost` over priced calls (API-equivalent USD).
    var costUSD = 0.0
    /// Claude Code / Codex calls `Pricing` cannot price (unknown model or provider not in
    /// the table). Local providers (Ollama, LM Studio) cost $0 and are NOT counted here.
    var unpricedCalls = 0

    var cacheWrite: Int { cacheWrite5m + cacheWrite1h }
    /// The headline total used elsewhere in the app: fresh input + output.
    var headlineTokens: Int { freshInput + output }
    /// Everything the model processed for these calls.
    var allTokens: Int { headlineTokens + cacheRead + cacheWrite }

    mutating func add(_ e: UsageEvent) { add(e, cost: Pricing.cost(of: e)) }

    /// Token fields and call counts only: no pricing, no unpriced count (`costUSD` stays 0).
    mutating func addTokens(_ e: UsageEvent) { add(e, cost: nil, priced: false) }

    /// `cost` precomputed by the caller (`Pricing.cost(of:)`) so one event feeding several
    /// breakdowns (project + branch) is priced once.
    mutating func add(_ e: UsageEvent, cost: Double?, priced: Bool = true) {
        let cw1h = min(max(e.cacheCreation1hTokens, 0), e.cacheCreationTokens)
        freshInput += e.inputTokens
        output += e.outputTokens
        cacheRead += e.cacheReadTokens
        cacheWrite5m += e.cacheCreationTokens - cw1h
        cacheWrite1h += cw1h
        reasoning += e.reasoningTokens
        calls += 1
        if e.tokenAccuracy == .estimated { estimatedCalls += 1 }
        guard priced else { return }
        if let c = cost {
            costUSD += c
        } else if e.provider == .claudeCode || e.provider == .codex {
            unpricedCalls += 1
        }
    }
}
