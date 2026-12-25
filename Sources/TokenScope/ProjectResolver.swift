import Foundation

/// Maps a transcript `cwd` to the project it belongs to, so subdirectories,
/// `.claude/worktrees/<name>` worktrees and a repo's scratch dirs all count as ONE
/// project. Pure apart from the injected `isGitRoot` closure (production: does
/// `<dir>/.git` exist, file or directory), so it is unit-testable.
///
/// Rules: strip a `/.claude/worktrees/<name>` suffix, then walk up to the nearest
/// ancestor that is a git root (the walk never claims `/` or the home directory,
/// so a dotfiles repo at `~` cannot swallow every scratch dir). No git root found
/// → the last path component of the (worktree-stripped) cwd, the pre-resolver
/// behavior. Results are cached per cwd string, so the filesystem is touched once
/// per distinct cwd, not once per transcript line.
struct ProjectResolver {
    private let isGitRoot: (String) -> Bool
    private let home: String
    private var cache: [String: String] = [:]

    init(home: String = FileManager.default.homeDirectoryForCurrentUser.path,
         isGitRoot: @escaping (String) -> Bool = { dir in
             FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent(".git"))
         }) {
        self.home = home.hasSuffix("/") && home.count > 1 ? String(home.dropLast()) : home
        self.isGitRoot = isGitRoot
    }

    static let worktreeMarker = "/.claude/worktrees/"

    mutating func project(forCwd cwd: String) -> String {
        if let hit = cache[cwd] { return hit }
        let name = resolve(cwd)
        if cache.count > 4_096 { cache.removeAll(keepingCapacity: true) }  // bound memory
        cache[cwd] = name
        return name
    }

    /// `cwd` with a trailing `/.claude/worktrees/<name>[/…]` removed (pure).
    static func stripWorktree(_ cwd: String) -> String {
        guard let r = cwd.range(of: worktreeMarker) else { return cwd }
        let base = String(cwd[cwd.startIndex..<r.lowerBound])
        return base.isEmpty ? "/" : base
    }

    private func resolve(_ cwd: String) -> String {
        let stripped = Self.stripWorktree(cwd)
        var dir = stripped
        while dir != "/" && !dir.isEmpty && dir != home {
            if isGitRoot(dir) { return Self.leaf(dir) }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir { break }
            dir = parent
        }
        return Self.leaf(stripped)
    }

    private static func leaf(_ path: String) -> String {
        let l = (path as NSString).lastPathComponent
        return l.isEmpty ? path : l
    }
}
