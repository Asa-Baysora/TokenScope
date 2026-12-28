import Foundation
import Darwin

/// Incremental transcript discovery for ONE root. Replaces the per-10-seconds
/// `FileManager.enumerator` walk + per-file `resourceValues` (0.11–0.14 s CPU over
/// ~2,000 files, ~1.1% CPU idle) with: one raw `lstat` per known directory, and a
/// `readdir` only of directories whose mtime changed since they were last listed
/// (creating, deleting or renaming an entry changes its parent directory's mtime;
/// appending to a file does not — appends are the hot-file check's job). Every
/// directory must still be stat'ed, because a new file deep in the tree changes only
/// its own directory's mtime, not its ancestors'.
///
/// The directory mtime is read BEFORE listing, so a change racing the listing leaves
/// a different mtime and is re-listed next pass. Selection rules are identical to
/// `ClaudeProjectRoots.enumerateTranscripts` (hidden files skipped; hidden directories
/// only when allowed for the kind; `node_modules` pruned; `audit.jsonl` ignored;
/// symlinks are never followed and symlinked files are skipped) — `tools/verify-claude-roots.swift` checks parity.
struct TranscriptWalk {
    struct Result {
        /// Transcripts seen for the first time in this pass.
        var added: [String] = []
        /// Every known transcript (only filled for a full pass).
        var all: [String] = []
        var dirsStatted = 0
        var dirsListed = 0
    }

    private struct DirState {
        var mtime: Double
        var files: [String]      // full paths of transcripts directly inside
        var subdirs: [String]    // full paths of descendable subdirectories
    }

    private let root: String
    private let allowedHidden: Set<String>
    private var dirs: [String: DirState] = [:]
    private var known = Set<String>()
    /// Test seam: directory listing. nil result = the directory could not be opened.
    private let lister: (String) -> [(String, Bool)]?

    /// Every transcript currently known for this root.
    var knownFiles: Set<String> { known }

    /// (size, mtime) of a file via one raw `lstat` (no `URL`/`resourceValues` allocation); nil if gone.
    static func fileStat(_ path: String) -> (size: UInt64, mtime: Date)? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return (UInt64(st.st_size),
                Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9))
    }

    init(root: URL, kind: ClaudeProjectRoots.Kind,
         lister: @escaping (String) -> [(String, Bool)]? = TranscriptWalk.list) {
        self.lister = lister
        self.root = root.path
        self.allowedHidden = ClaudeProjectRoots.descendableHiddenDirectories(for: kind)
    }

    /// `full: true` re-lists every directory (the unconditional backstop / startup
    /// pass) and fills `all`; otherwise only changed directories are listed.
    mutating func walk(full: Bool) -> Result {
        var r = Result()
        var seenDirs = Set<String>()
        visit(root, full: full, &r, &seenDirs)
        // Directories that vanished (their parent was re-listed without them) are
        // dropped with their files.
        if dirs.count != seenDirs.count {
            for path in dirs.keys where !seenDirs.contains(path) {
                if let st = dirs[path] { for f in st.files { known.remove(f) } }
                dirs[path] = nil
            }
        }
        if full { r.all = Array(known) }
        return r
    }

    private mutating func visit(_ path: String, full: Bool, _ r: inout Result, _ seen: inout Set<String>) {
        guard let m = Self.mtime(path) else { return }
        r.dirsStatted += 1
        seen.insert(path)
        if full || dirs[path]?.mtime != m {
            // A failed opendir (EMFILE, EACCES, transient) must not record this mtime or drop the
            // known children: leave the state alone so the next pass retries the listing.
            guard let entries = lister(path) else {
                for sub in dirs[path]?.subdirs ?? [] { visit(sub, full: full, &r, &seen) }
                return
            }
            r.dirsListed += 1
            var files: [String] = []
            var subdirs: [String] = []
            for (name, isDir) in entries {
                if name == "node_modules" { continue }
                if name.hasPrefix(".") {
                    if isDir && allowedHidden.contains(name) { subdirs.append(path + "/" + name) }
                    continue
                }
                if isDir { subdirs.append(path + "/" + name); continue }
                if name.hasSuffix(".jsonl"), !ClaudeProjectRoots.isIgnoredTranscriptName(name) {
                    files.append(path + "/" + name)
                }
            }
            let old = Set(dirs[path]?.files ?? [])
            let now = Set(files)
            for f in old.subtracting(now) { known.remove(f) }
            for f in files where known.insert(f).inserted { r.added.append(f) }
            dirs[path] = DirState(mtime: m, files: files, subdirs: subdirs)
        }
        for sub in dirs[path]?.subdirs ?? [] { visit(sub, full: full, &r, &seen) }
    }

    private static func mtime(_ path: String) -> Double? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
    }

    /// (name, isDirectory) for each entry; symlinks are skipped entirely (never followed, never
    /// counted as transcripts — a link's `lstat` size is the link's, not the file's). nil when
    /// the directory cannot be opened.
    static func list(_ path: String) -> [(String, Bool)]? {
        guard let d = opendir(path) else { return nil }
        defer { closedir(d) }
        var out: [(String, Bool)] = []
        while let e = readdir(d) {
            let name = withUnsafePointer(to: &e.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            var isDir = e.pointee.d_type == UInt8(DT_DIR)
            if e.pointee.d_type == UInt8(DT_LNK) { continue }
            if e.pointee.d_type == UInt8(DT_UNKNOWN) {
                var st = stat()
                guard lstat(path + "/" + name, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { continue }
                isDir = (st.st_mode & S_IFMT) == S_IFDIR
            }
            out.append((name, isDir))
        }
        return out
    }
}
