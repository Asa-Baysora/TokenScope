import SwiftUI
import AppKit

final class AppServices {
    static let shared = AppServices()

    let store: UsageStore
    let watcher: TranscriptWatcher
    let codexWatcher: CodexTranscriptWatcher
    let proxy: OllamaProxy
    let ollamaDesktop: OllamaDesktopWatcher
    let ollamaStatus: OllamaStatusPoller
    let lmStudio: LMStudioLogWatcher
    let lmStudioStatus: LMStudioStatusPoller
    let limits: LimitsManager
    let openAILimits: OpenAILimitsManager
    let chatGPTLimits: ChatGPTLimitsManager
    let status: StatusManager
    let openAIStatus: StatusManager
    let appearance: AppearanceWatcher
    let palette = ProviderPalette.shared

    private init() {
        let s = UsageStore()
        store = s
        watcher = TranscriptWatcher(store: s)
        openAILimits = OpenAILimitsManager()
        codexWatcher = CodexTranscriptWatcher(store: s, limits: openAILimits)
        proxy = OllamaProxy(store: s)
        ollamaDesktop = OllamaDesktopWatcher(store: s)
        ollamaStatus = OllamaStatusPoller(store: s)
        lmStudio = LMStudioLogWatcher(store: s)
        lmStudioStatus = LMStudioStatusPoller(store: s)
        limits = LimitsManager()
        chatGPTLimits = ChatGPTLimitsManager()
        status = StatusManager()
        openAIStatus = StatusManager(service: .openAI)
        appearance = AppearanceWatcher()
        Notifier.requestAuthorization()
        // Codex has one active limits source. Local session token tracking always
        // remains active because cookie limits do not contain per-turn usage.
        let defaults = UserDefaults.standard
        if defaults.string(forKey: "CodexSource") == nil {
            defaults.set(chatGPTLimits.connected ? "cookie" : "local", forKey: "CodexSource")
        }
        let codexCookie = defaults.string(forKey: "CodexSource") == "cookie"
        openAILimits.monitoringEnabled = !codexCookie
        watcher.start()
        codexWatcher.start()              // always tracks local tokens; quota observation is selectable
        proxy.start()
        ollamaDesktop.start()
        ollamaStatus.start()
        // Headless one-shot paths (--snapshot/--menubar/--gauges) exit(0) without
        // any teardown; spawning `lms log stream` there orphaned one child per
        // run (28 strays ≈ 1.6 GB observed). Only the real app spawns — and it
        // first reaps strays left by crashed/killed predecessors.
        let headless = CommandLine.arguments.contains { ["--snapshot", "--menubar", "--gauges"].contains($0) }
        if !headless {
            ProcessReaper.reapStaleLMStudioLogStreams()
            lmStudio.start()              // taps `lms log stream`; no-ops if LM Studio/CLI absent
            lmStudioStatus.start()
        }
        limits.start()
        if codexCookie { chatGPTLimits.start() }   // poll only when cookie is the source
        status.start()
        openAIStatus.start()
        FileLog.log("TokenScope started")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Held so the SIGTERM source stays armed for the app's lifetime.
    private var sigtermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // `pkill -x TokenScope` / `kill <pid>` deliver SIGTERM without running
        // applicationWillTerminate — and our own install flow uses pkill. Catch
        // it so the `lms log stream` child never outlives the app. (SIGKILL is
        // unobservable; the startup reaper covers that path on next launch.)
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            AppServices.shared.lmStudio.stopAndWait()
            exit(0)
        }
        source.resume()
        sigtermSource = source
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppServices.shared.lmStudio.stopAndWait()
    }
}

