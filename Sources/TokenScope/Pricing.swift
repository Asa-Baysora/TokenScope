import Foundation

/// API-equivalent LIST prices per million tokens (USD): what the same tokens would cost
/// on the pay-as-you-go API, NOT what a subscription charges. Pure and table-driven.
/// "Unpriced" (`nil`) beats a guess: any model not in `Pricing.table`, and every
/// non-Claude provider (local models cost $0 and are never priced from Claude's
/// table), returns nil.
///
/// The table was validated against Claude Code's own `{"type":"cost-state"}` lines
/// (per session × model, with the session's real 5m/1h cache-write split taken from
/// the transcripts); see `docs/REFERENCE.md` §7.8 for the validation table. Re-run that
/// check before adding a model or changing a rate.
struct ModelRates: Equatable {
    /// USD per million tokens.
    let input: Double
    let output: Double
    let cacheRead: Double
    /// Prompt-length tier: a CALL whose prompt (input + cache read + cache write
    /// tokens) is strictly over `longPromptThreshold` bills every token class at
    /// `longPromptMultiplier`×. nil = flat pricing.
    var longPromptThreshold: Int? = nil
    var longPromptMultiplier: Double = 1

    /// Cache writes: 5-minute TTL = 1.25× input, 1-hour TTL = 2× input.
    var cacheWrite5m: Double { input * 1.25 }
    var cacheWrite1h: Double { input * 2 }
}

enum Pricing {
    /// Date the list prices were last checked (ISO yyyy-MM-dd).
    static let asOf = "2026-12-24"

    /// Keyed by normalized model id (`baseModelID`). Only models that validated against
    /// Claude Code's cost-state are present; `claude-opus-5-6` / `claude-sonnet-5-6` and
    /// older families are deliberately absent (unpriced).
    static let table: [String: ModelRates] = [
        "claude-fable-5-2": ModelRates(input: 8, output: 40, cacheRead: 0.20),
        "claude-fable-5-1": ModelRates(input: 10, output: 50, cacheRead: 0.25),
        "claude-opus-5-5": ModelRates(input: 4, output: 20, cacheRead: 0.20),
        "claude-opus-5": ModelRates(input: 5, output: 25, cacheRead: 0.50),
        "claude-opus-4-8": ModelRates(input: 5, output: 25, cacheRead: 0.50),
        "claude-sonnet-5-5": ModelRates(input: 2, output: 10, cacheRead: 0.10),
        "claude-sonnet-5": ModelRates(input: 2, output: 10, cacheRead: 0.20),
        // Prompts over 100K tokens bill all classes at 5x (validated per call).
        "claude-haiku-5-5": ModelRates(input: 0.10, output: 0.50, cacheRead: 0.01,
                                       longPromptThreshold: 100_000, longPromptMultiplier: 5),
    ]

    /// Lowercased, minus the " (advisor)" suffix and any `[1m]`-style context suffix, so
    /// advisor events price as their base model.
    static func baseModelID(_ model: String) -> String {
        memo.base(model) { computeBaseModelID(model) }
    }

    private static func computeBaseModelID(_ model: String) -> String {
        var m = model.lowercased()
        if m.hasSuffix(ClaudeTranscriptParser.advisorModelSuffix) {
            m.removeLast(ClaudeTranscriptParser.advisorModelSuffix.count)
        }
        if let i = m.firstIndex(of: "[") { m = String(m[m.startIndex..<i]) }
        return m.trimmingCharacters(in: .whitespaces)
    }

    static func rates(forModel model: String) -> ModelRates? {
        memo.rates(model) { table[baseModelID(model)] }
    }

    /// Memo of the pure string functions above, keyed by the raw model string (lowercasing +
    /// trimming ran twice per event in the Projects drill-in). Their results depend only on the
    /// string and the static `table`, so nothing here can go stale across store changes. Lock
    /// protected (callers: main-thread views, parsers/tests on other threads); a few dozen
    /// distinct model strings in practice, cleared if a pathological feed ever exceeds the cap.
    private final class Memo {
        private let lock = NSLock()
        private var bases: [String: String] = [:]
        private var rateCache: [String: ModelRates?] = [:]
        private static let cap = 1_024

        func base(_ key: String, _ make: () -> String) -> String {
            lock.lock(); defer { lock.unlock() }
            if let v = bases[key] { return v }
            let v = make()
            if bases.count >= Self.cap { bases.removeAll() }
            bases[key] = v
            return v
        }

        func rates(_ key: String, _ make: () -> ModelRates?) -> ModelRates? {
            lock.lock()
            if let v = rateCache[key] { lock.unlock(); return v }
            lock.unlock()
            let v = make()   // outside the lock: `make` re-enters `base`
            lock.lock(); defer { lock.unlock() }
            if rateCache.count >= Self.cap { rateCache.removeAll() }
            rateCache[key] = .some(v)
            return v
        }
    }
    private static let memo = Memo()

    /// API-equivalent cost of one call, or nil ("unpriced"). Cache-write tokens are
    /// split by `cacheCreation1hTokens` (the remainder is 5-minute); events recorded
    /// before that field existed carry 0 and price as 5-minute writes (a floor).
    /// Output includes reasoning (a subset of output — never added again). An event
    /// whose output is `.estimated` yields a floor cost; callers should flag it with `~`.
    static func cost(of event: UsageEvent) -> Double? {
        guard event.provider == .claudeCode, let r = rates(forModel: event.model) else { return nil }
        return cost(of: event, at: r)
    }

    /// The event's tokens priced at `r` instead of its own model's rates (the
    /// "what if" arithmetic behind delegation counterfactuals). nil for non-Claude providers.
    static func cost(of event: UsageEvent, at r: ModelRates) -> Double? {
        guard event.provider == .claudeCode else { return nil }
        let cw1h = min(max(event.cacheCreation1hTokens, 0), event.cacheCreationTokens)
        let cw5m = event.cacheCreationTokens - cw1h
        var mult = 1.0
        if let t = r.longPromptThreshold,
           event.inputTokens + event.cacheReadTokens + event.cacheCreationTokens > t {
            mult = r.longPromptMultiplier
        }
        let usd = Double(event.inputTokens) * r.input
            + Double(event.outputTokens) * r.output
            + Double(event.cacheReadTokens) * r.cacheRead
            + Double(cw5m) * r.cacheWrite5m
            + Double(cw1h) * r.cacheWrite1h
        return usd * mult / 1_000_000
    }
}
