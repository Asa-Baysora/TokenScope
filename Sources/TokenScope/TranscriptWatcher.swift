import Foundation

/// Tails Claude Code session transcripts (~/.claude/projects/**/*.jsonl, plus any
/// `ExtraClaudeProjectDirs` roots for CLAUDE_CONFIG_DIR sessions) and turns
/// every assistant message's `usage` block into a UsageEvent. Covers native Claude
/// and Claude Code pointed at Ollama alike, with exact per-call token counts.
final class TranscriptWatcher {
    private let store: UsageStore
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private let queue = DispatchQueue(label: "tokenscope.transcripts", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var offsets: [String: UInt64] = [:]
    private var parser = ClaudeTranscriptParser()

    private var cutoff = Date.distantPast        // events-window boundary (whole days)
    /// PER ROOT (schema 3): history for that root is already complete through its
    /// value (bounded below by now − 366 d). A root with no entry yet (added at
    /// runtime) is absent: nothing is backfilled for it until the next launch.
    private var rootFrom: [String: Date] = [:]
    private var rootBackfilling: [String: Bool] = [:]
    private var backfilling = false
    /// File path -> root path it was enumerated under (first root wins for nested roots).
    private var fileRoot: [String: String] = [:]
    private var backfillBestByKey: [String: (event: UsageEvent, root: String)] = [:]

    /// Test seam: the resolved root set. Production resolves from defaults + home.
    struct RootSet {
        var existing: [URL]
        var kinds: [String: ClaudeProjectRoots.Kind]
        var rejected: [String] = []
    }
    private let rootsProvider: (() -> RootSet)?

    init(store: UsageStore, rootsProvider: (() -> RootSet)? = nil) {
        self.store = store
        self.rootsProvider = rootsProvider
    }

    func start() {
        queue.async {
            self.bulkReplay = true
            self.bootstrap()
            self.scan()
            self.flushReplayBatch()
            self.bulkReplay = false
            if self.backfilling {
                // One additive batch across roots (each root holds different messages);
                // per-root stats are logged so a silent root is visible.
                var batch: [String: DayAgg] = [:]
                var stats: [String: (events: Int, days: Set<String>, out: Int)] = [:]
                for (event, root) in self.backfillBestByKey.values {
                    let day = UsageStore.dayKey(event.timestamp)
                    batch[day, default: DayAgg()].add(event)
                    var st = stats[root] ?? (0, [], 0)
                    st.events += 1; st.days.insert(day); st.out += event.outputTokens
                    stats[root] = st
                }
                for root in stats.keys.sorted() {
                    let st = stats[root]!
                    let days = st.days.sorted()
                    FileLog.log("claude backfill [\(self.label(root))] \(root): \(st.events) events, \(st.out) output tokens over \(days.count) days (\(days.first ?? "-")..\(days.last ?? "-")), from \(UsageStore.dayKey(self.rootFrom[root] ?? .distantPast))")
                }
                // Exact Ollama-routed transcript events let the store shadow journaled
                // proxy records that aged out while closed (see foldPendingAged).
                let twins = self.backfillBestByKey.values.map(\.event).filter {
                    $0.provider == .ollama && $0.tokenAccuracy == .exact
                }
                let covered = self.roots.map(\.path).filter { self.rootBackfilling[$0] == true }
                self.store.mergeHistorical(batch, ollamaTwins: twins,
                                           coveredRoots: covered, coverThrough: self.cutoff)
                self.backfillBestByKey = [:]
                self.backfilling = false
            }
            self.store.replayFinished(coverThrough: self.cutoff, roots: self.roots.map(\.path))
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 3.0, repeating: 1.0, leeway: .milliseconds(300))  // coalescing; logic counts ticks, not exact seconds
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.cutoff = self.store.eventsCutoff
            self.scan()
        }
        t.resume()
        timer = t
    }

    /// Stops the poll timer (tests; the app never stops it).
    func stop() { timer?.cancel(); timer = nil }

