import Foundation

/// Framework-free regression checks for the pure data model. Run with:
/// swiftc Sources/TokenScope/Models.swift Sources/TokenScope/LimitRailPresentation.swift tools/verify-models.swift -o /tmp/tokenscope-model-checks && /tmp/tokenscope-model-checks
@main
struct ModelChecks {
    static func main() throws {
        let legacy = Data("""
        {"claudeIn":11,"claudeOut":7,"ollamaIn":5,"ollamaOut":3,"calls":2}
        """.utf8)
        let day = try JSONDecoder().decode(DayAgg.self, from: legacy)
        try expect(day.claude == 18 && day.ollama == 8 && day.codex == 0 && day.total == 26,
                   "legacy DayAgg migration")

        let event = UsageEvent(
            timestamp: Date(), provider: .codex, source: .codexTranscript,
            model: "Codex", sessionId: "session", projectName: nil,
            inputTokens: 120, outputTokens: 30, cacheReadTokens: 80,
            cacheCreationTokens: 0, reasoningTokens: 12)
        var totals = Totals()
        totals.add(event)
        var codexDay = DayAgg()
        codexDay.add(event)
        try expect(totals.input == 120 && totals.output == 30 && totals.cacheRead == 80 && totals.reasoning == 12,
                   "Codex totals retain cache/reasoning detail")
        try expect(codexDay.codex == 150 && codexDay.total == 150,
                   "Codex headline total excludes cache/reasoning subsets")

        let encoded = try JSONEncoder().encode(codexDay)
        let roundTrip = try JSONDecoder().decode(DayAgg.self, from: encoded)
        try expect(roundTrip == codexDay && roundTrip.providers[UsageOrigin.codex.rawValue]?.reasoning == 12,
                   "provider-keyed DayAgg round trip")

        let operational = UsageEvent(
            timestamp: Date(timeIntervalSince1970: 20), startedAt: Date(timeIntervalSince1970: 19),
            provider: .ollama, source: .proxy, model: "qwen", sessionId: nil,
            projectName: nil, inputTokens: 8, outputTokens: 5, cacheReadTokens: 0,
            cacheCreationTokens: 0, reasoningTokens: 1, tokenAccuracy: .estimated,
            operation: .responses, status: .failed, executionLocation: .cloud,
            endpoint: "/v1/responses", requestId: "resp_1", httpStatus: 502,
            finishReason: "error", errorCategory: "bad_gateway", durationSeconds: 1.2)
        let decoded = try JSONDecoder().decode(UsageEvent.self, from: JSONEncoder().encode(operational))
        try expect(decoded == operational, "operational UsageEvent round trip")

        // A transcript message with no stop_reason stays .running: after a few minutes it is "unfinalized".
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func running(_ source: EventSource, status: CallStatus = .running) -> UsageEvent {
            UsageEvent(timestamp: t0, provider: .claudeCode, source: source, model: "claude-opus-5-5", sessionId: "s",
                       projectName: nil, inputTokens: 1, outputTokens: 2, cacheReadTokens: 0,
                       cacheCreationTokens: 0, reasoningTokens: 0, tokenAccuracy: .estimated, status: status)
        }
        let r = running(.transcript)
        try expect(!r.isUnfinalized(now: t0.addingTimeInterval(120)) && r.displayStatus(now: t0.addingTimeInterval(120)) == "running"
                   && r.isUnfinalized(now: t0.addingTimeInterval(301)) && r.displayStatus(now: t0.addingTimeInterval(301)) == "unfinalized"
                   && !running(.proxy).isUnfinalized(now: t0.addingTimeInterval(900))
                   && !running(.transcript, status: .succeeded).isUnfinalized(now: t0.addingTimeInterval(900)),
                   "a transcript event still .running after 5 min is unfinalized; proxy / finished events never are")

        let partial = UsageEvent(
            timestamp: Date(timeIntervalSince1970: 30), provider: .ollama,
            source: .transcript, model: "qwen", sessionId: "s", projectName: nil,
            inputTokens: 100, outputTokens: 0, cacheReadTokens: 0,
            cacheCreationTokens: 0, reasoningTokens: 0)
        let final = UsageEvent(
            timestamp: Date(timeIntervalSince1970: 31), provider: .ollama,
            source: .transcript, model: "qwen", sessionId: "s", projectName: nil,
            inputTokens: 100, outputTokens: 200, cacheReadTokens: 0,
            cacheCreationTokens: 0, reasoningTokens: 0)
        try expect(EventReconciler.preferred(partial, final).outputTokens == 200,
                   "final transcript rewrite replaces partial usage")
        try expect(EventReconciler.preferred(final, partial).outputTokens == 200,
                   "partial replay cannot replace final usage")

        try expect(CodexTrackingPolicy.tracksLocalSessionTokens(cookieLimitsSelected: true)
                   && CodexTrackingPolicy.tracksLocalSessionTokens(cookieLimitsSelected: false),
                   "Codex local tokens remain active with cookie or local limits")

        let desktopObservation = OllamaDesktopObservation(
            rowID: 42, chatID: "chat-1", model: "gemma4:12b-mlx",
            startedAt: Date(timeIntervalSince1970: 100),
            completedAt: Date(timeIntervalSince1970: 108))
        let desktopEvent = desktopObservation.event
        try expect(desktopEvent.source == .ollamaDesktop && desktopEvent.tokenAccuracy == .unknown
                   && desktopEvent.inputTokens == 0 && desktopEvent.outputTokens == 0
                   && desktopEvent.durationSeconds == 8 && desktopEvent.model == "gemma4:12b-mlx",
                   "Ollama Desktop metadata never invents token counts")
        let proxyCounterpart = UsageEvent(
            timestamp: Date(timeIntervalSince1970: 108.5),
            startedAt: Date(timeIntervalSince1970: 100.5), provider: .ollama,
            source: .proxy, model: "gemma4:12b-mlx", sessionId: nil, projectName: nil,
            inputTokens: 10, outputTokens: 20, cacheReadTokens: 0,
            cacheCreationTokens: 0, reasoningTokens: 0, durationSeconds: 8)
        try expect(EventReconciler.desktopAndProxyOverlap(desktopEvent, proxyCounterpart),
                   "matching Ollama Desktop and proxy observations reconcile")

        let performanceEvents = [
            UsageEvent(timestamp: Date(), provider: .ollama, source: .proxy, model: "qwen",
                       sessionId: nil, projectName: nil, inputTokens: 1, outputTokens: 2,
                       cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: 0,
                       tokenAccuracy: .estimated, durationSeconds: 4, timeToFirstTokenSeconds: 0.2,
                       tokensPerSecond: 10),
            UsageEvent(timestamp: Date(), provider: .ollama, source: .proxy, model: "qwen",
                       sessionId: nil, projectName: nil, inputTokens: 1, outputTokens: 2,
                       cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: 0,
                       status: .failed, durationSeconds: 2, timeToFirstTokenSeconds: 0.4,
                       tokensPerSecond: 30),
            UsageEvent(timestamp: Date(), provider: .lmStudio, source: .lmStudioLog, model: "gemma",
                       sessionId: nil, projectName: nil, inputTokens: 3, outputTokens: 4,
                       cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: 0,
                       tokensPerSecond: 50),
        ]
        let summaries = PerformanceAggregator.summarize(performanceEvents)
        let ollama = summaries.first { $0.provider == .ollama }
        try expect(ollama?.calls == 2 && ollama?.succeeded == 1 && ollama?.failed == 1 &&
                   ollama?.estimated == 1 && ollama?.unknownTokens == 0 && ollama?.medianTokensPerSecond == 20 &&
                   close(ollama?.medianTimeToFirstTokenSeconds, 0.3) && ollama?.medianDurationSeconds == 3,
                   "provider-neutral performance aggregation")
        try expect(summaries.first { $0.provider == .lmStudio }?.medianTokensPerSecond == 50,
                   "LM Studio uses the shared performance aggregation")
        try expect(PerformanceAggregator.median([]) == nil && PerformanceAggregator.median([1, 3, 2]) == 2,
                   "median boundaries")

        let modelSummaries = PerformanceAggregator.summarizeByModel(performanceEvents)
        let qwen = modelSummaries.first { $0.model == "qwen" }
        try expect(qwen?.calls == 2 && qwen?.failed == 1 && qwen?.medianTokensPerSecond == 20
                   && close(qwen?.medianTimeToFirstTokenSeconds, 0.3),
                   "per-model performance aggregation")

        let rail = [
            LimitRailReading(id: "claude-secondary", provider: .claude, period: .secondary,
                             label: "Claude 7d", utilization: 85, resetsAt: nil),
            LimitRailReading(id: "codex-primary", provider: .codex, period: .primary,
                             label: "Codex 5h", utilization: 60, resetsAt: nil),
            LimitRailReading(id: "claude-primary", provider: .claude, period: .primary,
                             label: "Claude 5h", utilization: 85.1, resetsAt: nil),
        ]
        try expect(LimitRailPresentation.ordered(rail).map(\.id) ==
                   ["codex-primary", "claude-primary", "claude-secondary"],
                   "limit rail collapses missing windows while retaining canonical order")
        let withoutCodexPrimary = LimitRailPresentation.ordered(rail.filter { $0.id != "codex-primary" })
        let withoutClaudeSecondary = LimitRailPresentation.ordered(rail.filter { $0.id != "claude-secondary" })
        try expect(withoutCodexPrimary.map(\.id) == ["claude-primary", "claude-secondary"]
                   && withoutClaudeSecondary.map(\.id) == ["codex-primary", "claude-primary"],
                   "any unavailable Codex or Claude window closes its rail gap")
        try expect(LimitRailPresentation.nearestID(in: rail) == "claude-primary",
                   "nearest limit is computed from available windows")
        try expect(LimitRailPresentation.nearestID(in: []) == nil,
                   "empty limit rail has no fabricated nearest window")
        // Stale limits: error or past reset time; stale cells are never "nearest".
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_798_113_600)   // Thu 2026-12-24 12:00 UTC
        let future = now.addingTimeInterval(60), past = now.addingTimeInterval(-1)
        try expect(LimitRailPresentation.staleCause(resetsAt: future, fault: nil, now: now) == nil
                   && LimitRailPresentation.staleCause(resetsAt: nil, fault: nil, now: now) == nil,
                   "stale: a live source with a future (or unknown) reset is not stale")
        try expect(LimitRailPresentation.staleCause(resetsAt: future, fault: .authentication, now: now) == .authentication
                   && LimitRailPresentation.staleCause(resetsAt: past, fault: .authentication, now: now) == .authentication,
                   "stale (a): an authentication fault is always \"reconnect\"")
        try expect(LimitRailPresentation.staleCause(resetsAt: past, fault: nil, now: now) == .resetPassed
                   && LimitRailPresentation.staleCause(resetsAt: now, fault: nil, now: now) == .resetPassed
                   && LimitRailPresentation.staleCause(resetsAt: past, fault: .failing(backedOff: false), now: now) == .resetPassed,
                   "stale (b): reset passed with no newer reading, no reconnect prompt (local sources have no fault)")
        try expect(LimitRailPresentation.staleCause(resetsAt: future, fault: .failing(backedOff: false), now: now) == nil
                   && LimitRailPresentation.staleCause(resetsAt: nil, fault: .failing(backedOff: false), now: now) == nil,
                   "stale (c): one transient failure does not gray the rail")
        try expect(LimitRailPresentation.staleCause(resetsAt: future, fault: .failing(backedOff: true), now: now) == .updateFailed,
                   "stale (c): backed-off transient failures read \"last update failed\"")
        try expect(LimitStaleCause.authentication.railLine == "stale · reconnect" && LimitStaleCause.authentication.opensConnections
                   && LimitStaleCause.resetPassed.railLine == "reset passed · awaiting update" && !LimitStaleCause.resetPassed.opensConnections
                   && LimitStaleCause.updateFailed.railLine == "last update failed" && LimitStaleCause.updateFailed.opensConnections,
                   "stale wording and tap behavior per cause")
        var staleRail = rail
        staleRail[2].staleCause = .authentication   // claude-primary was the nearest
        try expect(LimitRailPresentation.nearestID(in: staleRail) == "claude-secondary"
                   && LimitRailPresentation.nearestID(in: staleRail.map { var r = $0; r.staleCause = .resetPassed; return r }) == nil,
                   "stale readings never count as nearest")
        func reset(_ secs: Double?) -> String {
            LimitRailPresentation.resetText(secs.map { now.addingTimeInterval($0) }, now: now, calendar: utc)
        }
        try expect(reset(nil) == "reset —" && reset(-5) == "resetting"
                   && reset(45 * 60 + 10) == "resets in 45m"
                   && reset(2 * 3600 - 50) == "resets in 1h 59m"
                   && reset(24 * 3600 - 60) == "resets in 23h 59m"
                   && reset(24 * 3600) == "resets Fri 12:00"
                   && reset(3 * 86400 + 21 * 3600) == "resets Mon 09:00",
                   "reset text: relative under 24 h, weekday + time beyond")
        try expect(LimitSeverity(utilization: 59.9) == .healthy
                   && LimitSeverity(utilization: 60) == .warning
                   && LimitSeverity(utilization: 85) == .warning
                   && LimitSeverity(utilization: 85.1) == .danger,
                   "limit severity boundaries")

