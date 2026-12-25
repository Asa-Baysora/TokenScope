import Foundation
import Darwin

/// Standalone benchmark of the watcher's periodic discovery walk against the REAL transcript
/// roots (metadata only: stat/readdir, never opens a transcript). Compares
///   old  = FileManager enumerator + per-file resourceValues (what `fullScan` did every 10 s)
///   full = TranscriptWalk full pass (the 5-minute backstop / startup)
///   incr = TranscriptWalk incremental pass (steady state: stat dirs, list only changed ones)
/// Build + run:
///   swiftc -O Sources/TokenScope/ClaudeProjectRoots.swift Sources/TokenScope/TranscriptWalk.swift tools/bench-walk.swift -o /tmp/tokenscope-bench-walk && /tmp/tokenscope-bench-walk [iterations]
@main
struct BenchWalk {
    static func cpu() -> Double {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }

    static func main() {
        let iters = CommandLine.arguments.count > 1 ? Int(CommandLine.arguments[1]) ?? 20 : 20
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = ClaudeProjectRoots.existing(extra: [], home: home)
        let kinds = ClaudeProjectRoots.resolveDetailed(extra: [], home: home).kinds
        print("roots: \(roots.map(\.path))")

        // old
        var files = 0
        var c0 = cpu(); var w0 = Date()
        for _ in 0..<iters {
            files = 0
            for root in roots {
                for u in ClaudeProjectRoots.enumerateTranscripts(root: root, kind: kinds[root.path] ?? .extra) {
                    _ = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    files += 1
                }
            }
        }
        report("old  (enumerate + resourceValues)", (cpu() - c0) / Double(iters), Date().timeIntervalSince(w0) / Double(iters), "files \(files)")

        var walks = roots.map { TranscriptWalk(root: $0, kind: kinds[$0.path] ?? .extra) }
        // full
        var st = 0, li = 0, all = 0
        c0 = cpu(); w0 = Date()
        for _ in 0..<iters {
            st = 0; li = 0; all = 0
            for i in walks.indices { let r = walks[i].walk(full: true); st += r.dirsStatted; li += r.dirsListed; all += r.all.count }
        }
        report("full (TranscriptWalk backstop)", (cpu() - c0) / Double(iters), Date().timeIntervalSince(w0) / Double(iters),
               "dirs stat'ed \(st), listed \(li), files \(all)")
        // incremental (steady state)
        c0 = cpu(); w0 = Date()
        var added = 0
        for _ in 0..<iters {
            st = 0; li = 0; added = 0
            for i in walks.indices { let r = walks[i].walk(full: false); st += r.dirsStatted; li += r.dirsListed; added += r.added.count }
        }
        report("incr dirs only (TranscriptWalk)", (cpu() - c0) / Double(iters), Date().timeIntervalSince(w0) / Double(iters),
               "dirs stat'ed \(st), listed \(li), new files \(added)")
        // incremental + raw lstat of every known file (what the watcher's 10 s pass now does)
        c0 = cpu(); w0 = Date()
        var statted = 0
        for _ in 0..<iters {
            st = 0; li = 0; statted = 0
            for i in walks.indices {
                let r = walks[i].walk(full: false); st += r.dirsStatted; li += r.dirsListed
                for p in walks[i].knownFiles { if TranscriptWalk.fileStat(p) != nil { statted += 1 } }
            }
        }
        report("incr + lstat every known file", (cpu() - c0) / Double(iters), Date().timeIntervalSince(w0) / Double(iters),
               "dirs stat'ed \(st), listed \(li), files lstat'ed \(statted)")
    }

    static func report(_ name: String, _ cpuS: Double, _ wall: Double, _ extra: String) {
        print(String(format: "%@ : %.4f s CPU/walk, %.4f s wall/walk  [%@]", name.padding(toLength: 40, withPad: " ", startingAt: 0), cpuS, wall, extra))
    }
}
