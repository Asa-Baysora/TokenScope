import Foundation

/// Pure (store-free) parser for Claude Code transcript assistant lines, so the
/// accuracy rules can be regression-tested without the app. `TranscriptWatcher`
/// owns one instance and feeds it every line.
///
/// Rules (see docs/REFERENCE.md §6.1):
/// - A message with a `stop_reason` carries final usage → `.exact`. A line without
///   one is never `.exact` for any provider (status `.running`; see below).
/// - `usage.output_tokens_details.thinking_tokens` (a SUBSET of output) → `reasoningTokens`.
/// - A message that never gets one (rare: ~6 of 17k measured) keeps the
///   `message_start` snapshot (output_tokens ~1–10) on every line. Claude Code
///   writes ONE content block per line, so content size is accumulated per
///   `message.id:requestId` across lines and the event is
///   `max(observed, ceil(chars / charsPerToken))`, marked `.estimated`.
///   `EventReconciler` ranks `.exact` above `.estimated`, so a later finalized
///   line replaces the estimate and an estimate can never downgrade it.
/// - `usage.iterations[]` entries whose type != "message" (advisor calls) are a
///   SEPARATE model's tokens excluded from the top-level usage → one extra event
///   each, dedup key `<key>:iter<i>`.
/// - A line without `timestamp` inherits the previous timestamp seen in the same
///   file, else the file's mtime — never the wall clock.
struct ClaudeTranscriptParser {
    /// The single place the estimate ratio lives. This is a FLOOR, not an
    /// average: visible bytes / 4 measured only ~0.41x of the exact output on
    /// finalized messages, because thinking blocks are hidden from the transcript.
    /// An estimated count therefore under-reads; that is why it is flagged "~".
    static let charsPerToken = 4
    static let advisorModelSuffix = " (advisor)"
    static let advisorFinishReason = "advisor_message"

    struct Observation {
        let event: UsageEvent
        let dedupKey: String
    }

    private struct Acc {
        var chars = 0
        var seen = Set<Int>()
    }
    private var acc: [String: Acc] = [:]
    private var lastTimestamp: [String: Date] = [:]   // per file
    private var projects = ProjectResolver()
    private var interned: [String: String] = [:]