        // Totals.unmetered: metadata-only calls (unknown accuracy, zero tokens —
        // Ollama Desktop) are counted separately so the UI can say "tokens
        // unavailable" instead of fabricating "↑ 0 ↓ 0". A zero-token call with
        // EXACT accuracy is a genuine zero, not unmetered.
        var unmeteredTotals = Totals()
        unmeteredTotals.add(UsageEvent(
            timestamp: Date(), provider: .ollama, source: .ollamaDesktop, model: "gemma",
            sessionId: nil, projectName: nil, inputTokens: 0, outputTokens: 0,
            cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: 0,
            tokenAccuracy: .unknown))
        unmeteredTotals.add(UsageEvent(
            timestamp: Date(), provider: .ollama, source: .proxy, model: "gemma",
            sessionId: nil, projectName: nil, inputTokens: 10, outputTokens: 5,
            cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: 0,
            tokenAccuracy: .exact))
        unmeteredTotals.add(UsageEvent(
            timestamp: Date(), provider: .ollama, source: .proxy, model: "gemma",
            sessionId: nil, projectName: nil, inputTokens: 0, outputTokens: 0,
            cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: 0,
            tokenAccuracy: .exact))
        try expect(unmeteredTotals.calls == 3 && unmeteredTotals.unmetered == 1
                   && unmeteredTotals.input == 10 && unmeteredTotals.output == 5,
                   "Totals.unmetered counts only unknown-accuracy zero-token calls")