struct TokenScopeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = AppServices.shared.store
    @StateObject private var limits = AppServices.shared.limits
    @StateObject private var openAILimits = AppServices.shared.openAILimits
    @StateObject private var chatGPTLimits = AppServices.shared.chatGPTLimits
    @StateObject private var status = AppServices.shared.status
    @StateObject private var openAIStatus = AppServices.shared.openAIStatus
    @StateObject private var appearance = AppServices.shared.appearance
    // Observed so a provider-color edit re-runs body and rebuilds the menu-bar
    // bitmap (its brand marks read the palette) — same mechanism as `appearance`.
    @StateObject private var palette = AppServices.shared.palette
    // Which fields the menu bar shows: any Claude/Codex limit window plus tokens.
    @AppStorage("MenuBarItems") private var menuBarItemsRaw = "tokens"
    // The one token definition (fresh in/out, or incl. cache) also drives the bar's count;
    // observed here so flipping the Settings toggle rebuilds the bitmap.
    @AppStorage("ChartIncludeCache") private var includeCache = true
    @AppStorage(MenuBarRender.GaugeStyle.key) private var gaugeStyleRaw = MenuBarRender.GaugeStyle.dial.rawValue

    var body: some Scene {
        MenuBarExtra {
            MenuView(store: store, limits: limits, openAILimits: openAILimits,
                     chatGPTLimits: chatGPTLimits, status: status, openAIStatus: openAIStatus)
        } label: {
            // ONE image — the menu bar reliably renders a single Image but drops
            // elements from a multi-part label and strips text color.
            let label = menuBarLabel
            Image(nsImage: label.image)
                .accessibilityLabel(label.sentence)
        }
        .menuBarExtraStyle(.window)
    }

    /// Composited menu-bar bitmap: a labeled colored gauge per selected limit
    /// window (5h session, 7d weekly), plus the daily token count. Each gauge
    /// fills/colors to ITS OWN utilization. Always shows tokens if nothing else
    /// resolves, so the bar is never empty. A gauge whose source errored or whose
    /// window already reset renders gray (`stale`, same rule as the rail); it is
    /// re-evaluated whenever the scene re-renders — no timer.
    private var menuBarLabel: (image: NSImage, sentence: String) {
        // The persisted item ids keep the legacy "chatgpt*" spelling (renaming
        // them would silently reset users' menu-bar choices); everything in-memory
        // uses the Codex domain.
        let items = Set(menuBarItemsRaw.split(separator: ",").map(String.init))
        let now = Date()
        func stale(_ window: LimitWindow?, error: String?) -> Bool {
            LimitRailPresentation.isStale(resetsAt: window?.resetsAt,
                                          sourceHasError: error != nil, now: now)
        }
        var gauges: [MenuBarRender.Gauge] = []
        if items.contains("session"), let p = limits.sessionPercent {
            gauges.append(.init(origin: .claudeCode, period: "5h", pct: p,
                                stale: stale(limits.windows.first { $0.id == "five_hour" }, error: limits.errorMessage)))
        }
        if items.contains("weekly"), let p = limits.weeklyPercent {
            gauges.append(.init(origin: .claudeCode, period: "7d", pct: p,
                                stale: stale(limits.windows.first { $0.id == "seven_day" }, error: limits.errorMessage)))
        }
        // Codex gauges read whichever source is active (auto-prefer cookie when
        // connected, unless the user explicitly chose local).
        let codexSrc = UserDefaults.standard.string(forKey: "CodexSource") ?? ""
        let codexCookie = codexSrc == "cookie" || (codexSrc != "local" && chatGPTLimits.connected)
        let codexWindows = codexCookie ? chatGPTLimits.windows : openAILimits.windows
        let codexError = codexCookie ? chatGPTLimits.errorMessage : nil
        if items.contains("chatgptPrimary"),
           let p = codexCookie ? chatGPTLimits.primaryPercent : openAILimits.primaryPercent {
            let dur = (codexCookie ? chatGPTLimits.primaryDuration : openAILimits.primaryDuration) ?? ""
            gauges.append(.init(origin: .codex, period: dur, pct: p,
                                stale: stale(codexWindows.first { $0.id == "codex-primary" }, error: codexError)))
        }
        if items.contains("chatgptSecondary"),
           let p = codexCookie ? chatGPTLimits.secondaryPercent : openAILimits.secondaryPercent {
            let dur = (codexCookie ? chatGPTLimits.secondaryDuration : openAILimits.secondaryDuration) ?? ""
            gauges.append(.init(origin: .codex, period: dur, pct: p,
                                stale: stale(codexWindows.first { $0.id == "codex-secondary" }, error: codexError)))
        }
        let wantTokens = items.contains("tokens") || gauges.isEmpty
        let tokens = wantTokens ? store.menuTitle(includeCache: includeCache) : nil
        let style = MenuBarRender.GaugeStyle(rawValue: gaugeStyleRaw) ?? .dial
        return (MenuBarRender.image(gauges: gauges, tokens: tokens, dark: appearance.dark, style: style),
                MenuBarRender.accessibilityLabel(gauges: gauges, tokens: tokens))
    }
}