    /// One shared String per distinct agent type / branch (a handful of values
    /// repeated on ~17k events).
    private mutating func intern(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        if let hit = interned[s] { return hit }
        if interned.count > 2_048 { interned.removeAll(keepingCapacity: true) }
        interned[s] = s
        return s
    }

    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Hard ceiling on an ESTIMATED output (the largest real max output is 128k
    /// tokens): one enormous tool-input block can no longer fabricate millions.
    /// A finalized (exact) line is never capped — it is the API's own count.
    static let maxEstimatedOutput = 128_000

    static func relativePath(_ path: String, root: String?) -> Substring {
        guard let root, !root.isEmpty else { return path[...] }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        // Keep a leading "/" so "<root>/subagents/x.jsonl" still matches "/subagents/".
        return path.hasPrefix(prefix) ? path[path.index(path.startIndex, offsetBy: prefix.count - 1)...] : path[...]
    }

    static func estimateTokens(chars: Int) -> Int {
        (chars + charsPerToken - 1) / charsPerToken
    }

    /// `fileKey` identifies the file for timestamp carry-forward; `mtime` is
    /// consulted lazily, only when no earlier timestamp exists.
    /// `root` (the transcript root the file lives under) makes the `/subagents/` path test run on
    /// the path RELATIVE to the root, so a root that itself sits under a `subagents` directory
    /// does not flag every transcript. nil = test the whole `fileKey`.
    mutating func parse(_ data: Data, fileKey: String, fileSession: String, root: String? = nil,
                        mtime: () -> Date?) -> [Observation] {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }

        // Carry-forward source: ANY decoded line that has a timestamp, recorded
        // before the early returns below (a synthetic, usage-less or non-assistant
        // line still tells us where in time the file is). Note the watcher only
        // hands the parser lines containing "assistant" — plain user/tool lines are
        // deliberately not JSON-decoded (byte pre-filter rule).
        var lineTimestamp: Date?
        if let s = obj["timestamp"] as? String,
           let d = FastTimestamp.parse(s) ?? Self.isoFrac.date(from: s) ?? Self.iso.date(from: s) {
            lineTimestamp = d
        }

        guard obj["type"] as? String == "assistant",
              let msg = obj["message"] as? [String: Any],
              let usage = msg["usage"] as? [String: Any],
              let model = msg["model"] as? String, model != "<synthetic>" else {
            if let d = lineTimestamp { lastTimestamp[fileKey] = d }
            return []
        }

        var ts: Date
        if let d = lineTimestamp {
            ts = d
            lastTimestamp[fileKey] = d
        } else if let prev = lastTimestamp[fileKey] {
            ts = prev
        } else {
            ts = mtime() ?? Date(timeIntervalSince1970: 0)
        }

        let msgId = msg["id"] as? String
        let reqId = obj["requestId"] as? String ?? ""
        let key = "\(msgId ?? UUID().uuidString):\(reqId)"
        let session = obj["sessionId"] as? String ?? fileSession
        let project = (obj["cwd"] as? String).map { projects.project(forCwd: $0) }
        let isSubagent = obj["isSidechain"] as? Bool == true || obj["agentId"] is String
            || Self.relativePath(fileKey, root: root).contains("/subagents/")
        let agentType = intern(obj["attributionAgent"] as? String)
        let gitBranch = intern(obj["gitBranch"] as? String)
        let provider = UsageOrigin.classifyClaudeCode(model: model)

        func int(_ d: [String: Any], _ k: String) -> Int { (d[k] as? NSNumber)?.intValue ?? 0 }

        var output = int(usage, "output_tokens")
        var accuracy = MetricAccuracy.exact
        var status = CallStatus.succeeded
        let finalized = (msg["stop_reason"] as? String).map { !$0.isEmpty } ?? false
        if finalized {
            acc[key] = nil
        } else {
            // A line without stop_reason is a streaming snapshot for EVERY provider:
            // never `.exact`, and `.running`, so `EventReconciler` ranks any finalized
            // line above it before comparing token sums (an Ollama-routed
            // `message_start` prompt estimate used to beat the final line).
            accuracy = .estimated
            status = .running
        }
        if !finalized, provider == .claudeCode, msgId != nil {
            // Only native Claude gets the content-size output estimate; an
            // Ollama-routed non-final line keeps its observed counts, flagged estimated.
            var a = acc[key] ?? Acc()
            if let blocks = msg["content"] as? [[String: Any]] {
                for b in blocks {
                    let (h, n) = Self.measure(b)
                    if a.seen.insert(h).inserted { a.chars += n }
                }
            }
            if acc.count > 50_000 { acc.removeAll(keepingCapacity: true) }  // bound memory
            acc[key] = a
            output = max(output, min(Self.estimateTokens(chars: a.chars), Self.maxEstimatedOutput))
        }

        let usageDetails = usage["output_tokens_details"] as? [String: Any]
        let cacheCreation = usage["cache_creation"] as? [String: Any]
        let cache1h = min(cacheCreation.map { int($0, "ephemeral_1h_input_tokens") } ?? 0,
                          int(usage, "cache_creation_input_tokens"))

        var out = [Observation(
            event: UsageEvent(
                timestamp: ts, provider: provider, source: .transcript, model: model,
                sessionId: session, projectName: project,
                inputTokens: int(usage, "input_tokens"), outputTokens: output,
                cacheReadTokens: int(usage, "cache_read_input_tokens"),
                cacheCreationTokens: int(usage, "cache_creation_input_tokens"),
                reasoningTokens: usageDetails.map { int($0, "thinking_tokens") } ?? 0,
                tokenAccuracy: accuracy, status: status,
                isSubagent: isSubagent, agentType: agentType, gitBranch: gitBranch,
                cacheCreation1hTokens: cache1h),
            dedupKey: key)]

        if let its = usage["iterations"] as? [[String: Any]] {
            for (i, it) in its.enumerated() where (it["type"] as? String ?? "message") != "message" {
                guard let m = it["model"] as? String, m != "<synthetic>" else { continue }
                let ev = UsageEvent(
                    timestamp: ts, provider: UsageOrigin.classifyClaudeCode(model: m),
                    source: .transcript, model: m + Self.advisorModelSuffix,
                    sessionId: session, projectName: project,
                    inputTokens: int(it, "input_tokens"), outputTokens: int(it, "output_tokens"),
                    cacheReadTokens: int(it, "cache_read_input_tokens"),
                    cacheCreationTokens: int(it, "cache_creation_input_tokens"),
                    reasoningTokens: 0, tokenAccuracy: .exact,
                    finishReason: Self.advisorFinishReason,
                    isSubagent: isSubagent, agentType: agentType, gitBranch: gitBranch)
                out.append(Observation(event: ev, dedupKey: "\(key):iter\(i)"))
            }
        }
        return out
    }