        // desktopAndProxyOverlap: the Desktop DB's model_name can be '' (unknown,
        // not different) — an empty DESKTOP model must still shadow against a
        // named proxy twin when the timing gates hold; different named models
        // must never shadow.
        let overlapNow = Date()
        func ollamaEvent(source: EventSource, model: String, startLag: TimeInterval = 0) -> UsageEvent {
            UsageEvent(
                timestamp: overlapNow, startedAt: overlapNow.addingTimeInterval(-30 + startLag),
                provider: .ollama, source: source, model: model,
                sessionId: nil, projectName: nil, inputTokens: source == .proxy ? 10 : 0,
                outputTokens: source == .proxy ? 5 : 0, cacheReadTokens: 0,
                cacheCreationTokens: 0, reasoningTokens: 0,
                tokenAccuracy: source == .proxy ? .exact : .unknown)
        }
        try expect(EventReconciler.desktopAndProxyOverlap(
                       ollamaEvent(source: .ollamaDesktop, model: ""),
                       ollamaEvent(source: .proxy, model: "gemma")),
                   "empty desktop model wildcards against a named proxy twin")
        try expect(!EventReconciler.desktopAndProxyOverlap(
                       ollamaEvent(source: .ollamaDesktop, model: "llama"),
                       ollamaEvent(source: .proxy, model: "gemma")),
                   "different named models never shadow")
        // The DB row starts AFTER the HTTP request (prompt-eval lag, unbounded):
        // a desktop start 12s late must still shadow; a desktop start 12s BEFORE
        // the request is a different call and must not.
        try expect(EventReconciler.desktopAndProxyOverlap(
                       ollamaEvent(source: .ollamaDesktop, model: "gemma", startLag: 12),
                       ollamaEvent(source: .proxy, model: "gemma")),
                   "prompt-eval start lag still shadows (containment, not equality)")
        try expect(!EventReconciler.desktopAndProxyOverlap(
                       ollamaEvent(source: .ollamaDesktop, model: "gemma", startLag: -12),
                       ollamaEvent(source: .proxy, model: "gemma")),
                   "desktop row starting before the request never shadows")

