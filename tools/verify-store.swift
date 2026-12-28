import Foundation

/// Framework-free checks that drive the REAL `UsageStore` against a scratch support
/// directory (`TOKENSCOPE_SUPPORT_DIR`, set before the store is first touched), with
/// "restarts" simulated by building a second store over the same files. Covers the
/// journal (shadow flags, aged-record twin matching), in-place replacement ordering,
/// and the history watermark. Run via scripts/verify-redesign.sh.
@main
struct StoreChecks {
    static var failures = 0
    static func check(_ ok: Bool, _ msg: String) {
        if ok { print("PASS \(msg)") } else { print("FAIL \(msg)"); failures += 1 }
    }

    static let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ts-store-\(UUID().uuidString)")
    static let cal = Calendar.current
    static let journalURL = dir.appendingPathComponent("usage-events-v2.jsonl")
    static let historyURL = dir.appendingPathComponent("daily-history.json")

    // MARK: fixtures

    struct JournalRecord: Codable { let schema: Int; let key: String; let event: UsageEvent }
    struct HistoryFileMirror: Codable {
        var completeThrough: Double
        var codexCompleteThrough: Double?
        var schema: Int?
        var days: [String: DayAgg]
    }

    struct HistoryFileMirror2: Codable {
        var schema: Int?
        var rootCompleteThrough: [String: Double]?
    }

    static func wipe() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    static func writeJournal(_ records: [(String, UsageEvent)]) {
        var data = Data()
        for (k, e) in records {
            data.append(try! JSONEncoder().encode(JournalRecord(schema: 2, key: k, event: e)))
            data.append(0x0A)
        }
        try! data.write(to: journalURL)
    }

