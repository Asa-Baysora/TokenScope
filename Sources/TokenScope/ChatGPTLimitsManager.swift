import Foundation
import SwiftUI
import Combine

/// Optional counterpart to LimitsManager for ChatGPT web quotas. The endpoint
/// is private/undocumented, so this class is intentionally isolated: a change
/// in ChatGPT's web surface can only affect this card, never local telemetry.
final class ChatGPTLimitsManager: ObservableObject {
    @Published private(set) var windows: [LimitWindow] = []
    @Published private(set) var connected = false
    @Published private(set) var lastUpdated: Date?
    @Published var errorMessage: String?
    /// Why the source is failing (nil = healthy). Published only on change; drives the rail's
    /// stale wording (`LimitRailPresentation.staleCause`).
    @Published private(set) var fault: LimitSourceFault?

    private var cookie = ""
    // 60 s base; this endpoint has been failing for weeks, so after 3 consecutive
    // failures the interval doubles (120 s, 240 s, … cap 30 min) until a success.
    private let scheduler = PollScheduler(base: 60)
    private var lastLoggedError: String?
    // Shared with the local source: same notif preference + threshold bands, so
    // whichever source is active fires the "Codex limit thresholds" alerts and
    // switching sources doesn't re-fire an already-notified band.
    private static let notificationKey = "chatgpt_limit_notifications_enabled"
    private var sessionThreshold = ThresholdTracker(key: "chatgpt_limit_notified_primary", thresholds: [25, 50, 75, 90])
    private var weeklyThreshold = ThresholdTracker(key: "chatgpt_limit_notified_secondary", thresholds: [50, 75, 90])

    private static let cookieKey = "chatgpt_session_cookie"
    private let endpoint = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    // The usage endpoint authenticates on a short-lived Bearer access token, NOT
    // the cookie. The cookie authenticates /api/auth/session, which mints that
    // token — so the user still pastes only the Cookie and we exchange it here.
    private let sessionEndpoint = URL(string: "https://chatgpt.com/api/auth/session")!

    init() {
        cookie = UserDefaults.standard.string(forKey: Self.cookieKey) ?? ""
        connected = !cookie.isEmpty
    }

    func start() {
        guard !scheduler.isRunning else { refresh(); return }
        scheduler.start { [weak self] in self?.refresh() }
    }

    /// Publish-on-change error plumbing (see LimitsManager.fail): assign only when
    /// the text differs, log on transition/new message, and show the backoff state
    /// in the message the gauge card/tooltip already displays.
    private func fail(_ message: String, authentication: Bool = false) {
        let first = scheduler.failed()
        let newFault: LimitSourceFault = authentication ? .authentication
            : .failing(backedOff: scheduler.backoff.isBackedOff)
        if fault != newFault { fault = newFault }
        let shown = message + (scheduler.note.map { " (\($0))" } ?? "")
        if errorMessage != shown { errorMessage = shown }
        if first || message != lastLoggedError {
            lastLoggedError = message
            FileLog.log("chatgpt limits: error — \(message)")
        }
    }

    /// Stop polling when the cookie is not the selected Codex source.
    func stop() {
        scheduler.stop()
    }

    func setCookie(_ raw: String) {
        cookie = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(cookie, forKey: Self.cookieKey)
        connected = !cookie.isEmpty
        windows = []
        errorMessage = nil
        fault = nil
        refresh()
    }

    func clearCookie() {
        cookie = ""
        UserDefaults.standard.removeObject(forKey: Self.cookieKey)
        connected = false
        windows = []
        errorMessage = nil
        fault = nil
    }

    func refresh() {
        guard !cookie.isEmpty else { return }
        // Two-step, mirroring the web app: the cookie mints a Bearer access token
        // via /api/auth/session, then that token authorizes the usage call.
        // (The usage endpoint rejects cookie-only auth with 401.)
        fetchAccessToken { [weak self] token in
            guard let self, let token else { return }
            self.fetchUsage(bearer: token)
        }
    }