        // Publish gating: heartbeat timestamps must not count as significant;
        // every field the UI keys structure/colors off must.
        var healthA = RuntimeHealth(provider: .ollama)
        var healthB = healthA
        healthB.lastSuccess = Date()
        healthB.lastEvent = Date()
        try expect(!healthA.significantlyDiffers(from: healthB),
                   "lastSuccess/lastEvent alone are not significant")
        healthB.state = .connected
        try expect(healthA.significantlyDiffers(from: healthB), "state change is significant")
        healthB = healthA; healthB.serverRunning = true
        try expect(healthA.significantlyDiffers(from: healthB), "serverRunning change is significant")
        healthB = healthA; healthB.lastError = "boom"
        try expect(healthA.significantlyDiffers(from: healthB), "lastError change is significant")
        healthB = healthA; healthB.version = "0.3.30"
        try expect(healthA.significantlyDiffers(from: healthB), "version change is significant")
        healthA.lastSuccess = Date(timeIntervalSince1970: 1)

        // LoadedModel.displayEquals ignores only the expiresAt countdown.
        let modelA = LoadedModel(provider: .ollama, name: "gemma", sizeBytes: 7,
                                 expiresAt: Date(timeIntervalSince1970: 100))
        let modelB = LoadedModel(provider: .ollama, name: "gemma", sizeBytes: 7,
                                 expiresAt: Date(timeIntervalSince1970: 200))
        let modelC = LoadedModel(provider: .ollama, name: "gemma", sizeBytes: 8,
                                 expiresAt: Date(timeIntervalSince1970: 100))
        try expect(modelA.displayEquals(modelB), "expiresAt drift alone is not a display change")
        try expect(!modelA.displayEquals(modelC), "any other field change is a display change")

