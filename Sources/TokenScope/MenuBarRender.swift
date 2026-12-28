import SwiftUI
import AppKit

/// The macOS menu bar unreliably renders a multi-element SwiftUI label (it drops
/// Images/Labels, keeping only some text) and forces text monochrome. So we
/// composite the whole thing — colored gauges + labels + token count — into ONE
/// bitmap via ImageRenderer and hand the menu bar a single `Image(nsImage:)`.
/// The bitmap preserves the gauge colors; text is rendered for the current
/// menu-bar appearance (light/dark) by the caller.
enum MenuBarRender {
    /// One limit gauge to composite into the menu-bar label. `period` is the
    /// rolling-window text ("5h"/"7d") — Claude's are fixed, Codex's are the
    /// real observed durations threaded in by the caller. `stale` (source error
    /// or reset time passed) renders gray instead of in severity color.
    struct Gauge {
        let origin: UsageOrigin
        let period: String
        let pct: Int
        var stale = false
    }

    /// "dial" = dial + % (original look, default); "percent" = brand mark +
    /// colored percentage, no dial.
    enum GaugeStyle: String {
        case dial, percent
        static let key = "MenuBarGaugeStyle"
        static var stored: GaugeStyle {
            GaugeStyle(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .dial
        }
    }

    /// The period suffix is only needed to tell apart two windows of the SAME
    /// provider (both Claude windows share a mark); a lone gauge per provider
    /// is identified by its mark alone.
    static func showsPeriod(_ gauge: Gauge, in gauges: [Gauge]) -> Bool {
        gauges.filter { $0.origin == gauge.origin }.count > 1 && !gauge.period.isEmpty
    }

    /// The label read as a sentence, e.g. "Claude 5h limit 28 percent, Codex limit
    /// 48 percent (stale), 2.85M tokens today".
    static func accessibilityLabel(gauges: [Gauge], tokens: String?) -> String {
        var parts = gauges.map { g -> String in
            let name = g.origin.displayName
            let window = showsPeriod(g, in: gauges) ? " \(g.period)" : ""
            return "\(name)\(window) limit \(g.pct) percent\(g.stale ? " (stale)" : "")"
        }
        if let tokens { parts.append("\(tokens) tokens today") }
        return parts.isEmpty ? "TokenScope" : parts.joined(separator: ", ")
    }

    @MainActor
    static func image(gauges: [Gauge], tokens: String?, dark: Bool,
                      style: GaugeStyle = .dial) -> NSImage {
        var segments: [AnyView] = []
        for gauge in gauges {
            segments.append(AnyView(gaugeItem(
                gauge, period: showsPeriod(gauge, in: gauges) ? gauge.period : nil,
                dark: dark, style: style)))
        }
        if let t = tokens {
            segments.append(AnyView(Text(t).font(.system(size: 12, weight: .medium)).monospacedDigit()))
        }

        let content = HStack(spacing: 6) {
            ForEach(Array(segments.enumerated()), id: \.offset) { idx, seg in
                if idx > 0 {
                    Text("|").font(.system(size: 11)).foregroundStyle(.tertiary)
                }
                seg
            }
        }
        .foregroundStyle(.primary)
        .environment(\.colorScheme, dark ? .dark : .light)
        .padding(.horizontal, 1)
        .fixedSize()   // intrinsic width — without this ImageRenderer truncates ("28%"→"2…")

        let renderer = ImageRenderer(content: content)
        renderer.scale = 2   // retina menu bar
        let img = renderer.nsImage ?? NSImage(size: NSSize(width: 1, height: 1))
        img.isTemplate = false   // keep baked colors; don't let the bar monochrome it
        img.accessibilityDescription = accessibilityLabel(gauges: gauges, tokens: tokens)
        return img
    }

    @ViewBuilder
    private static func gaugeItem(_ gauge: Gauge, period: String?, dark: Bool,
                                  style: GaugeStyle) -> some View {
        let text = period.map { "\($0) \(gauge.pct)%" } ?? "\(gauge.pct)%"
        switch style {
        case .dial:
            HStack(spacing: 3) {
                Image(nsImage: MenuBarGauge.image(fraction: gauge.stale ? nil : Double(gauge.pct) / 100))
                BrandMarkView(origin: gauge.origin, size: 11)
                Text(text).font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .foregroundStyle(gauge.stale ? Color.secondary : Color.primary)
            }
        case .percent:
            let color = gauge.stale
                ? Color.secondary
                : LimitColors.text(LimitSeverity(utilization: Double(gauge.pct)), dark: dark)
            HStack(spacing: 3) {
                BrandMarkView(origin: gauge.origin, size: 11)
                Text(text).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(color)
            }
        }
    }
}

/// Publishes when the system switches between light and dark so the menu-bar
/// bitmap can be re-rendered with legible text.
final class AppearanceWatcher: ObservableObject {
    @Published private(set) var dark = AppearanceWatcher.isDark()

    init() {
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(changed),
            name: NSNotification.Name("AppleInterfaceThemeChangedNotification"), object: nil)
    }

    @objc private func changed() {
        DispatchQueue.main.async { self.dark = Self.isDark() }
    }

    static func isDark() -> Bool {
        // NSApp is nil in headless --snapshot/--menubar paths; default to dark.
        guard let appearance = NSApp?.effectiveAppearance else { return true }
        return appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}
