import SwiftUI
import AppKit

/// Headless render of the menu for development: `TokenScope --snapshot out.png`
/// starts the real services, lets them populate, and writes the menu as a PNG.
enum Snapshot {
    @MainActor
    static func run(path: String) {
        // Let snapshots exercise specific UI states, e.g.:
        //   SNAPSHOT_PERIOD=month SNAPSHOT_HIDE_WEEKENDS=1 TokenScope --snapshot out.png
        let env = ProcessInfo.processInfo.environment
        if let p = env["SNAPSHOT_PERIOD"] { UserDefaults.standard.set(p, forKey: "StatsPeriod") }
        if let w = env["SNAPSHOT_HIDE_WEEKENDS"] { UserDefaults.standard.set(w == "1", forKey: "HideWeekends") }
        if let s = env["SNAPSHOT_BAR_STYLE"] { UserDefaults.standard.set(s, forKey: "BarChartStyle") }
        if let m = env["SNAPSHOT_CHART_MODE"] { UserDefaults.standard.set(m, forKey: "UsageChartMode") }
        if let c = env["SNAPSHOT_INCLUDE_CACHE"] { UserDefaults.standard.set(c == "1", forKey: "ChartIncludeCache") }
        if let t = env["SNAPSHOT_TAB"] { UserDefaults.standard.set(t, forKey: "ActiveTab") }
        // Drill-in views / settings panels (seeded into MenuView's @State):
        //   SNAPSHOT_PACE=1 (rail pace fixture, with SNAPSHOT_LIMITS)  SNAPSHOT_DETAIL=providers|sessions|projects  SNAPSHOT_SCROLL=<pt> (shift the inline facet up)  SNAPSHOT_PANEL=connections|menuBar|colors|chart|notifications
        MenuView.SnapshotSeed.usageDetail = env["SNAPSHOT_DETAIL"].flatMap(MenuView.UsageDetail.init(rawValue:))
        MenuView.SnapshotSeed.scrollOffset = CGFloat(Double(env["SNAPSHOT_SCROLL"] ?? "") ?? 0)
        MenuView.SnapshotSeed.settingsPanel = env["SNAPSHOT_PANEL"].flatMap(MenuView.SettingsPanel.init(rawValue:))
        // Custom provider colors so snapshots can verify the palette drives the
        // heatmap/bars/marks (the bare binary otherwise renders defaults).
        if let c = env["SNAPSHOT_PROVIDER_CLAUDE"] { UserDefaults.standard.set(c, forKey: "ProviderColorClaude") }
        if let c = env["SNAPSHOT_PROVIDER_CODEX"] { UserDefaults.standard.set(c, forKey: "ProviderColorCodex") }
        if let c = env["SNAPSHOT_PROVIDER_OLLAMA"] { UserDefaults.standard.set(c, forKey: "ProviderColorOllama") }
        let dark = env["SNAPSHOT_APPEARANCE"] == "dark"
        let limitFixture = snapshotLimits(env["SNAPSHOT_LIMITS"], pace: env["SNAPSHOT_PACE"] == "1")

        let services = AppServices.shared
        // Wait for the Claude transcript replay (+ backfill) to finish, bounded by
        // 30 s, then a short settle for the Codex watcher and pollers. A fixed 8 s
        // under-waited on a large corpus (first-run Cowork backfill).
        let deadline = Date().addingTimeInterval(30)
        while !services.store.replayComplete && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        if !services.store.replayComplete { print("snapshot: replay not finished after 30 s; rendering anyway") }
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))

        let view = MenuView(store: services.store, limits: services.limits,
                            openAILimits: services.openAILimits,
                            chatGPTLimits: services.chatGPTLimits,
                            status: services.status, openAIStatus: services.openAIStatus,
                            snapshotInline: true, snapshotLimitReadings: limitFixture)
            .environment(\.colorScheme, dark ? .dark : .light)
            // ImageRenderer otherwise emits a transparent popup; alpha compositing
            // can make subtle primary-color cards opaque and hide their text in
            // image viewers. A deterministic test backdrop matches the scheme.
            .background(dark ? Color.black : Color.white)
        var flattened: CGImage?
        let renderStart = Date()
        for _ in 0..<12 {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let rendered = renderer.cgImage else { continue }

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            guard let context = CGContext(data: nil, width: rendered.width, height: rendered.height,
                                          bitsPerComponent: 8, bytesPerRow: 0,
                                          space: colorSpace, bitmapInfo: bitmapInfo.rawValue) else { continue }
            context.setFillColor((dark ? NSColor.black : NSColor.white).cgColor)
            context.fill(CGRect(x: 0, y: 0, width: rendered.width, height: rendered.height))
            context.draw(rendered, in: CGRect(x: 0, y: 0,
                                              width: rendered.width, height: rendered.height))
            if (dark || darkPixelFraction(context, width: rendered.width, height: rendered.height) < 0.08),
               let candidate = context.makeImage() {
                flattened = candidate
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        if env["SNAPSHOT_TIMING"] == "1" {
            print(String(format: "snapshot: view render %.0f ms", Date().timeIntervalSince(renderStart) * 1000))
        }
        guard let flattened,
              let png = NSBitmapImageRep(cgImage: flattened)
                .representation(using: .png, properties: [:]) else {
            print("snapshot render failed integrity check")
            exit(1)
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            print("wrote \(path)")
            exit(0)
        } catch {
            print("snapshot write failed: \(error)")
            exit(1)
        }
    }

    private static func darkPixelFraction(_ context: CGContext, width: Int, height: Int) -> Double {
        guard let raw = context.data else { return 0 }
        let bytes = raw.assumingMemoryBound(to: UInt8.self)
        let rowBytes = context.bytesPerRow
        var dark = 0
        var sampled = 0
        for y in stride(from: 0, to: height, by: 8) {
            for x in stride(from: 0, to: width, by: 8) {
                let offset = y * rowBytes + x * 4
                sampled += 1
                if bytes[offset] < 10 && bytes[offset + 1] < 10 && bytes[offset + 2] < 10 {
                    dark += 1
                }
            }
        }
        return sampled == 0 ? 0 : Double(dark) / Double(sampled)
    }

    /// `all|three|two|one|none` fixtures verify that the pinned rail closes
    /// missing-window gaps instead of reserving four hard-coded columns.
    private static func snapshotLimits(_ raw: String?, pace: Bool = false) -> [LimitRailReading]? {
        guard let raw else { return nil }
        let reset = Date().addingTimeInterval(2 * 3600)
        let weekly = Date().addingTimeInterval(3 * 86400 + 21 * 3600)
        // SNAPSHOT_PACE=1: Claude 5h projects to bind before its reset (amber); Claude 7d projects
        // past its reset (no line at all). Codex never has a pace.
        let now = Date()
        let pace5h: LimitPace? = pace
            ? LimitPace(slopePerHour: 22, projectedFullAt: now.addingTimeInterval(50 * 60), reachesBeforeReset: true) : nil
        let pace7d: LimitPace? = pace
            ? LimitPace(slopePerHour: 0.6, projectedFullAt: now.addingTimeInterval(4 * 86400 + 3600), reachesBeforeReset: false) : nil
        let all = [
            LimitRailReading(id: "codex-primary", provider: .codex, period: .primary,
                             label: "Codex 5h", utilization: 78, resetsAt: reset),
            LimitRailReading(id: "codex-secondary", provider: .codex, period: .secondary,
                             label: "Codex 7d", utilization: 45, resetsAt: weekly),
            LimitRailReading(id: "claude-primary", provider: .claude, period: .primary,
                             label: "Claude 5h", utilization: 34, resetsAt: reset, pace: pace5h),
            LimitRailReading(id: "claude-secondary", provider: .claude, period: .secondary,
                             label: "Claude 7d", utilization: 61, resetsAt: weekly, pace: pace7d),
        ]
        switch raw.lowercased() {
        case "all": return all
        case "three": return [all[0], all[2], all[3]]
        case "two": return [all[1], all[2]]
        case "one": return [all[3]]
        case "none": return []
        case "stale":
            // The three stale causes: Codex 5h passed its reset time (local source, nothing to reconnect),
            // Claude 5h lost its session (authentication), Claude 7d's last updates failed (backoff).
            var rows = all
            rows[0] = LimitRailReading(id: "codex-primary", provider: .codex, period: .primary,
                                       label: "Codex 5h", utilization: 78,
                                       resetsAt: Date().addingTimeInterval(-600),
                                       staleCause: .resetPassed,
                                       staleNote: "The window's reset time has passed and no newer reading has arrived yet")
            rows[2] = LimitRailReading(id: "claude-primary", provider: .claude, period: .primary,
                                       label: "Claude 5h", utilization: 34, resetsAt: reset,
                                       staleCause: .authentication, staleNote: "Cookie rejected (expired?) — re-copy it")
            rows[3] = LimitRailReading(id: "claude-secondary", provider: .claude, period: .secondary,
                                       label: "Claude 7d", utilization: 91,
                                       resetsAt: Date().addingTimeInterval(3 * 86400 + 21 * 3600),
                                       staleCause: .updateFailed, staleNote: "Network error: The request timed out. (retrying every 2 min)")
            return rows
        default: return nil
        }
    }
}