        // ProcessReaper.candidates: only launchd-adopted (ppid 1) processes whose
        // argv matches the exact lms log stream invocation are reap candidates.
        let psFixture = """
        101     1 /Users/x/.lmstudio/bin/lms log stream --source model --filter output --stats --json
        150     1 /Users/x/.lmstudio/bin/lms log stream --source model --stats --json
        202   555 /Users/x/.lmstudio/bin/lms log stream --source model --filter output --stats --json
        303     1 /Users/x/.lmstudio/bin/lms log stream
        404     1 /usr/bin/tail -f something
        """
        let reapable = ProcessReaper.candidates(
            psOutput: psFixture, argvContains: ProcessReaper.lmsLogStreamArgv)
        try expect(reapable == [101, 150],
                   "reaper matches orphaned (ppid 1) streams across argv versions, nothing else")

        // DayStat carries the fresh/cache split for the chart & heatmap tooltips.
        // `providers` is the PLOTTED value (toggle-aware); `cached` is always the
        // cache portion, so `fresh` must subtract it back out only when the
        // toggle folded it in.
        var slot = DayStat(day: Date())
        slot.claude = 269_000 + 86_700_000        // plotted with cache on
        slot.cached[.claudeCode] = 86_700_000
        slot.ollama = 994_000                      // local runtime: no cache
        try expect(slot.fresh(.claudeCode, includeCache: true) == 269_000,
                   "DayStat.fresh subtracts cache when the toggle folded it in")
        try expect(slot.cache(.claudeCode) == 86_700_000,
                   "DayStat.cache reports the cache portion")
        try expect(slot.fresh(.ollama, includeCache: true) == 994_000
                   && slot.cache(.ollama) == 0,
                   "a runtime with no cache reports all-fresh")

        var freshOnly = DayStat(day: Date())
        freshOnly.claude = 269_000                 // plotted with cache OFF
        freshOnly.cached[.claudeCode] = 86_700_000 // still recorded
        try expect(freshOnly.fresh(.claudeCode, includeCache: false) == 269_000,
                   "DayStat.fresh passes through when cache was never folded in")

