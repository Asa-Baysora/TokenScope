import Foundation

/// Framework-free checks for Claude Code transcript root resolution. Run with:
/// swiftc Sources/TokenScope/ClaudeProjectRoots.swift Sources/TokenScope/TranscriptWalk.swift tools/verify-claude-roots.swift -o /tmp/tokenscope-roots-checks && /tmp/tokenscope-roots-checks
@main
struct RootChecks {
    static func expect(_ ok: Bool, _ msg: String) {
        if !ok { FileHandle.standardError.write(Data("FAIL: \(msg)\n".utf8)); exit(1) }
    }

    static func main() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("ts-roots-\(UUID().uuidString)")
        let home = tmp.appendingPathComponent("home")
        try fm.createDirectory(at: home.appendingPathComponent(".claude/projects"), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appendingPathComponent("lean/projects"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let h = home.resolvingSymlinksInPath().path

        let none = ClaudeProjectRoots.resolve(extra: [], home: home, includeCowork: true).map(\.path)
        expect(none == ["\(h)/.claude/projects"], "default root only when no extras")

        let tilde = ClaudeProjectRoots.resolve(extra: ["~/x/projects"], home: home).map(\.path)
        expect(tilde.count == 2 && tilde[1] == NSHomeDirectory() + "/x/projects", "~ expands")

        let dup = ClaudeProjectRoots.resolve(
            extra: ["\(h)/lean/projects", "\(h)/lean/projects/", "\(h)/lean/../lean/projects",
                    "\(h)/.claude/projects", "", "relative/dir"], home: home).map(\.path)
        expect(dup == ["\(h)/.claude/projects", "\(h)/lean/projects"],
               "dedups after standardisation, drops default dup, empty and relative: \(dup)")

        let ex = ClaudeProjectRoots.existing(
            extra: ["\(h)/lean/projects", "\(h)/missing/projects"], home: home).map(\.path)
        expect(ex == ["\(h)/.claude/projects", "\(h)/lean/projects"], "missing dirs skipped: \(ex)")

        try fm.createDirectory(at: home.appendingPathComponent("missing/projects"), withIntermediateDirectories: true)
        let later = ClaudeProjectRoots.existing(
            extra: ["\(h)/missing/projects"], home: home).map(\.path)
        expect(later.contains("\(h)/missing/projects"), "dir created later is picked up")

        // symlinked root (last component a symlink) resolves to its target
        try fm.createDirectory(at: tmp.appendingPathComponent("real/projects"), withIntermediateDirectories: true)
        let link = tmp.appendingPathComponent("linkroot")
        try fm.createSymbolicLink(at: link, withDestinationURL: tmp.appendingPathComponent("real/projects"))
        let sym = ClaudeProjectRoots.existing(extra: [link.path], home: home).map(\.path)
        expect(sym.contains(tmp.resolvingSymlinksInPath().path + "/real/projects"), "symlinked root resolved: \(sym)")

        // config dir given instead of its projects subdir -> <dir>/projects
        let cfg = ClaudeProjectRoots.resolve(extra: ["\(h)/lean"], home: home).map(\.path)
        expect(cfg == ["\(h)/.claude/projects", "\(h)/lean/projects"], "config dir maps to projects: \(cfg)")
        let nosub = ClaudeProjectRoots.resolve(extra: ["\(h)/plain"], home: home).map(\.path)
        expect(nosub.last == "\(h)/plain", "entry without projects subdir kept as-is: \(nosub)")

        // broad roots rejected
        let broad = ClaudeProjectRoots.resolveDetailed(extra: ["/", h, "\(h)/"], home: home)
        expect(broad.roots.map(\.path) == ["\(h)/.claude/projects"] && broad.rejected.count == 3,
               "/ and $HOME rejected: \(broad)")

        // Cowork root: missing dir -> not included (even when enabled)
        let cw = ClaudeProjectRoots.coworkRoot(home: home)
        expect(ClaudeProjectRoots.resolve(extra: [], home: home, includeCowork: true).map(\.path)
               == ["\(h)/.claude/projects"], "missing cowork dir omitted")
        try fm.createDirectory(at: cw, withIntermediateDirectories: true)
        let cwp = "\(h)/Library/Application Support/Claude/local-agent-mode-sessions"
        // ordering: primary, cowork, then extras
        let ord = ClaudeProjectRoots.resolveDetailed(extra: ["\(h)/lean/projects"], home: home, includeCowork: true)
        expect(ord.roots.map(\.path) == ["\(h)/.claude/projects", cwp, "\(h)/lean/projects"], "order: \(ord.roots)")
        expect(ord.kinds[cwp] == .cowork && ord.kinds["\(h)/.claude/projects"] == .primary
               && ord.kinds["\(h)/lean/projects"] == .extra && ClaudeProjectRoots.Kind.cowork.label == "Cowork",
               "kinds/labels")
        // dedup against user-supplied duplicates of the same path (trailing slash, ..)
        let dd = ClaudeProjectRoots.resolveDetailed(
            extra: [cwp, cwp + "/", "\(h)/Library/../Library/Application Support/Claude/local-agent-mode-sessions"],
            home: home, includeCowork: true)
        expect(dd.roots.map(\.path) == ["\(h)/.claude/projects", cwp] && dd.kinds[cwp] == .cowork,
               "cowork dedup keeps built-in kind: \(dd.roots)")
        // dedup also holds when the user lists it and the built-in is off: it becomes an extra
        let off = ClaudeProjectRoots.resolveDetailed(extra: [cwp], home: home, includeCowork: false)
        expect(off.roots.map(\.path) == ["\(h)/.claude/projects", cwp] && off.kinds[cwp] == .extra,
               "opt-out leaves explicit extra intact")
        // opt-out
        expect(ClaudeProjectRoots.resolve(extra: [], home: home, includeCowork: false).map(\.path)
               == ["\(h)/.claude/projects"], "opt-out drops cowork")
        expect(ClaudeProjectRoots.existing(extra: [], home: home, includeCowork: true).map(\.path)
               == ["\(h)/.claude/projects", cwp], "existing includes cowork")
        // defaults parsing (isolated suite)
        let suite = UserDefaults(suiteName: "ts-roots-\(UUID().uuidString)")!
        expect(ClaudeProjectRoots.coworkEnabled(defaults: suite), "default on")
        suite.set(false, forKey: ClaudeProjectRoots.includeCoworkKey)
        expect(!ClaudeProjectRoots.coworkEnabled(defaults: suite), "false turns off")
        suite.set(true, forKey: ClaudeProjectRoots.includeCoworkKey)
        expect(ClaudeProjectRoots.coworkEnabled(defaults: suite), "true on")
        suite.set("NO", forKey: ClaudeProjectRoots.includeCoworkKey)
        expect(!ClaudeProjectRoots.coworkEnabled(defaults: suite), "string NO turns off")
        // audit.jsonl is skipped, other transcripts are not
        expect(ClaudeProjectRoots.isIgnoredTranscript(URL(fileURLWithPath: "/x/local_a/audit.jsonl"))
               && !ClaudeProjectRoots.isIgnoredTranscript(URL(fileURLWithPath: "/x/subagents/agent-1.jsonl"))
               && !ClaudeProjectRoots.isIgnoredTranscript(URL(fileURLWithPath: "/x/abc.jsonl")), "audit filter")
        try? fm.removeItem(at: cw)

        // Cowork transcripts live under hidden `.claude/` directories: the enumerator must
        // descend into those (only for the Cowork kind), keep ignoring hidden files,
        // audit.jsonl, node_modules and other hidden directories.
        let tree = tmp.appendingPathComponent("tree")
        func touch(_ rel: String) throws {
            let u = tree.appendingPathComponent(rel)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}\n".utf8).write(to: u)
        }
        let sess = "a/b/local_1"
        try touch("\(sess)/.claude/projects/-p/s1.jsonl")
        try touch("\(sess)/.claude/projects/-p/s1/subagents/agent-1.jsonl")
        try touch("\(sess)/.claude/projects/-p/.hidden.jsonl")
        try touch("\(sess)/audit.jsonl")
        try touch("\(sess)/.claude/audit.jsonl")
        try touch("\(sess)/.git/objects/x.jsonl")
        try touch("\(sess)/outputs/node_modules/pkg/x.jsonl")
        try touch("\(sess)/outputs/ok.jsonl")
        try touch("a/b/local_2/.claude/projects/-q/s2.jsonl")
        let treeRoot = tree.resolvingSymlinksInPath().path
        let cowork = ClaudeProjectRoots.enumerateTranscripts(root: tree, kind: .cowork)
            .map { $0.resolvingSymlinksInPath().path.replacingOccurrences(of: treeRoot + "/", with: "") }.sorted()
        expect(cowork == ["\(sess)/.claude/projects/-p/s1.jsonl",
                          "\(sess)/.claude/projects/-p/s1/subagents/agent-1.jsonl",
                          "\(sess)/outputs/ok.jsonl",
                          "a/b/local_2/.claude/projects/-q/s2.jsonl"],
               "cowork root yields .claude transcripts, skips hidden files/dirs, audit.jsonl, node_modules: \(cowork)")
        let primary = ClaudeProjectRoots.enumerateTranscripts(root: tree, kind: .primary)
            .map { $0.resolvingSymlinksInPath().path.replacingOccurrences(of: treeRoot + "/", with: "") }.sorted()
        expect(primary == ["\(sess)/outputs/ok.jsonl"], "primary/extra roots keep skipping every hidden directory: \(primary)")
        expect(ClaudeProjectRoots.enumerateTranscripts(root: tree.appendingPathComponent("missing"), kind: .cowork).isEmpty,
               "missing root enumerates to nothing")

        // tolerant parsing
        expect(ClaudeProjectRoots.entries(from: " /a \n") == ["/a"], "bare string, trimmed")
        expect(ClaudeProjectRoots.entries(from: ["/a", 3, "", " /b "] as [Any]) == ["/a", "/b"], "array, non-strings dropped")
        expect(ClaudeProjectRoots.entries(from: nil).isEmpty && ClaudeProjectRoots.entries(from: 5).isEmpty, "nil/other ignored")


        // TranscriptWalk parity with the enumerator + incremental behavior.
        for kind in [ClaudeProjectRoots.Kind.primary, .cowork] {
            try fm.createDirectory(at: tmp.appendingPathComponent("walk-\(kind.rawValue)"), withIntermediateDirectories: true)
            // Production roots are symlink-resolved (resolveDetailed); mirror that here.
            let wr = tmp.appendingPathComponent("walk-\(kind.rawValue)", isDirectory: true).resolvingSymlinksInPath()
            func touch(_ rel: String) throws {
                let u = wr.appendingPathComponent(rel)
                try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("x\n".utf8).write(to: u)
            }
            for f in ["p1/a.jsonl", "p1/s1/subagents/agent-1.jsonl", "p1/audit.jsonl", "p1/.hidden.jsonl", "p1/notes.txt",
                      "p2/node_modules/pkg/x.jsonl", ".claude/projects/q/c.jsonl", ".git/x.jsonl", "p3/.cache/y.jsonl"] { try touch(f) }
            try fm.createSymbolicLink(at: wr.appendingPathComponent("p1/link.jsonl"), withDestinationURL: wr.appendingPathComponent("p1/a.jsonl"))
            // FileManager's enumerator drops a leading /private from /private/var temp paths; real roots
            // (under $HOME) are unaffected, so compare modulo that prefix.
            func norm(_ paths: [String]) -> Set<String> { Set(paths.map { $0.hasPrefix("/private/var") ? String($0.dropFirst(8)) : $0 }) }
            let want = norm(ClaudeProjectRoots.enumerateTranscripts(root: wr, kind: kind).map(\.path))
            var w = TranscriptWalk(root: wr, kind: kind)
            let first = w.walk(full: false)   // first visit lists everything
            expect(norm(first.added) == want, "walk(\(kind)) first pass == enumerator: \(norm(first.added).symmetricDifference(want))")
            expect(norm(w.walk(full: true).all) == want, "walk(\(kind)) full pass == enumerator")
            let idle = w.walk(full: false)
            expect(idle.added.isEmpty && idle.dirsListed == 0 && idle.dirsStatted > 0, "idle pass lists nothing (stat'ed \(idle.dirsStatted))")
            try touch("p1/s1/subagents/agent-2.jsonl")       // deep new file: only its own dir's mtime changes
            let deep = w.walk(full: false)
            expect(deep.added == [wr.path + "/p1/s1/subagents/agent-2.jsonl"] && deep.dirsListed == 1, "deep new file found by listing 1 dir (listed \(deep.dirsListed))")
            try touch("p4/new/n.jsonl")                      // new directory tree
            expect(w.walk(full: false).added == [wr.path + "/p4/new/n.jsonl"], "new directory tree found")
            try fm.removeItem(at: wr.appendingPathComponent("p1/a.jsonl"))
            _ = w.walk(full: false)
            expect(!Set(w.walk(full: true).all).contains(wr.path + "/p1/a.jsonl"), "deleted file forgotten")
            try fm.removeItem(at: wr.appendingPathComponent("p4"))
            _ = w.walk(full: false)
            expect(!Set(w.walk(full: true).all).contains(wr.path + "/p4/new/n.jsonl"), "deleted directory forgotten")
            let after = norm(ClaudeProjectRoots.enumerateTranscripts(root: wr, kind: kind).map(\.path))
            expect(norm(w.walk(full: true).all) == after, "walk(\(kind)) still equals enumerator after mutations")
        }

        // Symlinked transcripts are skipped by both the enumerator and the walk.
        do {
            let lr = tmp.appendingPathComponent("walk-links", isDirectory: true)
            try fm.createDirectory(at: lr.appendingPathComponent("p"), withIntermediateDirectories: true)
            let real = lr.resolvingSymlinksInPath().appendingPathComponent("p/real.jsonl")
            try Data("x\n".utf8).write(to: real)
            try fm.createSymbolicLink(at: real.deletingLastPathComponent().appendingPathComponent("ln.jsonl"), withDestinationURL: real)
            let root = lr.resolvingSymlinksInPath()
            var w = TranscriptWalk(root: root, kind: .primary)
            expect(w.walk(full: true).all == [real.path], "walk skips a symlinked .jsonl: \(w.knownFiles)")
            expect(ClaudeProjectRoots.enumerateTranscripts(root: root, kind: .primary).map(\.path.self).filter { $0.hasSuffix("ln.jsonl") }.isEmpty,
                   "enumerator skips a symlinked .jsonl")
        }

        // opendir failure (injected): the directory keeps its recorded state and children and is retried.
        do {
            final class Box { var failing = Set<String>() }
            let box = Box()
            let fr = tmp.appendingPathComponent("walk-fail", isDirectory: true)
            try fm.createDirectory(at: fr.appendingPathComponent("d"), withIntermediateDirectories: true)
            let root = fr.resolvingSymlinksInPath()
            let d = root.appendingPathComponent("d")
            try Data("x\n".utf8).write(to: d.appendingPathComponent("a.jsonl"))
            var w = TranscriptWalk(root: root, kind: .primary, lister: { path in
                box.failing.contains(path) ? nil : TranscriptWalk.list(path)
            })
            expect(w.walk(full: false).added == [d.path + "/a.jsonl"], "failure test: first pass finds a.jsonl")
            box.failing = [d.path]
            try Data("x\n".utf8).write(to: d.appendingPathComponent("b.jsonl"))   // bumps d's mtime
            let failed = w.walk(full: false)
            expect(failed.added.isEmpty && failed.dirsListed == 0, "failed opendir lists nothing")
            expect(w.knownFiles == [d.path + "/a.jsonl"], "failed opendir keeps previously known children: \(w.knownFiles)")
            expect(w.walk(full: true).all.sorted() == [d.path + "/a.jsonl"], "failed full pass still keeps known children")
            box.failing = []
            let retry = w.walk(full: false)
            expect(retry.added == [d.path + "/b.jsonl"], "next pass retries the directory (mtime not recorded): \(retry.added)")
        }

        print("claude-roots checks passed")
    }
}
