import WebKit

// The challenge-friendly metadata transport: one hidden WKWebView, created on
// the first metadata lookup and kept for the app's life. A real browser
// presents a real TLS + JS fingerprint, runs Cloudflare's automatic check,
// and the DEFAULT website data store persists its cookies (cf_clearance)
// across launches — one passed check keeps working for weeks. Requests are
// serialized with a polite gap so lookups never read as a bot burst.
//
// If Cloudflare demands an INTERACTIVE human check, this throws with
// instructions to open Find Metadata (same cookie store) — a person passes
// it there once and the background session inherits the clearance. Never
// automated.
@MainActor
final class BrowserSession: NSObject, WKNavigationDelegate {
    static let shared = BrowserSession()

    private var webView: WKWebView?
    private var navContinuation: CheckedContinuation<Void, Never>?
    /// Which navigation the pending continuation belongs to, so a timeout
    /// armed for one load can never resume a later one's.
    private var navToken = UUID()
    /// How long to wait for didFinish/didFail before carrying on anyway.
    ///
    /// A WKWebView load is not guaranteed to produce either — a stalled
    /// server, a navigation superseded by Cloudflare's own redirect, a
    /// provisional load that neither commits nor errors. That await was
    /// unbounded, which parked the whole organize pipeline on
    /// "Searching AdultEmpire, then IAFD…" with nothing in the log, because
    /// the next line is the one that does the logging. Worse: fetches are
    /// serialized on `chain`, so ONE stuck navigation queued every later
    /// lookup in the app behind it for the rest of the session.
    private static let navigationCeiling: TimeInterval = 20

    /// Consecutive loads that hit the ceiling without the DOM ever becoming
    /// what we asked for.
    ///
    /// Bounding ONE load stops the pipeline parking forever, but it does not
    /// stop the pile-up: fetches are serialised, so ten queued lookups against
    /// a stalling site still cost ten ceilings back to back, each followed by
    /// its own 25 s DOM poll — minutes of a batch reporting nothing. After
    /// this many in a row the session says so and fails the rest fast; one
    /// good page resets it.
    private static let deadLoadsBeforeGivingUp = 3
    private var consecutiveDeadLoads = 0
    private var chain: Task<String, Error>?
    private var lastFetchEnded = Date.distantPast
    /// Human-ish spacing between page loads.
    private let minimumGap: TimeInterval = 2.0

    /// What the session knows about itself. Checked ONCE before a batch
    /// rather than rediscovered per lookup — rediscovering it is what turns
    /// one expired cookie into "IAFD is broken" across organize, the picker
    /// and the web viewer simultaneously.
    enum Readiness: Equatable {
        case unknown
        case ready
        /// Cloudflare wants a person. Work continues without performer names.
        case challenged(String)

        var isChallenged: Bool { if case .challenged = self { true } else { false } }
    }

    private(set) var readiness: Readiness = .unknown
    /// When the session last came back with a real page — the clearance cookie
    /// lapses from disuse more than from age.
    private(set) var lastGoodFetch: Date?

    /// Fetch a page's HTML through the browser. Serialized — concurrent
    /// callers queue behind each other in call order.
    ///
    /// `until` is the readiness test: keep polling the live DOM until the page
    /// is the thing we came for. Without it, "still rendering" and "not there"
    /// are the same answer — which is how a search that DOES have one result
    /// came back empty.
    func fetchHTML(from url: URL, until ready: (@Sendable (String) -> Bool)? = nil) async throws -> String {
        let previous = chain
        let task = Task { () throws -> String in
            _ = try? await previous?.value
            return try await self.performFetch(url, until: ready)
        }
        chain = task
        return try await task.value
    }