        var underflow = DayStat(day: Date())
        underflow.claude = 100
        underflow.cached[.claudeCode] = 500        // shadowed/partial data skew
        try expect(underflow.fresh(.claudeCode, includeCache: true) == 0,
                   "DayStat.fresh clamps at zero rather than reporting negative tokens")

        // The "month" period is the live window: 28 whole days, labelled honestly (it was 30 days
        // over a 28-day window, i.e. two empty bars and an undercount).
        try expect(StatsPeriod.month.days == 28 && StatsPeriod.month.label == "28 Days"
                   && StatsPeriod.week.days == 7 && StatsPeriod.today.days == 1
                   && StatsPeriod.month.rawValue == "month",
                   "month period is 28 days / '28 Days' and keeps its stored raw value")

        // Fmt.compact: three significant figures, B unit, no "1000k"/"1000M".
        let compactCases: [(Int, String)] = [
            (0, "0"), (999, "999"), (1_000, "1.0k"), (48_512, "48.5k"), (99_949, "99.9k"),
            (99_950, "100k"), (503_400, "503k"), (999_499, "999k"), (999_500, "1.00M"),
            (9_450_000, "9.45M"), (10_210_000, "10.2M"), (502_970_000, "503M"),
            (999_600_000, "1.00B"), (4_150_860_000, "4.15B"),
        ]
        for (value, expected) in compactCases {
            try expect(Fmt.compact(value) == expected, "compact(\(value)) == \(expected), got \(Fmt.compact(value))")
        }


        // LimitPace: slope + projection from a ring of poll samples.
        do {
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            let reset = t0.addingTimeInterval(5 * 3600)
            func s(_ min: Double, _ u: Double, _ r: Date? = reset) -> LimitSample {
                LimitSample(at: t0.addingTimeInterval(min * 60), utilization: u, resetsAt: r)
            }
            // 40 pts/hour for 40 min (a poll every 4 min): 100% is 60 - ... min after the last sample.
            let linear = (0...10).map { s(Double($0) * 4, 10 + Double($0) * 4 * 40 / 60) }
            let p = LimitPace.project(samples: linear, resetsAt: reset)
            try expect(p != nil && close(p!.slopePerHour, 40, tolerance: 1e-6), "linear slope 40 pts/h")
            let want = linear.last!.at.addingTimeInterval((100 - linear.last!.utilization) / 40 * 3600)
            try expect(p != nil && abs(p!.projectedFullAt.timeIntervalSince(want)) < 1, "projected full time")
            try expect(p?.reachesBeforeReset == true, "projection before reset flagged")
            try expect(LimitPace.project(samples: linear, resetsAt: t0.addingTimeInterval(60))?.reachesBeforeReset == false,
                       "projection after the reset is flagged as not binding")
            try expect(LimitPace.project(samples: linear, resetsAt: nil)?.reachesBeforeReset == nil, "unknown reset -> nil flag")
            // order independence, and only the last hour counts.
            try expect(LimitPace.project(samples: linear.reversed(), resetsAt: reset) == p, "sample order does not matter")
            let old = [s(-300, 90), s(-280, 90.5)] + linear.map { LimitSample(at: $0.at, utilization: $0.utilization, resetsAt: reset) }
            try expect(close(LimitPace.project(samples: old, resetsAt: reset)?.slopePerHour, 40, tolerance: 1e-6),
                       "samples older than the lookback are ignored (even a stale, higher reading)")
            // nil cases
            try expect(LimitPace.project(samples: [], resetsAt: reset) == nil, "no samples -> nil")
            try expect(LimitPace.project(samples: Array(linear.prefix(2)), resetsAt: reset) == nil, "too few samples -> nil")
            try expect(LimitPace.project(samples: [s(0, 10), s(5, 11), s(10, 12)], resetsAt: reset) == nil, "span under 30 min -> nil")
            try expect(LimitPace.project(samples: (0...8).map { s(Double($0) * 5, 50) }, resetsAt: reset) == nil, "flat -> nil")
            try expect(LimitPace.project(samples: (0...8).map { s(Double($0) * 5, 50 - Double($0) * 0.4) }, resetsAt: reset) == nil, "falling slowly -> nil")
            let spanning = (0...8).map { s(Double($0) * 5, 10 + Double($0) * 3, $0 < 5 ? reset : reset.addingTimeInterval(5 * 3600)) }
            try expect(LimitPace.project(samples: spanning, resetsAt: reset) == nil, "samples spanning a resetsAt change -> nil")
            let dropped = (0...8).map { s(Double($0) * 5, $0 < 5 ? 80 + Double($0) : 2 + Double($0)) }
            try expect(LimitPace.project(samples: dropped, resetsAt: reset) == nil, "samples spanning a utilization drop -> nil")
            // already at/over 100: projection is the last sample time
            let full = (0...8).map { s(Double($0) * 5, 96 + Double($0) * 0.6) }
            try expect(full.last!.utilization >= 100 && LimitPace.project(samples: full, resetsAt: reset)?.projectedFullAt == full.last!.at,
                       "at/over 100 projects to the last sample")
            // Ring: bounded, and a reset starts a fresh history.
            var ring = LimitSampleRing()
            for i in 0..<(LimitSampleRing.maxSamples + 40) { ring.append(s(Double(i), Double(i % 50) * 0.1)) }
            try expect(ring.samples.count <= LimitSampleRing.maxSamples, "ring bounded at 360 (got \(ring.samples.count))")
            var rr = LimitSampleRing()
            rr.append(s(0, 40)); rr.append(s(1, 41)); rr.append(s(2, 3, reset.addingTimeInterval(5 * 3600)))
            try expect(rr.samples.count == 1 && rr.samples[0].utilization == 3, "a reset (new resetsAt / drop) clears the ring")
            var jitter = LimitSampleRing()
            jitter.append(s(0, 40)); jitter.append(s(1, 41, reset.addingTimeInterval(0.4)))
            try expect(jitter.samples.count == 2, "resetsAt jitter under a minute is not a reset")
        }