@main
enum Main {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), args.indices.contains(i + 1) {
            MainActor.assumeIsolated { Snapshot.run(path: args[i + 1]) }
        } else if let i = args.firstIndex(of: "--gauges"), args.indices.contains(i + 1) {
            dumpGauges(dir: args[i + 1])
        } else if let i = args.firstIndex(of: "--menubar"), args.indices.contains(i + 1) {
            MainActor.assumeIsolated { dumpMenuBar(path: args[i + 1]) }
        } else {
            TokenScopeApp.main()
        }
    }

    /// Renders the menu-bar gauge at representative levels into <dir>/gauge-NN.png
    /// (and a "not connected" one) so the drawing + gradient can be eyeballed
    /// without the un-screenshottable status bar.
    private static func dumpGauges(dir: String) {
        let levels: [Double?] = [nil, 0.10, 0.50, 0.77, 0.83, 0.88, 0.96]
        for f in levels {
            let img = MenuBarGauge.image(fraction: f)
            // Upscale 8× on a dark backdrop so the small icon is inspectable.
            let scale: CGFloat = 8
            let out = NSImage(size: NSSize(width: img.size.width * scale, height: img.size.height * scale))
            out.lockFocus()
            NSColor(white: 0.12, alpha: 1).setFill()
            NSRect(origin: .zero, size: out.size).fill()
            img.draw(in: NSRect(origin: .zero, size: out.size))
            out.unlockFocus()
            let name = f.map { "gauge-\(Int($0 * 100)).png" } ?? "gauge-none.png"
            if let tiff = out.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
        print("wrote gauges to \(dir)")
    }

    /// Renders the composited menu-bar label (session + weekly gauges + tokens)
    /// onto a dark backdrop so the actual bar content can be eyeballed offline.
    @MainActor
    private static func dumpMenuBar(path: String) {
        // Several selections stacked, to verify separators, period suffixes
        // (only when a provider repeats), stale gray and both gauge styles.
        let mixed: [MenuBarRender.Gauge] = [
            .init(origin: .claudeCode, period: "5h", pct: 28),
            .init(origin: .claudeCode, period: "7d", pct: 21),
            .init(origin: .codex, period: "5h", pct: 48),
            .init(origin: .codex, period: "7d", pct: 7),
        ]
        let hot: [MenuBarRender.Gauge] = [
            .init(origin: .claudeCode, period: "5h", pct: 91),
            .init(origin: .codex, period: "5h", pct: 72),
        ]
        let staleSet: [MenuBarRender.Gauge] = [
            .init(origin: .claudeCode, period: "5h", pct: 91, stale: true),
            .init(origin: .codex, period: "5h", pct: 48),
        ]
        var cases: [(image: NSImage, dark: Bool)] = []
        for style in [MenuBarRender.GaugeStyle.dial, .percent] {
            let one = [MenuBarRender.Gauge(origin: .claudeCode, period: "5h", pct: 28)]
            func add(_ g: [MenuBarRender.Gauge], _ t: String?, dark: Bool) {
                cases.append((MenuBarRender.image(gauges: g, tokens: t, dark: dark, style: style), dark))
            }
            add(one, nil, dark: true)
            add(one, "2.85M", dark: true)
            add(mixed, "2.85M", dark: true)
            add(hot, nil, dark: true)
            add(staleSet, nil, dark: true)
            add(hot, nil, dark: false)
            add(staleSet, nil, dark: false)
        }
        let scale: CGFloat = 6
        let rowH = (cases.map(\.image.size.height).max() ?? 16) * scale
        let width = (cases.map(\.image.size.width).max() ?? 100) * scale + 20
        let gap: CGFloat = 10
        let out = NSImage(size: NSSize(width: width, height: rowH * CGFloat(cases.count) + gap * CGFloat(cases.count + 1)))
        out.lockFocus()
        NSColor(white: 0.5, alpha: 1).setFill()
        NSRect(origin: .zero, size: out.size).fill()
        for (i, item) in cases.enumerated() {
            let y = gap + (rowH + gap) * CGFloat(cases.count - 1 - i)
            (item.dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
            NSRect(x: 0, y: y - gap / 2, width: width, height: rowH + gap).fill()
            item.image.draw(in: NSRect(x: gap, y: y, width: item.image.size.width * scale, height: rowH))
        }
        out.unlockFocus()
        if let tiff = out.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        print("wrote menubar mock to \(path)")
    }
}
