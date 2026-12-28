import Foundation

enum Fmt {
    /// Compact token count: at most three significant figures above 10k
    /// ("48.5k", "503k", "10.2M", "503M", "4.15B"). A value that would round up
    /// to 1000 of its unit is promoted to the next unit ("1.00M", never "1000k").
    static func compact(_ n: Int) -> String {
        if n < 1000 { return "\(n)" }
        let units: [(Double, String)] = [(1e3, "k"), (1e6, "M"), (1e9, "B")]
        var i = n < 1_000_000 ? 0 : n < 1_000_000_000 ? 1 : 2
        var v = Double(n) / units[i].0
        if v >= 999.5, i < units.count - 1 {
            i += 1
            v = Double(n) / units[i].0
        }
        let format: String
        if i == 0 {
            format = v < 99.95 ? "%.1f" : "%.0f"
        } else {
            format = v < 9.995 ? "%.2f" : v < 99.95 ? "%.1f" : "%.0f"
        }
        return String(format: format, v) + units[i].1
    }

    /// API-equivalent dollars: cents under $100, whole dollars above ("$12.34", "$412", "$1,234").
    static func usd(_ v: Double) -> String {
        if v < 0.005 { return "<$0.01" }
        if v < 100 { return String(format: "$%.2f", v) }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        f.usesGroupingSeparator = true
        f.groupingSeparator = ","
        f.groupingSize = 3
        f.locale = Locale(identifier: "en_US_POSIX")
        return "$" + (f.string(from: NSNumber(value: v.rounded())) ?? String(format: "%.0f", v))
    }

    /// Whole-number percent of a part in a whole; "<1%" for a non-zero sliver, "" for no whole.
    static func share(_ part: Int, of whole: Int) -> String {
        guard whole > 0, part > 0 else { return whole > 0 ? "0%" : "" }
        let pct = Double(part) / Double(whole) * 100
        return pct < 1 ? "<1%" : "\(Int(pct.rounded()))%"
    }

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

/// Where TokenScope keeps its own files. `TOKENSCOPE_SUPPORT_DIR` (absolute or
/// `~`-prefixed path) redirects EVERYTHING the app persists (journal, daily
/// history) and moves the log next to it, so an end-to-end run can use a copy of
/// real data without touching `~/Library`. Unset = the normal locations.
enum AppPaths {
    static let envKey = "TOKENSCOPE_SUPPORT_DIR"

    static func override(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard let raw = environment[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
    }

    static let supportDir: URL = override()
        ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TokenScope")

    static let logURL: URL = override().map { $0.appendingPathComponent("TokenScope.log") }
        ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/TokenScope.log")
}

enum FileLog {
    private static let url = AppPaths.logURL
    private static let queue = DispatchQueue(label: "tokenscope.log", qos: .utility)
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
    // Held open across writes (all serialized on `queue`) so logging isn't an
    // open/seek/write/close syscall storm.
    private static var handle: FileHandle?
    // Bytes in the current file; capped at ~1 MB with one rotated `.1` copy
    // (LogRotator) so the log can't grow without bound.
    private static var size = 0

    private static func open() {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        LogRotator.rotateIfNeeded(url: url)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        size = Int((try? handle?.seekToEnd()) ?? 0)
    }

    static func log(_ message: String) {
        queue.async {
            let line = "\(stamp.string(from: Date())) \(message)\n"
            if handle == nil { open() }
            let data = Data(line.utf8)
            try? handle?.write(contentsOf: data)
            size += data.count
            if size > LogRotator.defaultMaxBytes {
                try? handle?.close()
                handle = nil
                open()   // rotates (size > cap), then reopens a fresh file
                let note = Data("\(stamp.string(from: Date())) log rotated (previous: TokenScope.log.1)\n".utf8)
                try? handle?.write(contentsOf: note)
                size += note.count
            }
        }
    }
}