        // Rail pace text: local time, "~" same-day, weekday form beyond today, a date beyond 6 days;
        // shown ONLY when the projection lands before the reset; nothing when stale or without one.
        func pace(_ secs: Double, before: Bool?) -> LimitPace {
            LimitPace(slopePerHour: 10, projectedFullAt: now.addingTimeInterval(secs), reachesBeforeReset: before)
        }
        let soon = LimitRailPresentation.paceText(pace(3 * 3600, before: true), stale: false, now: now, calendar: utc)
        let tomorrow = LimitRailPresentation.paceText(pace(36 * 3600, before: true), stale: false, now: now, calendar: utc)
        let farOff = LimitRailPresentation.paceText(pace(6.5 * 86400, before: true), stale: false, now: now, calendar: utc)
        try expect(soon == "→100% ~15:00", "pace text: same day shows ~HH:mm (\(soon ?? "nil"))")
        try expect(tomorrow == "→100% Sat 00:00", "pace text: another day shows weekday + time (\(tomorrow ?? "nil"))")
        try expect(farOff == "→100% 31 Dec", "pace text: beyond 6 days shows the date, not an ambiguous weekday (\(farOff ?? "nil"))")
        try expect(LimitRailPresentation.paceText(pace(36 * 3600, before: false), stale: false, now: now, calendar: utc) == nil
                   && LimitRailPresentation.paceText(pace(3600, before: nil), stale: false, now: now, calendar: utc) == nil,
                   "pace text: nothing when the projection lands after the reset or the reset is unknown")
        try expect(LimitRailPresentation.paceText(nil, stale: false, now: now, calendar: utc) == nil
                   && LimitRailPresentation.paceText(pace(3600, before: true), stale: true, now: now, calendar: utc) == nil,
                   "pace text: nothing without a pace or on a stale reading")
        try expect(LimitRailPresentation.paceText(pace(-60, before: true), stale: false, now: now, calendar: utc) == "→100% now",
                   "pace text: already at the limit reads \"now\"")
        try expect((soon?.count ?? 99) <= 12 && (tomorrow?.count ?? 99) <= 15 && (farOff?.count ?? 99) <= 15,
                   "pace text stays short enough for a four-cell rail")