    /// (identity hash, size) of one content block: text, thinking text, or
    /// JSON-serialized tool input. Size is UTF-8 BYTES for all three, so text and
    /// tool input are measured the same way (it was scalars for text, bytes for
    /// input); `charsPerToken` is therefore bytes per token (identical for ASCII).
    private static func measure(_ b: [String: Any]) -> (Int, Int) {
        let type = b["type"] as? String ?? ""
        if let t = b["text"] as? String {
            return ("\(type)|\(t)".hashValue, t.utf8.count)
        }
        if let t = b["thinking"] as? String {
            return ("\(type)|\(t)".hashValue, t.utf8.count)
        }
        if let input = b["input"], JSONSerialization.isValidJSONObject(input),
           let d = try? JSONSerialization.data(withJSONObject: input, options: [.withoutEscapingSlashes]) {
            let id = b["id"] as? String
            let h = id.map { "\(type)|\($0)".hashValue } ?? d.hashValue
            return (h, d.count)
        }
        return ("\(type)|\(b["id"] as? String ?? "")".hashValue, 0)
    }
}

/// Hand-rolled parser for the fixed-format UTC timestamp both Claude Code and
/// Codex write (`yyyy-MM-ddTHH:mm:ss.SSSZ`, 24 bytes). `ISO8601DateFormatter` was
/// 36% of the replay's watcher-thread time; this is a few dozen integer ops.
/// Anything that is not exactly that shape returns nil and the caller falls back
/// to `ISO8601DateFormatter`, so unusual-but-valid forms still parse.
enum FastTimestamp {
    static func parse(_ string: String) -> Date? {
        var s = string
        return s.withUTF8 { parse(utf8: $0) }
    }

    static func parse(utf8 p: UnsafeBufferPointer<UInt8>) -> Date? {
        guard p.count == 24, p[4] == 0x2D, p[7] == 0x2D, p[10] == 0x54, p[13] == 0x3A,
              p[16] == 0x3A, p[19] == 0x2E, p[23] == 0x5A else { return nil }
        @inline(__always) func d(_ i: Int) -> Int {
            let v = Int(p[i]) &- 0x30
            return (v >= 0 && v <= 9) ? v : -1_000_000
        }
        let y = d(0) * 1000 + d(1) * 100 + d(2) * 10 + d(3)
        let mo = d(5) * 10 + d(6), da = d(8) * 10 + d(9)
        let h = d(11) * 10 + d(12), mi = d(14) * 10 + d(15), se = d(17) * 10 + d(18)
        let ms = d(20) * 100 + d(21) * 10 + d(22)
        guard y >= 1970, mo >= 1, mo <= 12, da >= 1, h >= 0, h < 24, mi >= 0, mi < 60,
              se >= 0, se < 60, ms >= 0 else { return nil }
        let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
        let dim: Int
        switch mo {
        case 2: dim = leap ? 29 : 28
        case 4, 6, 9, 11: dim = 30
        default: dim = 31
        }
        guard da <= dim else { return nil }
        // Days from civil (Howard Hinnant's algorithm).
        let yy = mo <= 2 ? y - 1 : y
        let era = yy / 400
        let yoe = yy - era * 400
        let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + da - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let secs = days * 86_400 + h * 3_600 + mi * 60 + se
        return Date(timeIntervalSince1970: Double(secs) + Double(ms) / 1000)
    }
}
