import Foundation

/// Pure, fixture-based checks for `Pricing`. Build + run:
/// swiftc Sources/TokenScope/Models.swift Sources/TokenScope/ClaudeTranscriptParser.swift Sources/TokenScope/ProjectResolver.swift Sources/TokenScope/Pricing.swift tools/verify-pricing.swift -o /tmp/tokenscope-pricing-checks && /tmp/tokenscope-pricing-checks
@main
struct PricingChecks {
    static var failures = 0
    static func check(_ ok: Bool, _ msg: String) {
        if !ok { FileHandle.standardError.write(Data("FAIL: \(msg)\n".utf8)); failures += 1 }
    }
    static func near(_ a: Double?, _ b: Double, _ msg: String) {
        check(a != nil && abs(a! - b) < 1e-9, "\(msg): got \(String(describing: a)), want \(b)")
    }

    static func ev(_ model: String, input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0,
                   write1h: Int = 0, reasoning: Int = 0, provider: UsageOrigin = .claudeCode) -> UsageEvent {
        UsageEvent(timestamp: Date(timeIntervalSince1970: 1), provider: provider, source: .transcript, model: model,
                   sessionId: "s", projectName: nil, inputTokens: input, outputTokens: output,
                   cacheReadTokens: cacheRead, cacheCreationTokens: cacheWrite, reasoningTokens: reasoning,
                   cacheCreation1hTokens: write1h)
    }

    static func main() {
        // 1 MTok of each class at each model's rates (input / output / cache read / 5m write / 1h write).
        let M = 1_000_000
        let want: [(String, Double, Double, Double)] = [   // model, input, output, cacheRead
            ("claude-fable-5-2", 8, 40, 0.20), ("claude-fable-5-1", 10, 50, 0.25),
            ("claude-opus-5-5", 4, 20, 0.20), ("claude-opus-5", 5, 25, 0.50), ("claude-opus-4-8", 5, 25, 0.50),
            ("claude-sonnet-5-5", 2, 10, 0.10), ("claude-sonnet-5", 2, 10, 0.20)]
        for (m, i, o, r) in want {
            near(Pricing.cost(of: ev(m, input: M)), i, "\(m) input")
            near(Pricing.cost(of: ev(m, output: M)), o, "\(m) output")
            near(Pricing.cost(of: ev(m, cacheRead: M)), r, "\(m) cache read")
            near(Pricing.cost(of: ev(m, cacheWrite: M)), i * 1.25, "\(m) 5m write = 1.25x input")
            near(Pricing.cost(of: ev(m, cacheWrite: M, write1h: M)), i * 2, "\(m) 1h write = 2x input")
            near(Pricing.cost(of: ev(m, cacheWrite: M, write1h: M / 4)), i * 1.25 * 0.75 + i * 2 * 0.25, "\(m) mixed TTL split")
        }
        // Mixed call.
        near(Pricing.cost(of: ev("claude-opus-5-5", input: 1000, output: 2000, cacheRead: 50_000, cacheWrite: 10_000, write1h: 4_000)),
             (1000 * 4 + 2000 * 20 + 50_000 * 0.20 + 6_000 * 5 + 4_000 * 8) / 1e6, "opus 5.5 mixed call")
        // Reasoning is a subset of output: never added again.
        near(Pricing.cost(of: ev("claude-opus-5-5", output: 1000, reasoning: 800)), 1000 * 20 / 1e6, "reasoning not double counted")
        // The 1h share can never exceed the total write.
        near(Pricing.cost(of: ev("claude-opus-5-5", cacheWrite: 100, write1h: 9_999)), 100 * 8 / 1e6, "1h clamped to cache write")

        // Haiku 5.5: flat up to 100,000 prompt tokens, 5x on every class strictly above.
        near(Pricing.cost(of: ev("claude-haiku-5-5", input: 100_000, output: 1000)), (100_000 * 0.10 + 1000 * 0.50) / 1e6, "haiku at the threshold is flat")
        near(Pricing.cost(of: ev("claude-haiku-5-5", input: 100_001, output: 1000)), 5 * (100_001 * 0.10 + 1000 * 0.50) / 1e6, "haiku over the threshold is 5x")
        near(Pricing.cost(of: ev("claude-haiku-5-5", input: 10, output: 1000, cacheRead: 90_000, cacheWrite: 20_000)),
             5 * (10 * 0.10 + 1000 * 0.50 + 90_000 * 0.01 + 20_000 * 0.125) / 1e6, "tier counts cache tokens in the prompt")

        // Advisor events price as their base model; [1m] suffix and case are ignored.
        near(Pricing.cost(of: ev("claude-opus-5-5" + ClaudeTranscriptParser.advisorModelSuffix, input: M)), 4, "advisor priced as base")
        near(Pricing.cost(of: ev("Claude-Opus-5-5[1m]", input: M)), 4, "[1m] suffix + case")
        check(Pricing.baseModelID("claude-sonnet-5 (advisor)") == "claude-sonnet-5", "baseModelID")

        // Unpriced: unknown models, unvalidated 5-6 ids, older families, gateway ids, local models.
        for m in ["claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-4-5-20251001", "claude-3-5-sonnet",
                  "us.anthropic.claude-opus-5-5-v1:0", "qwen3:8b", ""] {
            check(Pricing.cost(of: ev(m, input: M)) == nil, "\(m) is unpriced")
        }
        // Non-Claude providers are never priced, even with a Claude-looking model name.
        for p in [UsageOrigin.ollama, .codex, .lmStudio] {
            check(Pricing.cost(of: ev("claude-opus-5-5", input: M, provider: p)) == nil, "\(p) never priced")
        }
        // Memoized lookups: repeat calls agree (hit and miss, nil cached), also from several threads.
        for m in ["Claude-Opus-5-5 (advisor)", "claude-opus-5-6", "qwen3:8b"] {
            check(Pricing.rates(forModel: m) == Pricing.rates(forModel: m) && Pricing.baseModelID(m) == Pricing.baseModelID(m),
                  "memo: \(m) stable across calls")
        }
        check(Pricing.rates(forModel: "claude-opus-5-5 (advisor)") == Pricing.table["claude-opus-5-5"]
              && Pricing.rates(forModel: "claude-opus-5-6") == nil, "memo: hit returns the table row, miss stays nil")
        var bad = 0
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 8) { i in
            for j in 0..<2_000 {
                let m = j % 3 == 0 ? "claude-opus-5-5" : "model-\(i)-\(j % 50)"
                if (Pricing.rates(forModel: m) != nil) != (j % 3 == 0) { lock.lock(); bad += 1; lock.unlock() }
            }
        }
        check(bad == 0, "memo: concurrent lookups stay correct")
        check(Pricing.asOf.count == 10, "asOf is an ISO date")
        print(failures == 0 ? "pricing checks passed" : "pricing checks FAILED: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