    private func fetchAccessToken(_ completion: @escaping (String?) -> Void) {
        var request = URLRequest(url: sessionEndpoint)
        request.timeoutInterval = 15
        applyBrowserHeaders(to: &request)
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.fail("Network error: \(error.localizedDescription)")
                    completion(nil); return
                }
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, let data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    let auth = code == 401 || code == 403
                    self.fail(auth ? "Cookie rejected (expired?) — re-copy it"
                                   : "ChatGPT session check unavailable (HTTP \(code))", authentication: auth)
                    completion(nil); return
                }
                guard let token = obj["accessToken"] as? String, !token.isEmpty else {
                    // 200 with no token = signed out for this cookie's session.
                    self.fail("Signed out on chatgpt.com — open ChatGPT in the browser, then re-copy the Cookie",
                              authentication: true)
                    completion(nil); return
                }
                completion(token)
            }
        }.resume()
    }

    private func fetchUsage(bearer: String) {
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 15
        applyBrowserHeaders(to: &request)
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            DispatchQueue.main.async {
                if let error {
                    self.fail("Network error: \(error.localizedDescription)")
                    return
                }
                guard let response = response as? HTTPURLResponse else {
                    self.fail("No response")
                    return
                }
                guard response.statusCode == 200, let data else {
                    let auth = response.statusCode == 401 || response.statusCode == 403
                    self.fail(auth ? "ChatGPT rejected the request (session expired?) — re-copy the Cookie"
                                   : "ChatGPT usage unavailable (HTTP \(response.statusCode))", authentication: auth)
                    return
                }
                self.parse(data)
            }
        }.resume()
    }

    /// Headers common to both calls. The User-Agent must match the browser the
    /// cookie was copied from — Cloudflare binds the `cf_clearance` cookie to the
    /// UA that solved its challenge, so a mismatch triggers a fresh challenge.
    private func applyBrowserHeaders(to request: inout URLRequest) {
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("https://chatgpt.com", forHTTPHeaderField: "Origin")
        request.setValue("https://chatgpt.com", forHTTPHeaderField: "Referer")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
    }

    // Current macOS Safari (the browser the cookie is expected to come from).
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.5 Safari/605.1.15"

    // Same window ids/labels/accessors as the local OpenAILimitsManager so the
    // header card and menu-bar gauges read either source uniformly.
    private func percent(_ id: String) -> Int? {
        windows.first(where: { $0.id == id }).map { Int($0.utilization.rounded()) }
    }
    var primaryPercent: Int? { percent("codex-primary") }
    var secondaryPercent: Int? { percent("codex-secondary") }
    private func period(_ id: String) -> String? { windows.first(where: { $0.id == id })?.period }
    var primaryDuration: String? { period("codex-primary") }
    var secondaryDuration: String? { period("codex-secondary") }

    private struct RawWindow { let percent: Double; let minutes: Int?; let reset: Date? }

    /// The private response has changed across ChatGPT releases, so walk it for the
    /// stable concept (percent + optional window duration + reset) rather than a
    /// fixed shape, then present the two windows as Session (shorter rolling window)
    /// and Weekly (longer), mirroring Claude.
    private func parse(_ data: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            fail("Couldn't parse ChatGPT usage response")
            return
        }
        var raws: [RawWindow] = []
        collectRaw(root, into: &raws)
        var seen = Set<String>()
        let distinct = raws.filter { seen.insert("\($0.minutes ?? -1):\($0.percent)").inserted }
        let sorted = distinct.sorted { ($0.minutes ?? Int.max) < ($1.minutes ?? Int.max) }
        let newWindows: [LimitWindow] = sorted.prefix(2).enumerated().map { index, r in
            let session = index == 0
            let period = r.minutes.map { Self.duration($0) } ?? "limit"
            return LimitWindow(
                id: session ? "codex-primary" : "codex-secondary",
                label: "\(session ? "Session" : "Weekly") · \(period)",
                utilization: r.percent,
                resetsAt: r.reset,
                period: period)
        }
        guard !newWindows.isEmpty else {
            if !windows.isEmpty { windows = [] }
            fail("No recognized limits returned — ChatGPT's web response may have changed")
            return
        }
        // Publish only on change; `lastUpdated` moves on a changed payload, the
        // first fetch, or recovery after a failure (not on identical polls).
        let recovered = scheduler.succeeded()
        let changed = !LimitWindow.displayEqual(windows, newWindows)
        if changed { windows = newWindows }
        if changed || recovered || lastUpdated == nil { lastUpdated = Date() }
        if errorMessage != nil || fault != nil { errorMessage = nil; fault = nil }
        lastLoggedError = nil
        maybeNotify()
        if changed || recovered {
            FileLog.log("chatgpt limits: \(windows.map { "\($0.id)=\(Int($0.utilization))%" }.joined(separator: " "))")
        }
    }

    private func maybeNotify() {
        let d = UserDefaults.standard
        guard d.object(forKey: Self.notificationKey) == nil || d.bool(forKey: Self.notificationKey) else { return }
        if let s = windows.first(where: { $0.id == "codex-primary" }),
           let t = sessionThreshold.evaluate(percent: Int(s.utilization)) {
            Notifier.post(title: s.label + " limit " + String(t) + "%",
                          body: "You've used " + String(Int(s.utilization)) + "% of this Codex limit.",
                          id: "codex-limit-primary-" + String(t))
        }
        if let w = windows.first(where: { $0.id == "codex-secondary" }),
           let t = weeklyThreshold.evaluate(percent: Int(w.utilization)) {
            Notifier.post(title: w.label + " limit " + String(t) + "%",
                          body: "You've used " + String(Int(w.utilization)) + "% of this Codex limit.",
                          id: "codex-limit-secondary-" + String(t))
        }
    }

    private func collectRaw(_ value: Any, into output: inout [RawWindow]) {
        if let dict = value as? [String: Any] {
            if let percent = number(dict["used_percent"]) ?? number(dict["utilization"]),
               percent >= 0, percent <= 100 {
                let seconds = number(dict["window_seconds"]) ?? number(dict["window_duration_seconds"])
                    ?? number(dict["limit_window_seconds"])
                let minutes = number(dict["window_minutes"]) ?? seconds.map { $0 / 60 }
                let reset = date(dict["resets_at"]) ?? date(dict["reset_at"]) ?? date(dict["reset_time"])
                output.append(RawWindow(percent: percent, minutes: minutes.map { Int($0) }, reset: reset))
            }
            for (_, child) in dict { collectRaw(child, into: &output) }
        } else if let array = value as? [Any] {
            for child in array { collectRaw(child, into: &output) }
        }
    }

    private func number(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    private func date(_ value: Any?) -> Date? {
        if let seconds = number(value), seconds > 1_000_000_000 {
            return Date(timeIntervalSince1970: seconds)
        }
        guard let text = value as? String else { return nil }
        return Self.iso.date(from: text) ?? Self.isoPlain.date(from: text)
    }

    private static func duration(_ minutes: Int) -> String {
        if minutes > 0, minutes % (24 * 60) == 0 { return "\(minutes / (24 * 60))d" }
        if minutes > 0, minutes % 60 == 0 { return "\(minutes / 60)h" }
        return "\(minutes)m"
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()
}