    private func performFetch(_ url: URL,
                              until ready: (@Sendable (String) -> Bool)?) async throws -> String {
        if consecutiveDeadLoads >= Self.deadLoadsBeforeGivingUp {
            let reason = "\(consecutiveDeadLoads) page loads in a row went nowhere — "
                + "the site is unreachable or challenging. Open Find Metadata once to retry."
            readiness = .challenged(reason)
            throw MetadataFetchError.fetchFailed(reason)
        }
        let webView = ensureWebView()
        let sinceLast = Date().timeIntervalSince(lastFetchEnded)
        if sinceLast < minimumGap {
            try? await Task.sleep(for: .seconds(minimumGap - sinceLast))
        }
        defer { lastFetchEnded = Date() }

        webView.load(URLRequest(url: url))
        // Timing out here is NOT failing. The DOM poll below asks the page
        // what it actually is, and often gets a usable answer — the delegate
        // callback is a hint about when to start looking, not the answer.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            navContinuation = continuation
            let token = UUID()
            navToken = token
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Self.navigationCeiling))
                guard self.navToken == token else { return }
                self.resumeNavigation()
            }
        }

        // Cloudflare's JS check navigates again on its own once it passes —
        // poll the DOM rather than counting navigations.
        var lastSeen = ""
        for _ in 0..<25 {
            let raw = try? await webView.evaluateJavaScript("document.documentElement.outerHTML")
            if let html = raw as? String, !html.isEmpty, !Self.looksLikeChallenge(html) {
                lastSeen = html
                if ready?(html) ?? true {
                    await syncCookiesToShared()
                    consecutiveDeadLoads = 0
                    readiness = .ready
                    lastGoodFetch = Date()
                    return html
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        // Past the ceiling. If the challenge never cleared, say so and record
        // it; if the page loaded but never became what we wanted, that is a
        // different failure and gets the page we did get.
        if lastSeen.isEmpty {
            consecutiveDeadLoads += 1
            let reason = "The site wants a human check — open Find Metadata, "
                + "load any of its pages once, then retry"
            readiness = .challenged(reason)
            throw MetadataFetchError.fetchFailed(reason)
        }
        consecutiveDeadLoads = 0
        readiness = .ready
        lastGoodFetch = Date()
        return lastSeen
    }

    /// Ask the session, once, whether it can reach the site — so a batch can
    /// decide up front instead of discovering it 40 projects in.
    @discardableResult
    func checkReadiness(force: Bool = false) async -> Readiness {
        if !force, readiness == .ready,
           let last = lastGoodFetch, Date().timeIntervalSince(last) < 3600 {
            return readiness
        }
        // The probe target is the credits definition's own front door —
        // asking a site the user never installed would answer a question
        // nobody asked.
        guard let landing = ScraperEngine.shared.creditsDefinition
            .flatMap({ $0.landingURL ?? $0.search?.url.replacingOccurrences(of: "{query}", with: "") }),
              let url = URL(string: landing) else { return readiness }
        _ = try? await fetchHTML(from: url) { !Self.looksLikeChallenge($0) && $0.count > 2000 }
        return readiness
    }

    nonisolated static func looksLikeChallenge(_ html: String) -> Bool {
        html.contains("Just a moment") || html.contains("challenge-platform")
            || html.contains("cf-turnstile") || html.contains("Verifying you are human")
    }

    private func ensureWebView() -> WKWebView {
        if let webView { return webView }
        let configuration = WKWebViewConfiguration()
        // Persistent store — shared with the visible Find Metadata browser,
        // so clearance earned in either place serves both.
        configuration.websiteDataStore = .default()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 900),
                             configuration: configuration)
        view.navigationDelegate = self
        webView = view
        return view
    }

    /// Copy the browser's cookies for every installed definition's hosts
    /// into the shared jar so plain URLSession requests (headshot images)
    /// ride the same session.
    private func syncCookiesToShared() async {
        guard let store = webView?.configuration.websiteDataStore.httpCookieStore else { return }
        let hosts = ScraperEngine.shared.definitions().flatMap(\.hosts)
        for cookie in await store.allCookies()
        where hosts.contains(where: { cookie.domain.contains($0) }) {
            HTTPCookieStorage.shared.setCookie(cookie)
        }
    }

    /// Resume exactly once, whoever gets here first — the delegate or the
    /// ceiling. Nilling the continuation IS the once-only guard; a second
    /// call, or a Cloudflare self-navigation arriving after we moved on, is a
    /// no-op rather than a double-resume trap.
    private func resumeNavigation() {
        guard let continuation = navContinuation else { return }
        navContinuation = nil
        navToken = UUID()
        continuation.resume()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        resumeNavigation()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        resumeNavigation()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        resumeNavigation()
    }
}