        // One-definition helpers.
        try expect(Fmt.usd(0.004) == "<$0.01" && Fmt.usd(12.345) == "$12.35" && Fmt.usd(99.99) == "$99.99"
                   && Fmt.usd(412.4) == "$412" && Fmt.usd(1637.2) == "$1,637",
                   "Fmt.usd: cents under $100, grouped whole dollars above")
        try expect(Fmt.share(41, of: 100) == "41%" && Fmt.share(1, of: 1000) == "<1%"
                   && Fmt.share(0, of: 10) == "0%" && Fmt.share(5, of: 0) == "",
                   "Fmt.share: whole percent, <1% sliver, empty without a whole")

        // Usage facet height budget: never over the 304 pt facet when the chart floor allows it,
        // sessions yield before the chart floor, and the plot never leaves 44...85.
        for providers in 1...4 {
            for lines in 0...2 {
                for avail in [0, 1, 2, 3, 9] {
                    let p = UsageFacetLayout.plan(providerCount: providers, moneyLines: lines,
                                                  sessionsAvailable: avail, showSessions: true)
                    let money: CGFloat = lines == 0 ? 0 : lines == 1 ? UsageFacetLayout.moneyOneLine : UsageFacetLayout.moneyTwoLines
                    let used = UsageFacetLayout.selector + UsageFacetLayout.headline + money
                        + UsageFacetLayout.providerBlock(providers) + UsageFacetLayout.chartLabels + UsageFacetLayout.chips
                        + p.plotHeight + CGFloat(p.sessionRows) * UsageFacetLayout.sessionRow
                        + (p.showSessionsLink ? UsageFacetLayout.sessionsLink : 0)
                    try expect(p.plotHeight >= UsageFacetLayout.minPlot && p.plotHeight <= UsageFacetLayout.maxPlot
                               && p.sessionRows <= min(avail, UsageFacetLayout.maxSessionRows),
                               "facet plan bounds (providers \(providers), lines \(lines), sessions \(avail))")
                    // The chart floor is the only thing allowed to overflow (4 providers, as before this work).
                    if p.plotHeight > UsageFacetLayout.minPlot {
                        try expect(used <= UsageFacetLayout.facetHeight + 0.001,
                                   "facet plan fits 304 pt (providers \(providers), lines \(lines), sessions \(avail))")
                    }
                    if p.sessionRows > 0 {
                        try expect(p.showSessionsLink && used <= UsageFacetLayout.facetHeight + 0.001,
                                   "session rows only appear with their link and inside the budget")
                    }
                }
            }
        }
        let roomy = UsageFacetLayout.plan(providerCount: 1, moneyLines: 0, sessionsAvailable: 5, showSessions: true)
        try expect(roomy.sessionRows == 2 && roomy.showSessionsLink,
                   "with a chart, two sessions fit at best (one provider, no dollar line)")
        let noChart = UsageFacetLayout.plan(providerCount: 1, moneyLines: 1, sessionsAvailable: 5, showSessions: true, showChart: false)
        try expect(noChart.sessionRows == 3 && noChart.showSessionsLink,
                   "three sessions fit when the chart is hidden")
        try expect(UsageFacetLayout.plan(providerCount: 1, moneyLines: 1, sessionsAvailable: 5, showSessions: false).sessionRows == 0,
                   "hidden sessions section reserves no space")
        try expect(UsageFacetLayout.moneyLines(dollarChars: 0, compareChars: 0) == 0
                   && UsageFacetLayout.moneyLines(dollarChars: 21, compareChars: 0) == 1
                   && UsageFacetLayout.moneyLines(dollarChars: 21, compareChars: 24) == 1
                   && UsageFacetLayout.moneyLines(dollarChars: 43, compareChars: 24) == 2,
                   "dollar and comparison lines share a row only when they fit")

        print("model checks passed")
    }

    private static func expect(_ condition: Bool, _ name: String) throws {
        guard condition else { throw CheckError.failed(name) }
    }

    private static func close(_ value: Double?, _ expected: Double, tolerance: Double = 0.000_001) -> Bool {
        guard let value else { return false }
        return abs(value - expected) <= tolerance
    }

    enum CheckError: Error { case failed(String) }
}
