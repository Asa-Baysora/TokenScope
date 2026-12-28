import Foundation

/// Framework-free checks for Claude transcript accuracy rules. Run with:
/// swiftc Sources/TokenScope/Models.swift Sources/TokenScope/EventReconciler.swift Sources/TokenScope/ClaudeTranscriptParser.swift Sources/TokenScope/ProjectResolver.swift Sources/TokenScope/TranscriptIO.swift tools/verify-transcript.swift -o /tmp/tokenscope-transcript-checks && /tmp/tokenscope-transcript-checks
/// Launch-replay timing: tools/bench-transcript.swift (header has the build line).
/// Corpus sanity run (read-only, top-level *.jsonl of one directory; CORPUS_RECURSIVE=1 walks all):
///   /tmp/tokenscope-transcript-checks --corpus ~/.claude/projects/-Users-asalaws
@main
struct TranscriptChecks {
    static func expect(_ ok: Bool, _ msg: String) {
        if !ok { FileHandle.standardError.write(Data("FAIL: \(msg)\n".utf8)); exit(1) }
    }

    static func json(_ o: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: o)
    }

    static func line(id: String, req: String = "req_1", ts: String?, block: [String: Any],
                     stop: String? = nil, out: Int = 6, iterations: [[String: Any]]? = nil,
                     model: String = "claude-opus-4-7", extraUsage: [String: Any] = [:],
                     extraLine: [String: Any] = [:], cwd: String = "/tmp/proj",
                     inTokens: Int = 100, cacheRead: Int = 5000) -> Data {
        var usage: [String: Any] = ["input_tokens": inTokens, "output_tokens": out,
                                    "cache_read_input_tokens": cacheRead, "cache_creation_input_tokens": 200]
        for (k, v) in extraUsage { usage[k] = v }
        if let iterations { usage["iterations"] = iterations }
        var msg: [String: Any] = ["id": id, "model": model, "content": [block], "usage": usage]
        msg["stop_reason"] = stop as Any? ?? NSNull()
        var o: [String: Any] = ["type": "assistant", "sessionId": "s1", "requestId": req,
                                "cwd": cwd, "message": msg]
        for (k, v) in extraLine { o[k] = v }
        if let ts { o["timestamp"] = ts }
        return json(o)
    }

    static func main() throws {
        if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "--corpus" {
            corpus(CommandLine.arguments[2]); return
        }
        var p = ClaudeTranscriptParser()
        let mt = { Date(timeIntervalSince1970: 1_000) }
        let t1 = "2026-10-12T19:06:42.476Z", t2 = "2026-10-12T19:06:43.204Z", t3 = "2026-10-12T19:06:55.001Z"

        // 1. Unfinalized tool_use message across 3 lines (one block per line).
        let text = String(repeating: "a", count: 152)
        let input: [String: Any] = ["command": String(repeating: "x", count: 2000)]
        let inputChars = try JSONSerialization.data(withJSONObject: input,
                                                    options: [.withoutEscapingSlashes]).count
        let l1 = p.parse(line(id: "m1", ts: t1, block: ["type": "thinking", "thinking": "", "signature": "zz"]),
                         fileKey: "f", fileSession: "fs", mtime: mt)
        let l2 = p.parse(line(id: "m1", ts: t2, block: ["type": "text", "text": text]),
                         fileKey: "f", fileSession: "fs", mtime: mt)
        let l3 = p.parse(line(id: "m1", ts: t3, block: ["type": "tool_use", "id": "toolu_1", "name": "Bash", "input": input]),
                         fileKey: "f", fileSession: "fs", mtime: mt)
        // a repeated identical block line must not double-count
        let l3b = p.parse(line(id: "m1", ts: t3, block: ["type": "tool_use", "id": "toolu_1", "name": "Bash", "input": input]),
                          fileKey: "f", fileSession: "fs", mtime: mt)
        expect(l1.count == 1 && l1[0].event.tokenAccuracy == .estimated, "unfinalized line is estimated")
        expect(l1[0].event.outputTokens == 6, "tiny content keeps observed output")
        let want = (152 + inputChars + 3) / 4
        expect(l2[0].event.outputTokens == (152 + 3) / 4, "text accumulates: \(l2[0].event.outputTokens)")
        expect(l3[0].event.outputTokens == want && want > 500, "3rd line = ceil(chars/4)=\(want), got \(l3[0].event.outputTokens)")
        expect(l3b[0].event.outputTokens == want, "repeated block not double-counted")
        expect(l3[0].event.inputTokens == 100 && l3[0].event.cacheReadTokens == 5000, "input/cache untouched")
        expect(ClaudeTranscriptParser.charsPerToken == 4, "ratio constant")
        let best = EventReconciler.preferred(EventReconciler.preferred(l1[0].event, l3[0].event), l2[0].event)
        expect(best.outputTokens == want, "largest estimate wins among estimates")

        // 2. Later finalized line replaces the estimate, even with a smaller token sum.
        let fin = p.parse(line(id: "m1", ts: "2026-10-12T19:06:56.000Z", block: ["type": "text", "text": "ok"],
                               stop: "tool_use", out: 7), fileKey: "f", fileSession: "fs", mtime: mt)
        expect(fin[0].event.tokenAccuracy == .exact && fin[0].event.outputTokens == 7, "finalized is exact")
        expect(fin[0].dedupKey == l3[0].dedupKey, "same dedup key")
        expect(EventReconciler.preferred(l3[0].event, fin[0].event).id == fin[0].event.id, "exact replaces estimate")
        expect(EventReconciler.preferred(fin[0].event, l3[0].event).id == fin[0].event.id, "estimate never downgrades exact")

        // 3. Iterations: advisor entry emits one extra event; main unchanged.
        let iters: [[String: Any]] = [
            ["type": "message", "input_tokens": 100, "output_tokens": 50],
            ["type": "advisor_message", "model": "claude-opus-4-8", "input_tokens": 90_000,
             "output_tokens": 1_500, "cache_read_input_tokens": 10, "cache_creation_input_tokens": 20]]
        let it = p.parse(line(id: "m2", ts: t1, block: ["type": "text", "text": "hi"], stop: "end_turn",
                              out: 50, iterations: iters), fileKey: "f", fileSession: "fs", mtime: mt)
        expect(it.count == 2, "one main + one advisor event")
        expect(it[0].event.model == "claude-opus-4-7" && it[0].event.outputTokens == 50
               && it[0].event.inputTokens == 100 && it[0].event.tokenAccuracy == .exact, "main event unchanged")
        let adv = it[1]
        expect(adv.dedupKey == "\(it[0].dedupKey):iter1", "advisor key \(adv.dedupKey)")
        expect(adv.event.model == "claude-opus-4-8" + ClaudeTranscriptParser.advisorModelSuffix
               && adv.event.inputTokens == 90_000 && adv.event.outputTokens == 1_500
               && adv.event.cacheReadTokens == 10 && adv.event.cacheCreationTokens == 20
               && adv.event.provider == .claudeCode && adv.event.sessionId == "s1"
               && adv.event.timestamp == it[0].event.timestamp, "advisor event fields")

        // 4. Missing timestamp: carry forward within the file, mtime if none, never now.
        var q = ClaudeTranscriptParser()
        let first = q.parse(line(id: "m3", ts: nil, block: ["type": "text", "text": "x"], stop: "end_turn"),
                            fileKey: "g", fileSession: "fs", mtime: mt)
        expect(first[0].event.timestamp == Date(timeIntervalSince1970: 1_000), "no prior ts -> mtime")
        let a = q.parse(line(id: "m4", ts: t1, block: ["type": "text", "text": "x"], stop: "end_turn"),
                        fileKey: "g", fileSession: "fs", mtime: mt)
        let b = q.parse(line(id: "m5", ts: nil, block: ["type": "text", "text": "x"], stop: "end_turn"),
                        fileKey: "g", fileSession: "fs", mtime: mt)
        expect(b[0].event.timestamp == a[0].event.timestamp, "missing ts inherits prior line")
        let other = q.parse(line(id: "m6", ts: nil, block: ["type": "text", "text": "x"], stop: "end_turn"),
                            fileKey: "h", fileSession: "fs", mtime: mt)
        expect(other[0].event.timestamp == Date(timeIntervalSince1970: 1_000), "carry-forward is per file")

        // 5. <synthetic> skipped; Ollama-routed model stays exact.
        expect(p.parse(line(id: "m7", ts: t1, block: ["type": "text", "text": "x"], stop: "end_turn",
                            model: "<synthetic>"), fileKey: "f", fileSession: "fs", mtime: mt).isEmpty, "synthetic skipped")
        let oll = p.parse(line(id: "m8", ts: t1, block: ["type": "text", "text": String(repeating: "z", count: 4000)],
                               model: "qwen3:8b"), fileKey: "f", fileSession: "fs", mtime: mt)
        expect(oll[0].event.provider == .ollama && oll[0].event.tokenAccuracy == .estimated
               && oll[0].event.status == .running && oll[0].event.outputTokens == 6,
               "non-final ollama line is estimated/running with observed counts (no content estimate)")
        let ollFin = p.parse(line(id: "m8", ts: t1, block: ["type": "text", "text": "z"], stop: "end_turn", out: 40,
                                  model: "qwen3:8b"), fileKey: "f", fileSession: "fs", mtime: mt)
        expect(ollFin[0].event.tokenAccuracy == .exact && ollFin[0].event.status == .succeeded, "final ollama line is exact/succeeded")

        // 6. Estimated output is capped at 128k; an exact line is never capped.
        var cp = ClaudeTranscriptParser()
        let huge = cp.parse(line(id: "big", ts: t1, block: ["type": "text", "text": String(repeating: "q", count: 4_000_000)]),
                            fileKey: "c", fileSession: "fs", mtime: mt)
        expect(huge[0].event.outputTokens == ClaudeTranscriptParser.maxEstimatedOutput
               && ClaudeTranscriptParser.maxEstimatedOutput == 128_000
               && huge[0].event.tokenAccuracy == .estimated, "estimate capped at 128_000 (got \(huge[0].event.outputTokens))")
        let exactBig = cp.parse(line(id: "big2", ts: t1, block: ["type": "text", "text": "x"], stop: "end_turn", out: 200_000),
                                fileKey: "c", fileSession: "fs", mtime: mt)
        expect(exactBig[0].event.outputTokens == 200_000, "exact output never capped")

        // 7. Text and tool input are measured in the same unit (UTF-8 bytes).
        var up = ClaudeTranscriptParser()
        let cjk = String(repeating: "\u{4E2D}", count: 40)           // 40 scalars = 120 UTF-8 bytes
        let u1 = up.parse(line(id: "u1", ts: t1, block: ["type": "text", "text": cjk]), fileKey: "u", fileSession: "fs", mtime: mt)
        expect(u1[0].event.outputTokens == (120 + 3) / 4, "text counted as UTF-8 bytes: \(u1[0].event.outputTokens)")
        let uIn: [String: Any] = ["k": cjk]
        let uBytes = try JSONSerialization.data(withJSONObject: uIn, options: [.withoutEscapingSlashes]).count
        let u2 = up.parse(line(id: "u2", ts: t1, block: ["type": "tool_use", "id": "t", "name": "N", "input": uIn]),
                          fileKey: "u", fileSession: "fs", mtime: mt)
        expect(u2[0].event.outputTokens == (uBytes + 3) / 4, "tool input counted as UTF-8 bytes: \(u2[0].event.outputTokens)")

        // 8. Carry-forward timestamp comes from ANY decoded line with a timestamp, including a
        // usage-less / synthetic / non-assistant line that returns early.
        var cf = ClaudeTranscriptParser()
        let synthetic = cf.parse(line(id: "sy", ts: "2026-10-12T20:00:00.000Z", block: ["type": "text", "text": "x"],
                                      stop: "end_turn", model: "<synthetic>"), fileKey: "cf", fileSession: "fs", mtime: mt)
        expect(synthetic.isEmpty, "synthetic still skipped")
        let userLine = json(["type": "user", "timestamp": "2026-10-12T20:05:00.000Z", "message": ["content": "assistant mention"]])
        _ = cf.parse(userLine, fileKey: "cf", fileSession: "fs", mtime: mt)
        let noTs = cf.parse(line(id: "nt", ts: nil, block: ["type": "text", "text": "x"], stop: "end_turn"),
                            fileKey: "cf", fileSession: "fs", mtime: mt)
        expect(noTs[0].event.timestamp == ISO8601DateFormatter().date(from: "2026-10-12T20:05:00Z"),
               "missing ts inherits the previous line's timestamp even from a non-usage line")

        newFieldChecks(mt)
        ioChecks()
        print("transcript checks passed")
    }

    static func newFieldChecks(_ mt: @escaping () -> Date) {
        let t1 = "2026-10-12T19:06:42.476Z"
        // Item 1+2: thinking tokens, 1h cache, subagent / agent / branch fields.
        var p = ClaudeTranscriptParser()
        let rich = p.parse(line(id: "r1", ts: t1, block: ["type": "text", "text": "x"], stop: "end_turn", out: 500,
                                extraUsage: ["output_tokens_details": ["thinking_tokens": 394],
                                             "cache_creation": ["ephemeral_1h_input_tokens": 150, "ephemeral_5m_input_tokens": 50]],
                                extraLine: ["isSidechain": true, "attributionAgent": "Explore", "gitBranch": "feat/x"]),
                           fileKey: "/a/b.jsonl", fileSession: "fs", mtime: mt)[0].event
        expect(rich.reasoningTokens == 394 && rich.outputTokens == 500, "thinking tokens -> reasoning, output untouched")
        expect(rich.cacheCreationTokens == 200 && rich.cacheCreation1hTokens == 150, "1h cache write is a subset of cacheCreation")
        expect(rich.isSubagent && rich.agentType == "Explore" && rich.gitBranch == "feat/x", "subagent/agent/branch fields")
        var totals = Totals(); totals.add(rich)
        expect(totals.output == 500 && totals.reasoning == 394, "reasoning kept separate from output total")
        let plain = p.parse(line(id: "r2", ts: t1, block: ["type": "text", "text": "x"], stop: "end_turn"),
                            fileKey: "/a/b.jsonl", fileSession: "fs", mtime: mt)[0].event
        expect(!plain.isSubagent && plain.agentType == nil && plain.gitBranch == nil
               && plain.reasoningTokens == 0 && plain.cacheCreation1hTokens == 0, "absent keys default")
        let viaPath = p.parse(line(id: "r3", ts: t1, block: ["type": "text", "text": "x"], stop: "end_turn"),
                              fileKey: "/p/s/subagents/agent-1.jsonl", fileSession: "fs", mtime: mt)[0].event
        let viaAgentId = p.parse(line(id: "r4", ts: t1, block: ["type": "text", "text": "x"], stop: "end_turn",
                                      extraLine: ["agentId": "a1"]), fileKey: "/a/b.jsonl", fileSession: "fs", mtime: mt)[0].event
        expect(viaPath.isSubagent && viaAgentId.isSubagent, "subagents/ path component and agentId mark subagents")
        // Only the part under the transcript root counts: a root inside a `subagents` dir is not a flag.
        let underRoot = p.parse(line(id: "r6", ts: t1, block: ["type": "text", "text": "x"], stop: "end_turn"),
                                fileKey: "/w/subagents/projects/-p/s.jsonl", fileSession: "fs", root: "/w/subagents/projects", mtime: mt)[0].event
        let subUnderRoot = p.parse(line(id: "r7", ts: t1, block: ["type": "text", "text": "x"], stop: "end_turn"),
                                   fileKey: "/w/subagents/projects/-p/s/subagents/agent-1.jsonl", fileSession: "fs", root: "/w/subagents/projects", mtime: mt)[0].event
        expect(!underRoot.isSubagent && subUnderRoot.isSubagent, "isSubagent tests the path relative to the transcript root")
        let clamped = p.parse(line(id: "r5", ts: t1, block: ["type": "text", "text": "x"], stop: "end_turn",
                                   extraUsage: ["cache_creation": ["ephemeral_1h_input_tokens": 9_999]]),
                              fileKey: "/a/b.jsonl", fileSession: "fs", mtime: mt)[0].event
        expect(clamped.cacheCreation1hTokens == 200, "1h share clamped to total cache creation")

        // Codable: new fields round-trip; an old journal record (no new keys) still decodes.
        let enc = try! JSONEncoder().encode(rich)
        let dec = try! JSONDecoder().decode(UsageEvent.self, from: enc)
        expect(dec == rich, "UsageEvent round-trips with new fields")
        var dict = try! JSONSerialization.jsonObject(with: enc) as! [String: Any]
        for k in ["isSubagent", "agentType", "gitBranch", "cacheCreation1hTokens", "shadowed"] { dict[k] = nil }
        let old = try! JSONDecoder().decode(UsageEvent.self, from: try! JSONSerialization.data(withJSONObject: dict))
        expect(!old.isSubagent && old.agentType == nil && old.gitBranch == nil && old.cacheCreation1hTokens == 0
               && !old.shadowed && old.outputTokens == 500, "legacy record decodes with defaults")

        // Item 3: finalized beats non-final for every provider, whatever the token sums.
        for model in ["claude-opus-5-5", "qwen3:8b"] {
            var q = ClaudeTranscriptParser()
            let nf = q.parse(line(id: "f1", ts: t1, block: ["type": "text", "text": "x"], out: 5, model: model,
                                  inTokens: 900_000, cacheRead: 0),
                             fileKey: "f", fileSession: "fs", mtime: mt)[0]
            let fin = q.parse(line(id: "f1", ts: t1, block: ["type": "text", "text": "x"], stop: "end_turn", out: 40, model: model,
                                   inTokens: 100, cacheRead: 29_000),
                              fileKey: "f", fileSession: "fs", mtime: mt)[0]
            expect(nf.event.tokenAccuracy != .exact && nf.event.status == .running, "\(model): non-final not exact/running")
            expect(nf.event.inputTokens + nf.event.cacheReadTokens > fin.event.inputTokens + fin.event.cacheReadTokens,
                   "fixture: non-final has the bigger token sum")
            expect(EventReconciler.preferred(nf.event, fin.event).id == fin.event.id, "\(model): final replaces non-final")
            expect(EventReconciler.preferred(fin.event, nf.event).id == fin.event.id, "\(model): stale non-final never downgrades final")
            expect(EventReconciler.replacement(existing: fin.event, incoming: nf.event) == nil, "\(model): replay does not replace")
        }

        // Item 4: model classification.
        for m in ["claude-opus-5-5", "Claude-Sonnet-5", "anthropic.claude-3-5-sonnet-20241022-v2:0",
                  "us.anthropic.claude-sonnet-4-20250514-v1:0", "eu.anthropic.claude-opus-4", "apac.anthropic.claude-x",
                  "global.anthropic.claude-sonnet-5", "anthropic/claude-opus-5"] {
            expect(UsageOrigin.classifyClaudeCode(model: m) == .claudeCode, "\(m) is Claude")
        }
        for m in ["qwen3:8b", "my-claude-clone", "llama3.1:70b", "anthropic.titan", "us.meta.llama3-70b", "openrouter/claude-fake",
                  "anthropic/gpt-oss", "foo.anthropic.notclaude", "bedrock.anthropic.claude-x-toolongprefix", ""] {
            expect(UsageOrigin.classifyClaudeCode(model: m) == .ollama, "\(m) is not Claude")
        }

        // Item 5: ProjectResolver (injected filesystem).
        let gitRoots: Set<String> = ["/Users/u/Projects/Repo", "/Users/u/Projects/Other", "/Users/u"]
        var calls = 0
        var r = ProjectResolver(home: "/Users/u", isGitRoot: { calls += 1; return gitRoots.contains($0) })
        expect(r.project(forCwd: "/Users/u/Projects/Repo") == "Repo", "repo root")
        expect(r.project(forCwd: "/Users/u/Projects/Repo/Sources/App") == "Repo", "subdirectory -> repo")
        expect(r.project(forCwd: "/Users/u/Projects/Repo/.claude/worktrees/agent-x") == "Repo", "worktree -> repo")
        expect(r.project(forCwd: "/Users/u/Projects/Repo/.claude/worktrees/agent-x/Sources") == "Repo", "worktree subdir -> repo")
        expect(r.project(forCwd: "/Users/u/Projects/Other/a/b/c") == "Other", "deep subdir")
        expect(r.project(forCwd: "/Users/u/scratch/foo") == "foo", "no git root below home -> last component (home repo ignored)")
        expect(r.project(forCwd: "/tmp/proj") == "proj", "outside home, none found -> last component")
        expect(r.project(forCwd: "/Users/u") == "u", "home itself -> last component")
        expect(r.project(forCwd: "/gone/Repo2/.claude/worktrees/w") == "Repo2", "deleted worktree path still strips")
        let before = calls
        _ = r.project(forCwd: "/Users/u/Projects/Repo/Sources/App")
        _ = r.project(forCwd: "/tmp/proj")
        expect(calls == before, "cached per cwd: no filesystem calls on repeat")
        var real = ProjectResolver()
        expect(!real.project(forCwd: FileManager.default.currentDirectoryPath).isEmpty, "default FS closure works")
    }

    /// FastTimestamp, TranscriptIO.contains (SIMD), TranscriptIO.forEachLine (chunk/carry/offsets).
    static func ioChecks() {
        // FastTimestamp must agree with ISO8601DateFormatter, and decline anything off-shape.
        let isoFrac = ISO8601DateFormatter(); isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            let secs = Double(Int.random(in: 0...4_102_444_800, using: &rng))   // 1970 ... 2100
            let ms = Int.random(in: 0...999, using: &rng)
            let s = isoFrac.string(from: Date(timeIntervalSince1970: secs + Double(ms) / 1000))
            let want = isoFrac.date(from: s)!
            let got = FastTimestamp.parse(s)
            expect(got != nil && abs(got!.timeIntervalSince(want)) < 1e-6, "FastTimestamp \(s): \(String(describing: got)) vs \(want)")
        }
        expect(FastTimestamp.parse("2024-02-29T23:59:59.999Z")?.timeIntervalSince1970 == 1_709_251_199.999, "leap day")
        for bad in ["2026-10-12T19:06:42Z", "2026-10-12T19:06:42.476+00:00", "2026-13-12T19:06:42.476Z",
                    "2025-02-29T19:06:42.476Z", "2026-10-12 19:06:42.476Z", "2026-10-12T19:06:4x.476Z", "", "garbage"] {
            expect(FastTimestamp.parse(bad) == nil, "FastTimestamp must decline \(bad)")
        }
        // The parser still resolves a non-fast-path timestamp via the ISO fallback.
        var fp = ClaudeTranscriptParser()
        let fb = fp.parse(line(id: "fb", ts: "2026-10-12T19:06:42Z", block: ["type": "text", "text": "x"], stop: "end_turn"),
                          fileKey: "fb", fileSession: "fs", mtime: { Date(timeIntervalSince1970: 5) })
        expect(fb[0].event.timestamp == ISO8601DateFormatter().date(from: "2026-10-12T19:06:42Z"), "ISO fallback (no fraction)")

        // contains(): SIMD scan == naive search across random haystacks, incl. block edges and tiny inputs.
        let needles = ["\"assistant\"", "\"ai-title\"", "\"type\":\"summary\"", "\"type\":\"user\""]
        let alphabet = Array("abcdestuiranx\":,{} ".utf8)
        for text in needles {
            let sn = text.utf8.map { $0 }
            let nd = needles.firstIndex(of: text)! == 0 ? TranscriptIO.Needle("\"assistant\"")
                : needles.firstIndex(of: text)! == 1 ? TranscriptIO.Needle("\"ai-title\"")
                : needles.firstIndex(of: text)! == 2 ? TranscriptIO.Needle("\"type\":\"summary\"")
                : TranscriptIO.Needle("\"type\":\"user\"")
            for _ in 0..<4_000 {
                var h = (0..<Int.random(in: 0...90, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! }
                if Bool.random(using: &rng) {
                    let at = Int.random(in: 0...h.count, using: &rng)
                    h.insert(contentsOf: sn, at: at)
                }
                let naive = h.count >= sn.count && (0...(h.count - sn.count)).contains { i in Array(h[i..<(i + sn.count)]) == sn }
                let got = h.withUnsafeBytes { TranscriptIO.contains($0, nd) }
                expect(got == naive, "contains(\(text)) disagrees on \(String(decoding: h, as: UTF8.self)): \(got) vs \(naive)")
            }
        }

        // EventMerge == sequential sorted insertion (the old appendEvent behavior), incl. timestamp ties.
        func ev(_ t: Int, _ tag: Int) -> UsageEvent {
            UsageEvent(timestamp: Date(timeIntervalSince1970: Double(t)), provider: .claudeCode, source: .transcript,
                       model: "m", sessionId: "s", projectName: nil, inputTokens: tag, outputTokens: 0,
                       cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: 0, tokenAccuracy: .exact)
        }
        func appendEvent(_ arr: inout [UsageEvent], _ e: UsageEvent) {
            guard let last = arr.last, last.timestamp > e.timestamp else { arr.append(e); return }
            var low = 0, high = arr.count
            while low < high { let mid = (low + high) / 2; if arr[mid].timestamp <= e.timestamp { low = mid + 1 } else { high = mid } }
            arr.insert(e, at: low)
        }
        for round in 0..<300 {
            var base: [UsageEvent] = []
            for k in 0..<Int.random(in: 0...40, using: &rng) { appendEvent(&base, ev(Int.random(in: 0...30, using: &rng), k)) }
            let inc = (0..<Int.random(in: 0...40, using: &rng)).map { ev(Int.random(in: 0...30, using: &rng), 1000 + $0) }
            var want = base
            for e in inc.sorted(by: { $0.timestamp < $1.timestamp }) { appendEvent(&want, e) }
            let got = EventMerge.merge(base, inc)
            expect(got.map(\.id) == want.map(\.id), "EventMerge round \(round)")
            expect(zip(got, got.dropFirst()).allSatisfy { $0.timestamp <= $1.timestamp }, "EventMerge sorted")
        }

        // forEachLine: tiny chunk forces carry + buffer growth; offsets must land on line starts.
        let dir = NSTemporaryDirectory() + "tokenscope-io-\(getpid())"
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/t.jsonl"
        let lines = ["{\"a\":1}", String(repeating: "L", count: 10_000), "x", "", "{\"b\":2}", String(repeating: "M", count: 70_000)]
        let body = lines.joined(separator: "\n") + "\n"
        let partial = "{\"half\":"            // unterminated tail
        try! (body + partial).write(toFile: path, atomically: true, encoding: .utf8)
        for chunk in [4096, 64, 1 << 20] {
            var seen: [(String, UInt64)] = []
            let end = TranscriptIO.forEachLine(path: path, from: 0, chunk: chunk) { raw, off in
                seen.append((String(decoding: raw, as: UTF8.self), off))
            }
            expect(seen.map(\.0) == lines.filter { !$0.isEmpty }, "lines (chunk \(chunk)): \(seen.count)")
            expect(end == UInt64(body.utf8.count), "offset stops before the partial tail (chunk \(chunk)): \(end)")
            for (l, off) in seen {
                let d = try! Data(contentsOf: URL(fileURLWithPath: path))
                expect(d[Int(off)..<(Int(off) + l.utf8.count)] == Data(l.utf8), "line offset (chunk \(chunk))")
            }
        }
        // Resume mid-file at a saved offset, then complete the tail: nothing lost or repeated.
        var got: [String] = []
        let mid = TranscriptIO.forEachLine(path: path, from: UInt64(lines[0].utf8.count + 1), chunk: 64) { raw, _ in
            got.append(String(decoding: raw, as: UTF8.self))
        }
        expect(got.count == 4 && got[0] == lines[1], "resume from offset")
        let fh = FileHandle(forWritingAtPath: path)!; fh.seekToEndOfFile(); fh.write(Data("1}\n".utf8)); fh.closeFile()
        var tail: [String] = []
        let fin = TranscriptIO.forEachLine(path: path, from: mid, chunk: 64) { raw, _ in tail.append(String(decoding: raw, as: UTF8.self)) }
        expect(tail == ["{\"half\":1}"] && fin == UInt64(body.utf8.count + partial.utf8.count + 3), "partial tail completes next read")
        expect(TranscriptIO.forEachLine(path: path, from: fin, chunk: 64) { _, _ in expect(false, "no lines at EOF") } == fin, "EOF no-op")
    }

    static func corpus(_ dir: String) {
        let fm = FileManager.default
        // Recursive (all project dirs, subagent files) when CORPUS_RECURSIVE=1.
        let files: [String] = ProcessInfo.processInfo.environment["CORPUS_RECURSIVE"] == "1"
            ? ((fm.enumerator(atPath: dir)?.allObjects as? [String]) ?? []).filter { $0.hasSuffix(".jsonl") }.sorted()
            : ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".jsonl") }.sorted()
        var p = ClaudeTranscriptParser()
        var best: [String: UsageEvent] = [:]
        var lines = 0
        let marker = Data("\"assistant\"".utf8)
        let t0 = Date()
        for f in files {
            let path = dir + "/" + f
            guard let data = fm.contents(atPath: path) else { continue }
            let mt = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date
            for raw in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
                let d = Data(raw)
                guard d.range(of: marker) != nil else { continue }
                lines += 1
                for o in p.parse(d, fileKey: path, fileSession: f, mtime: { mt }) {
                    best[o.dedupKey] = best[o.dedupKey].map { EventReconciler.preferred($0, o.event) } ?? o.event
                }
            }
        }
        var exactOut = 0, estOut = 0, exactN = 0, estN = 0, advN = 0, advIn = 0, advOut = 0
        for (k, e) in best {
            if k.contains(":iter") { advN += 1; advIn += e.inputTokens; advOut += e.outputTokens; continue }
            if e.tokenAccuracy == .estimated { estOut += e.outputTokens; estN += 1 } else { exactOut += e.outputTokens; exactN += 1 }
        }
        print("files \(files.count) assistant lines \(lines) elapsed \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
        print("exact messages \(exactN) output \(exactOut)")
        print("estimated messages \(estN) output \(estOut)")
        print("advisor events \(advN) input \(advIn) output \(advOut)")
    }
}