    /// Lines newer than the events cutoff replay into the live window; older lines
    /// not yet covered by the persisted daily history get aggregated into it
    /// (backfill). Files whose mtime predates the covered range hold nothing new —
    /// mtime is the file's newest event — and start at EOF.
    private func bootstrap() {
        cutoff = store.eventsCutoff
        let ancient = Date().addingTimeInterval(-366 * 86400)
        refreshRoots(seed: false)
        // Main-queue read (like the Codex side): watermarks are written on main.
        // Primary + extra roots were covered by the pre-3 shared watermark; Cowork
        // post-dates it, so it is "never seen" and starts at `ancient`.
        let wms = store.resolveRootWatermarks(
            roots: roots.map(\.path),
            seedLegacy: Set(roots.filter { rootKinds[$0.path] != .cowork }.map(\.path)))
        rootFrom = [:]
        rootBackfilling = [:]
        for r in roots {
            let from = max(wms[r.path] ?? ancient, ancient)
            rootFrom[r.path] = from
            rootBackfilling[r.path] = from < cutoff
        }
        backfilling = rootBackfilling.values.contains(true)
        var read = 0
        for u in jsonlFiles() {
            let vals = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = vals?.contentModificationDate ?? .distantPast
            if mtime < (rootFrom[fileRoot[u.path] ?? ""] ?? .distantPast) {
                offsets[u.path] = UInt64(vals?.fileSize ?? 0)
            } else {
                read += 1
            }
        }
        let per = roots.map { "\(label($0.path)) from \(UsageStore.dayKey(rootFrom[$0.path] ?? .distantPast))" }.joined(separator: "; ")
        FileLog.log("transcript watcher started; reading \(read) files (events since \(UsageStore.dayKey(cutoff)); per-root backfill: \(per))")
    }

    private func label(_ root: String) -> String { (rootKinds[root] ?? .extra).label }

    private var roots: [URL] = []
    private var knownRoots: Set<String> = []
    private var rootsSignature = ""

    private var rootKinds: [String: ClaudeProjectRoots.Kind] = [:]

    private func enumerate(_ root: URL) -> [URL] {
        ClaudeProjectRoots.enumerateTranscripts(root: root, kind: rootKinds[root.path] ?? .extra)
    }