    static func writeHistory(claudeThrough: Date, codexThrough: Date? = nil, days: [String: DayAgg] = [:]) {
        let f = HistoryFileMirror(completeThrough: claudeThrough.timeIntervalSince1970,
                                  codexCompleteThrough: (codexThrough ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970,
                                  schema: CodexHistory.historySchema, days: days)
        try! JSONEncoder().encode(f).write(to: historyURL)
    }

    static func journalText() -> String { (try? String(contentsOf: journalURL, encoding: .utf8)) ?? "" }

    /// Runs the main queue so `DispatchQueue.main.async` store work lands.
    static func pump() { for _ in 0..<4 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }

    static func restart(_ old: UsageStore?) -> UsageStore {
        pump(); old?.flushIO()
        let s = UsageStore()
        pump()
        return s
    }

    static func proxy(_ t: Date, out: Int = 150, input: Int = 0, model: String = "qwen") -> UsageEvent {
        UsageEvent(timestamp: t, provider: .ollama, source: .proxy, model: model, sessionId: "ollama-direct",
                   projectName: nil, inputTokens: input, outputTokens: out, cacheReadTokens: 0,
                   cacheCreationTokens: 0, reasoningTokens: 0, tokenAccuracy: .exact)
    }
    static func twin(_ t: Date, out: Int = 150, input: Int = 0, model: String = "qwen",
                     accuracy: MetricAccuracy = .exact) -> UsageEvent {
        UsageEvent(timestamp: t, provider: .ollama, source: .transcript, model: model, sessionId: "s",
                   projectName: nil, inputTokens: input, outputTokens: out, cacheReadTokens: 0,
                   cacheCreationTokens: 0, reasoningTokens: 0, tokenAccuracy: accuracy)
    }
    static func claude(_ t: Date, out: Int, accuracy: MetricAccuracy = .exact) -> UsageEvent {
        UsageEvent(timestamp: t, provider: .claudeCode, source: .transcript, model: "claude-x", sessionId: "s",
                   projectName: nil, inputTokens: 1, outputTokens: out, cacheReadTokens: 0,
                   cacheCreationTokens: 0, reasoningTokens: 0, tokenAccuracy: accuracy)
    }
    static func counted(_ s: UsageStore) -> Int {
        s.events.filter { !$0.shadowed }.reduce(0) { $0 + $1.inputTokens + $1.outputTokens }
    }
    static func dayAgg(of e: UsageEvent) -> DayAgg { var d = DayAgg(); d.add(e); return d }


    // MARK: per-root watcher fixtures

    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: d)
    }
    /// Local noon of the day `offset` days from `base` (whole days), clear of DST/UTC edges.
    static func noon(_ base: Date, _ offset: Int) -> Date {
        cal.date(byAdding: .hour, value: 12, to: cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: base))!)!
    }
    /// Writes finalized (exact) assistant lines: (id, timestamp, output tokens).
    static func writeTranscript(_ url: URL, _ lines: [(String, Date, Int)], mtime: Date) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data()
        for (id, ts, out) in lines {
            let usage: [String: Any] = ["input_tokens": 1, "output_tokens": out,
                                        "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0]
            let msg: [String: Any] = ["id": id, "model": "claude-x", "content": [["type": "text", "text": "hi"]],
                                      "usage": usage, "stop_reason": "end_turn"]
            let o: [String: Any] = ["type": "assistant", "sessionId": "s-\(id)", "requestId": "req-\(id)",
                                    "cwd": "/tmp/p", "timestamp": iso(ts), "message": msg]
            data.append(try! JSONSerialization.data(withJSONObject: o)); data.append(0x0A)
        }
        try! data.write(to: url)
        try! FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
    }
    /// One simulated launch: fresh store over the same support dir + a watcher over `roots`.
    static func launch(roots: [(URL, ClaudeProjectRoots.Kind)]) -> (UsageStore, TranscriptWatcher) {
        let store = UsageStore()
        pump()
        let w = TranscriptWatcher(store: store, rootsProvider: {
            var kinds: [String: ClaudeProjectRoots.Kind] = [:]
            for (u, k) in roots { kinds[u.path] = k }
            return TranscriptWatcher.RootSet(existing: roots.map(\.0), kinds: kinds)
        })
        w.start()
        let deadline = Date().addingTimeInterval(15)
        while !store.replayComplete && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        pump(); store.flushIO()
        return (store, w)
    }

    // MARK: main

    static func main() {
        setenv(AppPaths.envKey, dir.path, 1)
        wipe()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let today = cal.startOfDay(for: now)
        let cutoff = HistoryFold.cutoff(now: now)

        // 0. TOKENSCOPE_SUPPORT_DIR
        check(AppPaths.supportDir.path == dir.path, "support dir comes from TOKENSCOPE_SUPPORT_DIR")
        check(AppPaths.logURL.deletingLastPathComponent().path == dir.path, "log moves next to the support dir")
        check(AppPaths.override(["TOKENSCOPE_SUPPORT_DIR": "~/ts-x"])?.path == NSHomeDirectory() + "/ts-x", "~ expands")
        check(AppPaths.override(["TOKENSCOPE_SUPPORT_DIR": "  "]) == nil && AppPaths.override([:]) == nil, "blank/unset = default")

        // 1a. A shadow decision made live survives a restart (journal tombstone).
        do {
            wipe()
            var store = UsageStore()
            let t = now.addingTimeInterval(-600)
            store.addLocalEvent(proxy(t), dedupKey: "proxy:A")
            store.addTranscriptEvent(twin(t.addingTimeInterval(5)), dedupKey: "msg:A")
            pump()
            check(store.events.count == 2 && counted(store) == 150, "live: proxy shadowed by its twin (150 counted)")
            store.flushIO()
            check(journalText().contains("shadowedKey"), "shadow flag appended to the journal")
            store = restart(store)
            check(store.events.count == 1 && store.events[0].shadowed, "restart: journaled proxy event is still shadowed")
            store.ingest(batch: [(twin(t.addingTimeInterval(5)), "msg:A")])
            pump()
            check(counted(store) == 150, "restart + twin replay still counts 150, not 300")
        }

        // 1a'. Shadowing found at replayFinished (twin replayed after restart) is persisted too.
        do {
            wipe()
            var store = UsageStore()
            let t = now.addingTimeInterval(-900)
            store.addLocalEvent(proxy(t), dedupKey: "proxy:B")
            pump()
            store = restart(store)
            store.ingest(batch: [(twin(t.addingTimeInterval(8)), "msg:B")])
            store.replayFinished(coverThrough: cutoff)
            pump()
            check(counted(store) == 150, "replayFinished shadows the proxy copy")
            store = restart(store)
            check(store.events.count == 1 && store.events[0].shadowed, "replayFinished decision survives the next restart")
        }

        // 1b. Aged proxy record + transcript twin across a restart folds to 150, not 300.
        do {
            wipe()
            let aged = cutoff.addingTimeInterval(-5 * 86400 + 3 * 3600)
            let agedKey = UsageStore.dayKey(aged)
            let p = proxy(aged, out: 50, input: 100)
            let unmatchedTime = cutoff.addingTimeInterval(-3 * 86400 + 3600)
            let unmatched = proxy(unmatchedTime, out: 40, input: 0, model: "direct")
            let desktopTime = cutoff.addingTimeInterval(-2 * 86400 + 3600)
            let dProxy = proxy(desktopTime, out: 70, input: 5, model: "m")
            var dDesktop = UsageEvent(timestamp: desktopTime.addingTimeInterval(1), startedAt: desktopTime.addingTimeInterval(-3),
                                      provider: .ollama, source: .ollamaDesktop, model: "m", sessionId: nil, projectName: nil,
                                      inputTokens: 5, outputTokens: 70, cacheReadTokens: 0, cacheCreationTokens: 0,
                                      reasoningTokens: 0, tokenAccuracy: .exact)
            dDesktop.shadowed = false
            let lm = UsageEvent(timestamp: cutoff.addingTimeInterval(-86400 + 7200), provider: .lmStudio, source: .lmStudioLog,
                                model: "lm", sessionId: nil, projectName: nil, inputTokens: 9, outputTokens: 1,
                                cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: 0)
            let liveEv = proxy(now.addingTimeInterval(-60), out: 11)
            writeJournal([("p", p), ("u", unmatched), ("dp", dProxy), ("dd", dDesktop), ("lm", lm), ("live", liveEv)])
            writeHistory(claudeThrough: cutoff.addingTimeInterval(-10 * 86400))
            let store = restart(nil)
            check(store.history[agedKey] == nil, "load does NOT fold the aged proxy record yet (held for twin matching)")
            check(store.history[UsageStore.dayKey(lm.timestamp)]?.lmStudio == 10, "aged LM Studio record folds at load")
            check(store.events.count == 1 && store.events[0].outputTokens == 11, "only the live record stays in the window")
            check(journalText().contains("\"key\":\"p\""), "journal is NOT compacted past held records")
            // The transcript backfill supplies the Claude-Code-via-Ollama twin (same tokens, a few s apart).
            let tw = twin(aged.addingTimeInterval(4), out: 50, input: 100)
            store.mergeHistorical([agedKey: dayAgg(of: tw)], ollamaTwins: [tw])
            store.replayFinished(coverThrough: cutoff)
            pump(); store.flushIO()
            check(store.history[agedKey]?.ollama == 150, "aged proxy + twin folds to 150, not 300 (got \(store.history[agedKey]?.ollama ?? -1))")
            check(store.history[UsageStore.dayKey(unmatchedTime)]?.ollama == 40, "aged proxy with no twin still folds (40)")
            check(store.history[UsageStore.dayKey(desktopTime)]?.ollama == 75, "aged desktop + proxy overlap folds once (75, got \(store.history[UsageStore.dayKey(desktopTime)]?.ollama ?? -1))")
            check(!journalText().contains("\"key\":\"p\"") && journalText().contains("\"key\":\"live\""),
                  "journal compacted to live records after the fold")
            let before = store.history
            let again = restart(store)
            check(again.history == before && again.events.count == 1, "second restart changes nothing (no refold)")
        }

        // 2. Watermark above the cutoff is authoritative on BOTH ingest paths and for the journal.
        do {
            wipe()
            let wm = today.addingTimeInterval(-3 * 86400)
            let inFolded = today.addingTimeInterval(-5 * 86400 + 600)
            let after = today.addingTimeInterval(-2 * 86400 + 600)
            writeHistory(claudeThrough: wm, codexThrough: wm)
            writeJournal([("old", proxy(inFolded, out: 7)), ("new", proxy(after, out: 8))])
            let store = restart(nil)
            check(store.events.count == 1 && store.events[0].outputTokens == 8, "journal record in an already-folded day is dropped at load")
            check(!journalText().contains("\"key\":\"old\""), "…and compacted out of the journal")
            store.addTranscriptEvent(claude(inFolded, out: 5), dedupKey: "c1")
            store.addTranscriptEvent(claude(after, out: 6), dedupKey: "c2")
            store.ingest(batch: [(claude(inFolded.addingTimeInterval(60), out: 5), "c3"), (claude(after.addingTimeInterval(60), out: 6), "c4")])
            let codexOld = UsageEvent(timestamp: inFolded, provider: .codex, source: .codexTranscript, model: "c", sessionId: "x",
                                      projectName: nil, inputTokens: 3, outputTokens: 3, cacheReadTokens: 0,
                                      cacheCreationTokens: 0, reasoningTokens: 0)
            store.addTranscriptEvent(codexOld, dedupKey: "cx")
            pump()
            let keys = store.events.map(\.outputTokens).sorted()
            check(keys == [6, 6, 8], "events below the watermark are dropped (single + batch + codex); got \(keys)")
            check(store.claudeWatermark() == wm && store.codexWatermark() == wm, "watermark accessors read the loaded value")
        }

        // 3. In-place replacement never unsorts `events` (single + batch paths), first-seen timestamp kept.
        do {
            wipe()
            let store = UsageStore()
            let t1 = today.addingTimeInterval(-30)       // yesterday 23:59:30 — an ESTIMATE
            let t0 = today.addingTimeInterval(5)         // an unrelated event just after midnight
            let t2 = today.addingTimeInterval(10)        // the exact line for the SAME message, after midnight
            store.addTranscriptEvent(claude(t1, out: 3, accuracy: .estimated), dedupKey: "m1:r1")
            store.addTranscriptEvent(claude(t0, out: 20), dedupKey: "other")
            store.addTranscriptEvent(claude(t2, out: 500), dedupKey: "m1:r1")
            pump()
            check(store.eventsAreSorted, "single path: events stay sorted after a later-stamped replacement")
            store.assertSorted()
            check(store.events.count == 2 && counted(store) == 522,
                  "single path: exact line replaced the estimate, nothing lost (counted \(counted(store)))")
            let kept = store.events.first { $0.outputTokens == 500 }
            check(kept?.timestamp == t1 && kept?.tokenAccuracy == .exact, "replacement keeps the FIRST-seen timestamp")
            check(store.totals(for: nil, in: .week).output == 520, "7-day total includes the replaced event (520)")
            store.addTranscriptEvent(claude(t2.addingTimeInterval(5), out: 4, accuracy: .estimated), dedupKey: "m1:r1")
            pump()
            check(store.events.count == 2 && store.events.contains { $0.outputTokens == 500 }, "a later weaker line cannot downgrade the replaced event")

            wipe()
            let b = UsageStore()
            b.ingest(batch: [(claude(t1, out: 3, accuracy: .estimated), "m1:r1"), (claude(t0, out: 20), "other")])
            pump()
            b.ingest(batch: [(claude(t2, out: 500), "m1:r1")])
            pump()
            check(b.eventsAreSorted && b.events.count == 2, "batch path: sorted after a later-stamped replacement")
            check(b.events.first { $0.outputTokens == 500 }?.timestamp == t1, "batch path keeps the first-seen timestamp")
            // repeats inside ONE batch fold the same way
            wipe()
            let c = UsageStore()
            c.ingest(batch: [(claude(t1, out: 3, accuracy: .estimated), "k"), (claude(t0, out: 20), "o"), (claude(t2, out: 500), "k")])
            pump()
            check(c.eventsAreSorted && c.events.count == 2 && c.events.first { $0.outputTokens == 500 }?.timestamp == t1,
                  "intra-batch repeat keeps first-seen timestamp")

            // Randomised stress over both paths.
            wipe()
            var rng = SystemRandomNumberGenerator()
            let r = UsageStore()
            let base = cutoff.addingTimeInterval(3600)
            for round in 0..<40 {
                var batch: [(event: UsageEvent, dedupKey: String)] = []
                for _ in 0..<Int.random(in: 1...25, using: &rng) {
                    let key = "k\(Int.random(in: 0..<60, using: &rng))"
                    let ts = base.addingTimeInterval(Double(Int.random(in: 0..<(20 * 86400), using: &rng)))
                    let out = Int.random(in: 1...400, using: &rng)
                    let acc: MetricAccuracy = Bool.random(using: &rng) ? .exact : .estimated
                    let ev = claude(ts, out: out, accuracy: acc)
                    batch.append((ev, key))
                    if round % 2 == 0 { r.addTranscriptEvent(ev, dedupKey: key) }
                }
                if round % 2 == 1 { r.ingest(batch: batch) }
                pump()
                if !r.eventsAreSorted { break }
            }
            check(r.eventsAreSorted, "randomised single+batch ingest/replace keeps events sorted")
            check(Set(r.events.map(\.id)).count == r.events.count, "no duplicate event ids after replacements")

            // Dedup index vs a reference model: many events share a timestamp (ties), keys repeat
            // across single + batch paths, and the store must end up with exactly the event the
            // plain EventReconciler fold (first-seen timestamp, strongest observation) predicts.
            wipe()
            let d = UsageStore()
            var model: [String: UsageEvent] = [:]
            let tbase = cutoff.addingTimeInterval(7200)
            for round in 0..<60 {
                var batch: [(event: UsageEvent, dedupKey: String)] = []
                for _ in 0..<Int.random(in: 1...30, using: &rng) {
                    let key = "d\(Int.random(in: 0..<40, using: &rng))"
                    let ts = tbase.addingTimeInterval(Double(Int.random(in: 0..<4, using: &rng)) * 60)   // only 4 distinct stamps
                    let ev = claude(ts, out: Int.random(in: 1...300, using: &rng),
                                    accuracy: Bool.random(using: &rng) ? .exact : .estimated)
                    if let have = model[key] { model[key] = EventReconciler.replacement(existing: have, incoming: ev) ?? have }
                    else { model[key] = ev }
                    batch.append((ev, key))
                    if round % 2 == 0 { d.addTranscriptEvent(ev, dedupKey: key) }
                }
                if round % 2 == 1 { d.ingest(batch: batch) }
                pump()
            }
            check(d.events.count == model.count, "dedup index: one stored event per key (\(d.events.count) vs \(model.count))")
            let want = model.values.map { "\($0.timestamp.timeIntervalSince1970):\($0.outputTokens):\($0.tokenAccuracy)" }.sorted()
            let got = d.events.map { "\($0.timestamp.timeIntervalSince1970):\($0.outputTokens):\($0.tokenAccuracy)" }.sorted()
            check(want == got, "dedup index: stored events equal the reconciler-fold reference model")
            check(d.eventsAreSorted, "dedup index: sorted after tie-heavy stress")

            // Fold interplay: an aged-out event folds on trim; replaying its key later never resurrects it.
            wipe()
            let f = UsageStore()
            let old = cutoff.addingTimeInterval(-3 * 86400)
            f.addTranscriptEvent(claude(old, out: 9), dedupKey: "old")
            f.addTranscriptEvent(claude(tbase, out: 5), dedupKey: "fresh")
            pump()
            check(f.events.count == 1 && f.events[0].outputTokens == 5, "dedup index: aged event folded out of the window")
            f.addTranscriptEvent(claude(old, out: 99), dedupKey: "old")
            f.ingest(batch: [(claude(old, out: 99), "old"), (claude(tbase.addingTimeInterval(1), out: 50), "fresh")])
            pump()
            check(f.events.count == 1 && f.events[0].outputTokens == 50 && f.events[0].timestamp == tbase,
                  "dedup index: folded key not resurrected; surviving key still replaces in place")
        }


        // 4. Per-root history watermarks (schema 3): a root added on a later launch with files OLDER than
        //    root A's watermark backfills ADDITIVELY; a third launch changes nothing; an event below A's
        //    watermark arriving in A is dropped while the same-dated event in B is backfilled.
        do {
            wipe()
            let rootA = dir.appendingPathComponent("rootA/projects", isDirectory: true)
            let rootB = dir.appendingPathComponent("rootB/projects", isDirectory: true)
            let d20 = noon(cutoff, -20), d10 = noon(cutoff, -10), live = noon(today, -1)
            let k20 = UsageStore.dayKey(d20), k10 = UsageStore.dayKey(d10)
            // Legacy (schema 2) file: one shared Claude watermark at cutoff-15d.
            writeHistory(claudeThrough: noon(cutoff, -15))
            writeTranscript(rootA.appendingPathComponent("p/a.jsonl"),
                            [("a20", d20, 11), ("a10", d10, 100), ("alive", live, 7)], mtime: now)
            writeTranscript(rootB.appendingPathComponent("p/b.jsonl"),
                            [("b20", d20, 40), ("b10", d10, 25)], mtime: noon(cutoff, -17))
            writeTranscript(rootB.appendingPathComponent("p/b2.jsonl"), [("blive", live, 9)], mtime: now)
            func hist() -> HistoryFileMirror2 {
                try! JSONDecoder().decode(HistoryFileMirror2.self, from: Data(contentsOf: historyURL))
            }
            func claudeOut(_ s: UsageStore, _ k: String) -> Int? { s.history[k].map { $0.claudeOut } }

            // Launch 1: root A only. Upgrade seeds A with the shared watermark.
            let (s1, w1) = launch(roots: [(rootA, .primary)])
            check(claudeOut(s1, k10) == 100, "L1: A's day above its (seeded) watermark is backfilled (100)")
            check(s1.history[k20] == nil, "L1: A's event BELOW A's watermark is dropped (no \(k20) row)")
            check(s1.events.count == 1 && s1.events[0].outputTokens == 7, "L1: A's live event replayed")
            check(hist().schema == 3 && hist().rootCompleteThrough?[rootA.path] == cutoff.timeIntervalSince1970,
                  "L1: schema 3 + A's root watermark advanced to the cutoff")
            w1.stop()

            // Launch 2: B added; its files are older than A's watermark but B has no entry (starts at ancient).
            let (s2, w2) = launch(roots: [(rootA, .primary), (rootB, .cowork)])
            check(claudeOut(s2, k10) == 125, "L2: B's backfill is ADDITIVE onto A's day (100 + 25 = 125, got \(claudeOut(s2, k10) ?? -1))")
            check(claudeOut(s2, k20) == 40, "L2: same-dated event dropped in A is backfilled from B (40, got \(claudeOut(s2, k20) ?? -1))")
            check(s2.events.count == 2 && Set(s2.events.map(\.outputTokens)) == [7, 9], "L2: both roots' live events replayed, none duplicated")
            check(s2.rootHistoryCompleteThrough[rootB.path] == cutoff && s2.rootHistoryCompleteThrough[rootA.path] == cutoff,
                  "L2: both roots' watermarks at the cutoff")
            check(s2.historyCompleteThrough == cutoff, "L2: global watermark = min(root watermarks)")
            w2.stop()
            let bytes2 = try! Data(contentsOf: historyURL)
            let histBefore = s2.history

            // Launch 3: idempotent.
            let (s3, w3) = launch(roots: [(rootA, .primary), (rootB, .cowork)])
            check(s3.history == histBefore, "L3: history unchanged (no re-backfill)")
            check((try? Data(contentsOf: historyURL)) == bytes2, "L3: daily-history.json byte-identical")
            check(s3.events.count == 2, "L3: live window unchanged (2 events)")
            w3.stop()

            // A removed root keeps its watermark entry.
            let (s4, w4) = launch(roots: [(rootA, .primary)])
            check(s4.rootHistoryCompleteThrough[rootB.path] == cutoff && s4.history == histBefore, "L4: removed root keeps its entry, history unchanged")
            w4.stop()
            _ = (s1, s2, s3, s4)
        }

        // 5. Legacy upgrade never strands a schema-3 file without root entries, and Cowork is "never seen".
        do {
            wipe()
            let rootA = dir.appendingPathComponent("rootA/projects", isDirectory: true)
            let cow = dir.appendingPathComponent("cow", isDirectory: true)
            writeHistory(claudeThrough: noon(cutoff, -15))
            let store = UsageStore(); pump()
            check(store.resolveRootWatermarks(roots: [rootA.path, cow.path], seedLegacy: [rootA.path])[rootA.path] == noon(cutoff, -15),
                  "legacy: primary seeded with the shared watermark")
            check(store.resolveRootWatermarks(roots: [cow.path], seedLegacy: [])[cow.path] == nil, "legacy: Cowork root has no entry (starts at ancient)")
            // pure route() rule: per-root watermark decides
            let t = noon(cutoff, -12)
            check(HistoryFold.route(t, cutoff: cutoff, backfilling: true, backfillFrom: noon(cutoff, -15), watermark: noon(cutoff, -15)) == .backfill,
                  "route: event above the root's watermark backfills")
            check(HistoryFold.route(t, cutoff: cutoff, backfilling: true, backfillFrom: noon(cutoff, -10), watermark: noon(cutoff, -10)) == .drop,
                  "route: the same event below another root's watermark drops")
        }

        // 7. A COLD file (not written for >3 min at launch) that is appended later is read by the next ~10 s
        //    discovery pass, not only by the 5-minute backstop (appends don't change the directory mtime).
        do {
            wipe()
            let root = dir.appendingPathComponent("coldroot/projects", isDirectory: true)
            let file = root.appendingPathComponent("p/cold.jsonl")
            let t0 = now.addingTimeInterval(-3600)
            writeTranscript(file, [("cold1", t0, 11)], mtime: now.addingTimeInterval(-1800))
            let (s7, w7) = launch(roots: [(root, .primary)])
            check(s7.events.count == 1, "cold append: initial replay read the first line (\(s7.events.count))")
            let extra = dir.appendingPathComponent("coldextra.jsonl")
            writeTranscript(extra, [("cold2", t0.addingTimeInterval(60), 22)], mtime: now)
            let fh = try! FileHandle(forWritingTo: file)
            fh.seekToEndOfFile(); fh.write(try! Data(contentsOf: extra)); try! fh.close()
            let until = Date().addingTimeInterval(45)
            while s7.events.count < 2 && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.25)) }
            check(s7.events.count == 2 && s7.events.contains { $0.outputTokens == 22 },
                  "cold append picked up by the periodic pass within 45 s (events: \(s7.events.count))")
            w7.stop()
        }

        // 6. On-demand insights (UsageStoreInsights): breakdown, delegation, projects, active sessions,
        //    previous period, advisor. Exact arithmetic on hand-built events (scratch support dir).
        do {
            wipe()
            let store = UsageStore()
            let nowI = Date()
            let tI = cal.startOfDay(for: nowI)
            func ce(_ t: Date, _ model: String, sub: Bool = false, project: String? = "RepoA", branch: String? = "main",
                    input: Int = 0, output: Int = 0, cr: Int = 0, cw: Int = 0, h1: Int = 0, reasoning: Int = 0,
                    session: String = "sA", provider: UsageOrigin = .claudeCode) -> UsageEvent {
                UsageEvent(timestamp: t, provider: provider, source: .transcript, model: model, sessionId: session,
                           projectName: project, inputTokens: input, outputTokens: output, cacheReadTokens: cr,
                           cacheCreationTokens: cw, reasoningTokens: reasoning, tokenAccuracy: .exact,
                           isSubagent: sub, gitBranch: branch, cacheCreation1hTokens: h1)
            }
            let t1 = tI.addingTimeInterval(1)
            var n = 0
            func add(_ e: UsageEvent) { n += 1; store.addTranscriptEvent(e, dedupKey: "ins\(n)"); pump() }
            // main thread: 2 opus-5-5 calls; subagents: 1 opus-5-5, 1 haiku-5-5, 1 unpriced model; 1 ollama; 1 advisor
            add(ce(t1, "claude-opus-5-5", input: 1_000, output: 2_000, cr: 100_000, cw: 10_000, h1: 4_000, reasoning: 500))
            add(ce(t1.addingTimeInterval(1), "claude-opus-5-5", branch: "feat/x", input: 500, output: 1_000))
            add(ce(t1.addingTimeInterval(2), "claude-opus-5-5", sub: true, project: "RepoB", input: 100, output: 400, session: "sB"))
            add(ce(t1.addingTimeInterval(3), "claude-haiku-5-5", sub: true, project: "RepoB", input: 2_000, output: 1_000, cr: 5_000, session: "sB"))
            add(ce(t1.addingTimeInterval(4), "claude-opus-5-6", sub: true, project: "RepoB", input: 700, output: 300, session: "sB"))
            add(ce(t1.addingTimeInterval(5), "qwen3:8b", project: nil, input: 900, output: 90, session: "sO", provider: .ollama))
            add(ce(t1.addingTimeInterval(6), "claude-opus-5-5 (advisor)", input: 10_000, output: 1_500, cr: 20_000, cw: 30_000, session: "sA"))
            add(ce(t1.addingTimeInterval(7), "claude-sonnet-5-5 (advisor)", input: 4_000, output: 500, session: "sA"))

            // breakdown
            let b = store.breakdown(in: .today)
            check(b.calls == 8 && b.freshInput == 1_000 + 500 + 100 + 2_000 + 700 + 900 + 10_000 + 4_000, "breakdown: calls/fresh input (\(b.calls), \(b.freshInput))")
            check(b.cacheWrite1h == 4_000 && b.cacheWrite5m == 6_000 + 30_000 && b.cacheRead == 125_000 && b.reasoning == 500,
                  "breakdown: cache write split 5m/1h, cache read, reasoning (\(b.cacheWrite5m)/\(b.cacheWrite1h))")
            check(b.output == 2_000 + 1_000 + 400 + 1_000 + 300 + 90 + 1_500 + 500, "breakdown: output excludes nothing, reasoning not added")
            let opus1 = (1_000.0 * 4 + 2_000 * 20 + 100_000 * 0.20 + 6_000 * 5 + 4_000 * 8) / 1e6
            let opus2 = (500.0 * 4 + 1_000 * 20) / 1e6
            let opus3 = (100.0 * 4 + 400 * 20) / 1e6
            let haiku = (2_000.0 * 0.10 + 1_000 * 0.50 + 5_000 * 0.01) / 1e6
            let advO = (10_000.0 * 4 + 1_500 * 20 + 20_000 * 0.20 + 30_000 * 5) / 1e6
            let advS = (4_000.0 * 2 + 500 * 10) / 1e6
            check(abs(b.costUSD - (opus1 + opus2 + opus3 + haiku + advO + advS)) < 1e-9, "breakdown: cost sums priced calls only (\(b.costUSD))")
            check(b.unpricedCalls == 1, "breakdown: only the unknown Claude model is unpriced; ollama is free, not unpriced (\(b.unpricedCalls))")
            check(store.breakdown(in: .today, provider: .ollama).calls == 1 && store.breakdown(in: .today, provider: .ollama).costUSD == 0
                  && store.breakdown(in: .today, provider: .ollama).unpricedCalls == 0, "breakdown: provider filter, local model costs $0")

            // delegation
            let d = store.delegation(in: .today)
            check(d.main.calls == 4 && d.subagent.calls == 3, "delegation: main 4 (2 calls + 2 advisor) / subagent 3 (\(d.main.calls)/\(d.subagent.calls))")
            check(d.mainModel == "claude-opus-5-5", "delegation: main model is the most-used main-thread model (\(d.mainModel ?? "nil"))")
            check(d.byModel.first { $0.model == "claude-haiku-5-5" }?.subagent.calls == 1
                  && d.byModel.first { $0.model == "claude-opus-5-5" }?.main.calls == 2, "delegation: by-model split")
            let cf = (100.0 * 4 + 400 * 20) / 1e6 + (2_000.0 * 4 + 1_000 * 20 + 5_000 * 0.20) / 1e6 + (700.0 * 4 + 300 * 20) / 1e6
            _ = cf
            check(d.subagentCounterfactual == nil, "delegation: no counterfactual while a subagent call is unpriced (the sides would not be comparable)")
            check(d.subagent.unpricedCalls == 1, "delegation: unpriced subagent call surfaced")

            // projects
            let ps = store.projects(in: .today)
            let a = ps.first { $0.project == "RepoA" }, bb = ps.first { $0.project == "RepoB" }
            check(a?.usage.calls == 4 && bb?.usage.calls == 3 && ps.contains { $0.project == UsageStore.noProjectLabel },
                  "projects: per resolved project + (no project) bucket")
            check(Set(a?.branches.map(\.branch) ?? []) == ["main", "feat/x"] && a?.branches.first { $0.branch == "feat/x" }?.usage.calls == 1,
                  "projects: per-branch breakdown")
            check(abs((bb?.usage.costUSD ?? -1) - (opus3 + haiku)) < 1e-9, "projects: cost per project")
            check(ps.first?.project == "RepoA", "projects: sorted by cost, descending")
            let top = store.topProject(in: .today, includeCache: true)
            let topExpected = ps.max { ($0.usage.allTokens, $1.project) < ($1.usage.allTokens, $0.project) }
            check(top?.project == topExpected?.project && top?.tokens == topExpected?.usage.allTokens,
                  "topProject: matches the biggest project by tokens incl. cache")
            let topFresh = store.topProject(in: .today, includeCache: false)
            let topFreshExpected = ps.max { ($0.usage.headlineTokens, $1.project) < ($1.usage.headlineTokens, $0.project) }
            check(topFresh?.project == topFreshExpected?.project && topFresh?.tokens == topFreshExpected?.usage.headlineTokens,
                  "topProject: fresh in/out definition")

            // active sessions
            let act = store.activeSessions(since: t1.addingTimeInterval(-1))
            check(Set(act.map(\.sessionId)) == ["sA", "sB", "sO"], "active: every session with an event since the cutoff")
            check(act.first { $0.sessionId == "sB" }?.calls == 3 && act.first { $0.sessionId == "sB" }?.freshTokens == (100 + 400) + (2_000 + 1_000) + (700 + 300),
                  "active: fresh tokens + calls per session")
            check(act.first?.sessionId == "sA" && act.first?.lastModel == "claude-sonnet-5-5 (advisor)", "active: newest activity first, last model")
            check(store.activeSessions(since: t1.addingTimeInterval(60)).isEmpty, "active: nothing after the last event")
            check(act.allSatisfy { !$0.title.isEmpty && !$0.title.contains(" · \($0.sessionId)") },
                  "active: every session carries a display title (never a bare session id)")

            // advisor
            let adv = store.advisorTotals(in: .today)
            check(adv.consults == 2 && adv.averageContextTokens == Double((10_000 + 20_000 + 30_000) + 4_000) / 2, "advisor: consult count + average context")
            check(abs(adv.usage.costUSD - (advO + advS)) < 1e-9 && adv.byModel.map(\.model).sorted() == ["claude-opus-5-5", "claude-sonnet-5-5"],
                  "advisor: priced as base models")

            // previous period: Today -> same clock span yesterday; 28 days -> nil (outside the live window)
            let length = nowI.timeIntervalSince(tI)
            if length > 4 {
                let y = cal.date(byAdding: .day, value: -1, to: tI)!
                add(ce(y.addingTimeInterval(length / 2), "claude-sonnet-5-5", input: 1_000_000, session: "sY"))
                add(ce(y.addingTimeInterval(length + 60), "claude-sonnet-5-5", input: 7_000_000, session: "sY"))   // outside the same-span window
                let prev = store.previousPeriodTotals(for: .today, now: nowI)
                check(prev?.calls == 1 && prev?.freshInput == 1_000_000 && abs((prev?.costUSD ?? 0) - 2.0) < 1e-9,
                      "previous (Today): same clock span yesterday only (\(String(describing: prev?.calls)) calls)")
                let r = store.previousPeriodRange(for: .today, now: nowI)
                check(r?.start == y && abs((r?.duration ?? 0) - length) < 1e-6, "previous (Today): range")
                // 7 days: the preceding window of equal length is [start - L, start)
                let wkStart = cal.date(byAdding: .day, value: -6, to: tI)!
                let wr = store.previousPeriodRange(for: .week, now: nowI)
                check(wr?.end == wkStart && abs((wr?.duration ?? 0) - nowI.timeIntervalSince(wkStart)) < 1e-6, "previous (7 days): contiguous, equal length")
            }
            check(store.previousPeriodTotals(for: .month, now: nowI) == nil, "previous (28 days): nil, not inside the live window")
            check(store.previousPeriodRange(for: .week, now: nowI) != nil && store.previousPeriodRange(for: .month, now: nowI) == nil,
                  "previous: 7 days has a window inside the live 28 days, 28 days does not")
            // DST (injected calendar): the previous Today window is the same WALL-CLOCK span yesterday.
            var ny = Calendar(identifier: .gregorian); ny.timeZone = TimeZone(identifier: "America/New_York")!
            func local(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ mi: Int) -> Date {
                ny.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: mi))!
            }
            // Fall back (Nov 1 2026 is 25 h long): late in the day the old elapsed-seconds rule overran into today.
            let fbNow = local(2026, 11, 1, 23, 30), fbStart = ny.startOfDay(for: fbNow)
            let fb = store.previousPeriodRange(for: .today, now: fbNow, calendar: ny)
            check(fb?.start == local(2026, 10, 31, 0, 0) && fb?.end == local(2026, 10, 31, 23, 30) && (fb?.end ?? .distantFuture) <= fbStart,
                  "previous (Today), fall-back day: same wall clock yesterday, never overlapping today (\(String(describing: fb)))")
            // The previous day is the 25 h one: clamped to its own end.
            let afterNow = local(2026, 11, 2, 23, 59)
            let fb2 = store.previousPeriodRange(for: .today, now: afterNow, calendar: ny)
            check(fb2?.end == local(2026, 11, 1, 23, 59), "previous (Today), day after fall-back: 23:59 yesterday (\(String(describing: fb2?.end)))")
            // Spring forward (Mar 8 2026 is 23 h long): noon today pairs with noon yesterday, not 11:00.
            let sfNow = local(2026, 3, 8, 12, 0)
            let sf = store.previousPeriodRange(for: .today, now: sfNow, calendar: ny)
            check(sf?.end == local(2026, 3, 7, 12, 0), "previous (Today), spring-forward day: noon pairs with noon (\(String(describing: sf?.end)))")

            // History watermark: a window reaching below any watermark (Claude, Codex) has no previous period.
            check(store.previousPeriodRange(for: .today, now: nowI) != nil && store.previousPeriodRange(for: .week, now: nowI) != nil,
                  "previous: available before any watermark moves")
            store.replayFinished(coverThrough: tI.addingTimeInterval(-3 * 86_400)); pump()
            check(store.previousPeriodRange(for: .today, now: nowI) != nil, "previous (Today): yesterday is above a 3-day-old watermark")
            check(store.previousPeriodRange(for: .week, now: nowI) == nil && store.previousPeriodTotals(for: .week, now: nowI) == nil,
                  "previous (7 days): nil when its window dips below the Claude watermark")
            store.mergeCodexHistorical([:], coverThrough: tI.addingTimeInterval(-43_200)); pump()
            check(store.previousPeriodRange(for: .today, now: nowI) == nil,
                  "previous (Today): nil when the Codex watermark is above yesterday's start")
            check(store.eventsAreSorted, "insights fixtures kept events sorted")
        }

        // 7. Advisor attribution + counterfactual, active-session token definition (own scratch store).
        do {
            wipe()
            let store = UsageStore()
            let nowI = Date()
            let t1 = cal.startOfDay(for: nowI).addingTimeInterval(1)
            func ce(_ t: Date, _ model: String, sub: Bool = false, input: Int = 0, output: Int = 0, cr: Int = 0, cw: Int = 0,
                    session: String = "sA", acc: MetricAccuracy = .exact) -> UsageEvent {
                UsageEvent(timestamp: t, provider: .claudeCode, source: .transcript, model: model, sessionId: session,
                           projectName: "RepoA", inputTokens: input, outputTokens: output, cacheReadTokens: cr,
                           cacheCreationTokens: cw, reasoningTokens: 0, tokenAccuracy: acc, isSubagent: sub,
                           gitBranch: "main", cacheCreation1hTokens: 0)
            }
            var n = 0
            func add(_ e: UsageEvent) { n += 1; store.addTranscriptEvent(e, dedupKey: "adv\(n)"); pump() }
            add(ce(t1, "claude-opus-5-5", input: 1_000, output: 2_000, cr: 50_000, cw: 10_000))
            add(ce(t1.addingTimeInterval(1), "claude-opus-5-5", input: 500, output: 1_000, acc: .estimated))
            add(ce(t1.addingTimeInterval(2), "claude-sonnet-5-5", sub: true, input: 100, output: 400, cr: 2_000, session: "sB"))
            add(ce(t1.addingTimeInterval(3), "claude-haiku-5-5", sub: true, input: 2_000, output: 1_000, cr: 5_000, session: "sB"))
            add(ce(t1.addingTimeInterval(4), "claude-opus-5-5 (advisor)", input: 10_000, output: 1_500, session: "sA"))
            add(ce(t1.addingTimeInterval(5), "claude-opus-5-5 (advisor)", sub: true, input: 8_000, output: 900, session: "sB"))
            add(ce(t1.addingTimeInterval(6), "claude-opus-5-5 (advisor)", sub: true, input: 6_000, output: 700, session: "sB"))
            let d = store.delegation(in: .today)
            let own = (100.0 * 2 + 400 * 10 + 2_000 * 0.10) / 1e6 + (2_000.0 * 0.10 + 1_000 * 0.50 + 5_000 * 0.01) / 1e6
            let atMain = (100.0 * 4 + 400 * 20 + 2_000 * 0.20) / 1e6 + (2_000.0 * 4 + 1_000 * 20 + 5_000 * 0.20) / 1e6
            let cf = d.subagentCounterfactual
            check(d.mainModel == "claude-opus-5-5" && cf?.calls == 2
                  && abs((cf?.atOwnRates ?? -1) - own) < 1e-12 && abs((cf?.atMainModelRates ?? -1) - atMain) < 1e-12,
                  "counterfactual: advisor consults excluded from BOTH sides (own \(String(describing: cf?.atOwnRates)) vs \(own), main \(String(describing: cf?.atMainModelRates)) vs \(atMain))")
            check(d.subagent.calls == 4 && d.main.calls == 3, "delegation: advisor consults sit in the thread that made them (main \(d.main.calls), sub \(d.subagent.calls))")
            let adv = store.advisorTotals(in: .today)
            check(adv.consults == 3 && adv.inMainThread == 1 && adv.inSubagents == 2, "advisor: consults split main \(adv.inMainThread) / subagent \(adv.inSubagents)")
            let act = store.activeSessions(since: t1.addingTimeInterval(-1))
            let sA = act.first { $0.sessionId == "sA" }
            check(sA?.freshTokens == 1_000 + 2_000 + 500 + 1_000 + 10_000 + 1_500 && sA?.cacheTokens == 60_000 && sA?.estimatedCalls == 1,
                  "active: fresh + cache accumulated separately, estimated calls counted (\(String(describing: sA?.freshTokens))/\(String(describing: sA?.cacheTokens))/\(String(describing: sA?.estimatedCalls)))")
            check(store.topProject(in: .today, includeCache: false)?.estimatedCalls == 1, "topProject: carries its estimated-call count")
            let prevTokens = store.previousPeriodTokenTotals(for: .week, now: nowI)
            check(prevTokens == nil || (prevTokens!.costUSD == 0 && prevTokens!.unpricedCalls == 0), "previous tokens-only totals carry no pricing")
        }

        print(failures == 0 ? "store checks passed" : "store checks FAILED: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