    /// Re-resolves the roots (one defaults read + a few stats; called at bootstrap
    /// and on each full walk, so a root created later is picked up). A root that
    /// was not present at bootstrap has its existing files seeded to EOF: only new
    /// activity is counted until restart, so history is never replayed at runtime
    /// (that would double-count against proxy events). Logs the root set once per
    /// change.
    private func refreshRoots(seed: Bool) {
        let resolved: RootSet
        if let rootsProvider {
            resolved = rootsProvider()
        } else {
            let d = UserDefaults.standard.object(forKey: ClaudeProjectRoots.defaultsKey)
            let r = ClaudeProjectRoots.resolveDetailed(
                extra: ClaudeProjectRoots.entries(from: d), home: home)
            resolved = RootSet(
                existing: ClaudeProjectRoots.existing(extra: ClaudeProjectRoots.entries(from: d), home: home),
                kinds: r.kinds, rejected: r.rejected)
        }
        let existing = resolved.existing
        let r = (kinds: resolved.kinds, rejected: resolved.rejected)
        let paths = Set(existing.map(\.path))
        if seed {
            for root in existing where !knownRoots.contains(root.path) {
                for u in enumerate(root) where offsets[u.path] == nil {
                    offsets[u.path] = UInt64(((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0)
                }
            }
        }
        knownRoots = paths
        rootKinds = r.kinds
        roots = existing
        let sig = existing.map(\.path).joined(separator: "|") + "#" + r.rejected.joined(separator: "|")
        if sig != rootsSignature {
            rootsSignature = sig
            var msg = "claude transcript roots: " + existing.map(\.path).joined(separator: ", ")
            if !r.rejected.isEmpty { msg += " (rejected: \(r.rejected.joined(separator: ", ")))" }
            FileLog.log(msg)
        }
    }

    /// One incremental walker per root (`TranscriptWalk`); state lives as long as the root.
    private var walkers: [String: TranscriptWalk] = [:]

    private func walker(for root: URL) -> TranscriptWalk {
        walkers[root.path] ?? TranscriptWalk(root: root, kind: rootKinds[root.path] ?? .extra)
    }

    /// Every transcript, from a FULL (unconditional) walk of every root; also resets
    /// each walker's directory state. Used at bootstrap and by the backstop pass.
    private func jsonlFiles() -> [URL] {
        var out: [URL] = []
        var seen = Set<String>()
        walkers = walkers.filter { knownRoots.contains($0.key) }
        for root in roots {
            var w = walker(for: root)
            let paths = w.walk(full: true).all.sorted()
            walkers[root.path] = w
            for path in paths where seen.insert(path).inserted {  // nested roots: first root wins
                out.append(URL(fileURLWithPath: path))
                fileRoot[path] = root.path
            }
        }
        return out
    }

    /// Transcripts first seen by an INCREMENTAL walk (changed directories only).
    private func newJSONLFiles() -> [URL] {
        var out: [URL] = []
        walkers = walkers.filter { knownRoots.contains($0.key) }
        for root in roots {
            var w = walker(for: root)
            let added = w.walk(full: false).added
            walkers[root.path] = w
            for path in added where fileRoot[path] == nil {   // nested roots: first root wins
                out.append(URL(fileURLWithPath: path))
                fileRoot[path] = root.path
            }
        }
        return out
    }

    // Cadence: a full directory walk + stat of all files is expensive (hundreds of
    // files). Almost always only the current session file is being written, so we
    // stat just the "hot" files (modified recently) every tick, and do a full walk
    // only every Nth tick to discover new files. Cuts idle work from O(all files)
    // per second to ~O(1).
    private var tick = 0
    private var activePaths: Set<String> = []
    private static let fullScanEveryTicks = 10        // periodic discovery pass every ~10s
    /// Unconditional full walk (every directory re-listed, every file stat'ed): at
    /// startup (tick 0) and then every 300 ticks (~5 min). The ~10 s passes in between
    /// only stat directories and list the ones whose mtime changed.
    private static let fullBackstopEveryTicks = 300
    private static let hotWindow: TimeInterval = 180  // "active" = written in last 3 min

    private func scan() {
        if tick % Self.fullBackstopEveryTicks == 0 {
            fullScan()
        } else if tick % Self.fullScanEveryTicks == 0 {
            incrementalScan()
        } else {
            for path in activePaths { checkFile(URL(fileURLWithPath: path)) }
        }
        tick += 1
    }

    private func fullScan() {
        refreshRoots(seed: true)
        let hotCutoff = Date().addingTimeInterval(-Self.hotWindow)
        var active: Set<String> = []
        for u in jsonlFiles() {
            let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = UInt64(vals?.fileSize ?? 0)
            let off = offsets[u.path] ?? 0
            if size > off { readNew(u, from: off) }
            else if size < off { offsets[u.path] = size }
            if (vals?.contentModificationDate ?? .distantPast) > hotCutoff { active.insert(u.path) }
        }
        activePaths = active
    }

    /// Periodic pass (~10 s): (1) incremental discovery — new files/directories appear as
    /// a changed parent-directory mtime; (2) a raw `lstat` of EVERY known transcript for
    /// size + mtime, so an append to a COLD file (a resumed session after >3 min idle;
    /// appends never change the directory mtime) is read within ~10 s exactly as the old
    /// walk did, and the hot set is recomputed from the same stat. The cost the old walk
    /// paid was FileManager + `URL.resourceValues`, not the stat itself.
    private func incrementalScan() {
        refreshRoots(seed: true)
        _ = newJSONLFiles()        // advances each walker; records `fileRoot` for new files
        let hotCutoff = Date().addingTimeInterval(-Self.hotWindow)
        var active: Set<String> = []
        for root in roots {
            for path in walkers[root.path]?.knownFiles ?? [] where fileRoot[path] == root.path {
                guard let st = TranscriptWalk.fileStat(path) else { continue }
                let off = offsets[path] ?? 0
                if st.size > off { readNew(URL(fileURLWithPath: path), from: off) }
                else if st.size < off { offsets[path] = st.size }
                if st.mtime > hotCutoff { active.insert(path) }
            }
        }
        activePaths = active
    }

    private func checkFile(_ url: URL) {
        let size = ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize).map(UInt64.init) ?? 0
        let off = offsets[url.path] ?? 0
        if size > off { readNew(url, from: off) }
        else if size < off { offsets[url.path] = size }
    }

    /// Per-file values computed once per read, not once per line.
    private final class FileContext {
        let url: URL
        let path: String
        let root: String
        let fileSession: String
        private var mtimeResolved = false
        private var mtimeValue: Date?
        init(_ url: URL, root: String) {
            self.url = url
            self.root = root
            path = url.path
            fileSession = url.deletingPathExtension().lastPathComponent
        }
        /// Consulted lazily, only while a file has produced no timestamp yet.
        func mtime() -> Date? {
            if !mtimeResolved {
                mtimeResolved = true
                mtimeValue = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            }
            return mtimeValue
        }
    }

    /// Chunked (2 MB) read from `offset`: each complete line is handed to `parse`
    /// straight out of the read buffer; a partial trailing line is carried across
    /// chunks and, at EOF, re-read next tick (the offset only advances past
    /// complete lines). One autorelease pool per file keeps Foundation temporaries
    /// from piling up across the whole replay.
    private func readNew(_ url: URL, from offset: UInt64) {
        autoreleasepool {
            let ctx = FileContext(url, root: fileRoot[url.path] ?? "")
            let end = TranscriptIO.forEachLine(path: ctx.path, from: offset) { raw, _ in
                parse(raw, ctx)
            }
            offsets[ctx.path] = end
        }
    }

    // Cheap byte-level pre-filter so bulk replay doesn't JSON-decode every line;
    // assistant lines always contain this, anything else that does just gets decoded.
    // (SIMD marker scan over the raw read buffer — no Data wrapper is built unless a marker hits.)
    private static let assistantMarker = TranscriptIO.Needle("\"assistant\"")
    private static let aiTitleMarker = TranscriptIO.Needle("\"ai-title\"")
    private static let summaryMarker = TranscriptIO.Needle("\"type\":\"summary\"")
    private static let userMarker = TranscriptIO.Needle("\"type\":\"user\"")
    /// ai-title / summary records are a few hundred bytes; never scan a multi-MB
    /// tool-result line for them.
    private static let maxTitleLine = 16 * 1024

    private var fallbackNamed = Set<String>()   // sessions with a first-message name sent

    /// Non-assistant lines that name the session. Authoritative source is the
    /// `{"type":"ai-title","aiTitle":"…"}` line — the exact name Claude Code
    /// generates and shows in /resume. Older Claude Code wrote `"summary"`
    /// lines instead; both are honored. Sessions with neither fall back to the
    /// first real user message.
    private func handleMeta(_ raw: UnsafeRawBufferPointer, _ ctx: FileContext) {
        let fileSession = ctx.fileSession
        if raw.count <= Self.maxTitleLine && TranscriptIO.contains(raw, Self.aiTitleMarker) {
            let data = TranscriptIO.data(raw)
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               obj["type"] as? String == "ai-title",
               let title = (obj["aiTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                store.setSessionName(obj["sessionId"] as? String ?? fileSession, title)
            }
            return
        }
        if raw.count <= Self.maxTitleLine && TranscriptIO.contains(raw, Self.summaryMarker) {
            let data = TranscriptIO.data(raw)
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               obj["type"] as? String == "summary",
               let s = (obj["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty {
                store.setSessionName(fileSession, s)
            }
            return
        }
        guard !fallbackNamed.contains(fileSession),
              TranscriptIO.contains(raw, Self.userMarker) else { return }
        let data = TranscriptIO.data(raw)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["type"] as? String == "user",
              obj["isMeta"] as? Bool != true,
              let msg = obj["message"] as? [String: Any] else { return }
        var text: String?
        if let s = msg["content"] as? String {
            text = s
        } else if let blocks = msg["content"] as? [[String: Any]] {
            for block in blocks where block["type"] as? String == "text" {
                text = block["text"] as? String
                break
            }
        }
        guard var t = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !t.isEmpty, !t.hasPrefix("<"), !t.hasPrefix("Caveat:") else { return }
        t = t.replacingOccurrences(of: "\n", with: " ")
        if t.count > 60 { t = String(t.prefix(60)) + "…" }
        fallbackNamed.insert(fileSession)
        store.setSessionName(obj["sessionId"] as? String ?? fileSession, t, fallback: true)
    }

    private func parse(_ raw: UnsafeRawBufferPointer, _ ctx: FileContext) {
        guard TranscriptIO.contains(raw, Self.assistantMarker) else {
            handleMeta(raw, ctx)
            return
        }
        let observations = parser.parse(
            TranscriptIO.data(raw), fileKey: ctx.path, fileSession: ctx.fileSession, root: ctx.root,
            mtime: { ctx.mtime() })
        for obs in observations { route(obs.event, key: obs.dedupKey, root: ctx.root) }
    }

    /// Launch replay hands events to the main actor in batches (one main hop, one
    /// sort/merge, one publish per batch) instead of one `main.async` per line.
    /// Live tailing after the replay stays per-line.
    private static let replayBatchSize = 500
    private var bulkReplay = false
    private var replayBatch: [(event: UsageEvent, dedupKey: String)] = []

    private func flushReplayBatch() {
        guard !replayBatch.isEmpty else { return }
        let batch = replayBatch
        replayBatch = []
        replayBatch.reserveCapacity(Self.replayBatchSize)
        store.ingest(batch: batch)
    }

    private func route(_ event: UsageEvent, key: String, root: String) {
        // Streaming writes can repeat a message across lines. Keep the strongest
        // occurrence so a partial/zero rewrite cannot suppress finalized usage.
        // The ROOT's persisted watermark: events below it are already in history
        // even when it sits above `cutoff` (an overflow fold advanced it). A root
        // with a lower watermark (e.g. Cowork) still backfills the same dates.
        let from = rootFrom[root] ?? .distantPast
        switch HistoryFold.route(event.timestamp, cutoff: cutoff,
                                 backfilling: rootBackfilling[root] ?? false,
                                 backfillFrom: from, watermark: from) {
        case .live:
            if bulkReplay {
                replayBatch.append((event, key))
                if replayBatch.count >= Self.replayBatchSize { flushReplayBatch() }
            } else {
                store.addTranscriptEvent(event, dedupKey: key)
            }
        case .backfill:
            if let existing = backfillBestByKey[key] {
                backfillBestByKey[key] = (EventReconciler.preferred(existing.event, event), existing.root)
            } else {
                backfillBestByKey[key] = (event, root)
            }
        case .drop:
            break
        }
    }
}
