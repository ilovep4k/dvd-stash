import SwiftUI
import WebKit

// In-app metadata browser. Opens on a service chooser — NO search fires
// until the user picks Adult DVD Marketplace or IAFD (more services can slot
// in later). The user browses to the right DVD page — completing any
// age/disclaimer gate themselves — and clicks "Use This Page". The page's HTML
// is handed to the vendored metadata-scraper.py, which writes metadata.md and
// downloads cover art into the project folder. The scraper never overwrites an
// existing metadata.md.
//
// Uses the DEFAULT website data store on purpose: cookies persist across
// launches and are shared with the hidden BrowserSession, so an age gate
// or Cloudflare check passed here keeps background lookups working too.
struct MetadataBrowserView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    let project: DVDProject

    @State private var controller = MetadataBrowserController()
    @State private var isImporting = false
    /// No search fires until a service is picked from the chooser.
    @State private var serviceChosen = false
    /// What to search for. Seeded from the project's title, then the user's.
    ///
    /// EVERY search path reads this — the chooser's buttons and the toolbar's
    /// "Search Marketplace"/"Search IAFD" — because a field that only some of
    /// them honoured would be worse than no field at all.
    @State private var searchTerm = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Find Metadata — \(project.title)")
                        .font(.headline)
                    Text(controller.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button("Search Marketplace") {
                    serviceChosen = true
                    controller.searchMarketplace(title: effectiveQuery)
                }
                Button("Search IAFD") {
                    serviceChosen = true
                    controller.searchIAFD(title: effectiveQuery)
                }
                .help("Note: iafd.com is unreachable while Tailscale's DNS filter blocks it")
            }
            .padding(10)

            Divider()

            ZStack {
                WebViewRepresentable(webView: controller.webView)
                if !serviceChosen {
                    serviceChooser
                }
            }
            // Opened from "Scrape <site>": the choice was already made in the
            // menu, so asking again would be asking twice.
            .task(id: viewModel.metadataBrowserService) {
                guard let service = viewModel.metadataBrowserService, !serviceChosen else { return }
                serviceChosen = true
                start(service)
            }
            // Opened at a known page — no chooser, and no search either. The
            // URL is already recorded in metadata.md, so searching for it
            // again would be asking a question we have the answer to.
            .task(id: viewModel.metadataBrowserURL) {
                guard let url = viewModel.metadataBrowserURL, !serviceChosen else { return }
                serviceChosen = true
                controller.webView.load(URLRequest(url: url))
                controller.statusText = "\(url.host ?? "Source"): the page this metadata came from"
            }

            Divider()

            HStack {
                Text(viewModel.metadataBrowserReplacesArtwork
                     ? "Pick the page whose covers you want. Its front and back REPLACE this project's artwork."
                     : "Browse to the DVD's page, then import. Existing metadata.md files are never overwritten.")
                    .font(.caption)
                    .foregroundStyle(viewModel.metadataBrowserReplacesArtwork ? .orange : .secondary)
                Spacer()
                Button("Close") {
                    // Closing by hand stops the batch too — pressing Close on
                    // the third of twenty means stop, not "show me the fourth".
                    viewModel.metadataBrowserCancelled()
                }
                .keyboardShortcut(.cancelAction)
                Button(isImporting ? "Importing…" : "Use This Page") {
                    isImporting = true
                    Task {
                        await viewModel.importMetadata(from: controller, into: project)
                        isImporting = false
                        controller.toast = "Metadata imported"
                        try? await Task.sleep(for: .seconds(1.2))
                        viewModel.metadataBrowserFinished()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isImporting || !controller.onProductPage)
                .help(controller.onProductPage
                      ? "Import this DVD's metadata and cover art into the project"
                      : "Navigate to a DVD's own page first (not a search or category page)")
            }
            .padding(10)
        }
        .frame(minWidth: 860, minHeight: 640)
        .overlay(alignment: .bottom) {
            if let toast = controller.toast {
                Text(toast)
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().stroke(.quaternary))
                    .padding(.bottom, 56)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: controller.toast)
        .onAppear {
            // Switched off, the callback is simply never installed: the match
            // still navigates to the DVD's page, and "Use This Page" lights up
            // there because it is gated on `onProductPage`. So "not automatic"
            // costs one click, not a different flow.
            guard viewModel.metadataAutoMatch else {
                controller.statusText = "Matches will wait for Use This Page"
                return
            }
            controller.onExactMatch = {
                // Exact title match → ingest without a click, show the toast,
                // then the window closes itself.
                isImporting = true
                Task {
                    await viewModel.importMetadata(from: controller, into: project)
                    isImporting = false
                    controller.toast = "Metadata imported"
                    try? await Task.sleep(for: .seconds(1.2))
                    viewModel.metadataBrowserFinished()
                }
            }
        }
    }

    /// Aim the browser at one site by name. Matched loosely because the name
    /// comes from a scraper definition on disk — "IAFD", "IafdStreaming" and
    /// "Adult DVD Marketplace" all have to land somewhere sensible, and a site
    /// nobody has wired a search for still opens its own page rather than
    /// silently doing nothing.
    private func start(_ service: String) {
        let name = service.lowercased()
        // MetadataSite.named is the same rule the chooser and the importer
        // use, so "which site is this" is answered in one place.
        switch MetadataSite.named(service) {
        case .iafd:
            controller.searchIAFD(title: effectiveQuery)
            return
        case .marketplace:
            controller.searchMarketplace(title: effectiveQuery)
            return
        case .adultEmpire:
            // The SAME call Organize makes, and it has to be: AdultEmpire's
            // own definition offers only `sceneByName`, which searches /vod —
            // streaming clips, not discs — and the site answers a cold search
            // URL with its age wall rather than results. searchAdultEmpire
            // passes the age gate first and searches /allsearch. Clicking
            // AdultEmpire here used to do NOTHING AT ALL: with no landing URL
            // in the definition it fell to the final else, which silently
            // reopened the chooser.
            controller.searchAdultEmpire(title: effectiveQuery)
            return
        case nil:
            break
        }
        if let definition = ScraperEngine.shared.definitions()
            .first(where: { $0.name.caseInsensitiveCompare(service) == .orderedSame }) {
            // A definition that CAN search should search. Only falling back to
            // the landing page meant a scraper with a perfectly good query URL
            // still dumped you on a home page to navigate by hand.
            if let template = definition.searchURL,
               let url = URL(string: template.replacingOccurrences(
                   of: "{query}",
                   with: effectiveQuery.addingPercentEncoding(
                       withAllowedCharacters: .urlQueryAllowed) ?? effectiveQuery)) {
                controller.webView.load(URLRequest(url: url))
                controller.statusText = "\(service): pick the DVD, then Use This Page"
            } else if let landing = definition.landingURL.flatMap(URL.init(string:)) {
                controller.webView.load(URLRequest(url: landing))
                controller.statusText = "\(service): browse to the DVD's page, then Use This Page"
            } else {
                serviceChosen = false
            }
        } else {
            // Nothing to open: fall back to letting them choose rather than
            // showing a blank web view.
            serviceChosen = false
        }
    }

    /// The pick-a-service modal: nothing loads, nothing searches, until one
    /// of these is clicked. Room for more services later.
    /// The pick-a-service modal, built from the REGISTRY.
    ///
    /// It used to name two sites in Swift. That is the wrong place for a list
    /// of sites in an app whose scrapers live in data files — a definition
    /// could load correctly and still be unreachable, which is exactly what
    /// happened when AdultEmpire was added.
    private var serviceChooser: some View {
        VStack(spacing: 14) {
            Text("Where should we look?")
                .font(.title3.bold())

            // The search itself, shown and editable before anything runs.
            //
            // This replaced a line of prose saying no search runs until you
            // pick a service. The field says that better by BEING the search
            // and visibly not having run — and it fixes the thing that
            // actually makes a lookup miss, which is the folder name not
            // being what the site calls the film. Correcting it used to mean
            // searching with the wrong title, waiting, and retyping it in the
            // site's own box.
            VStack(alignment: .leading, spacing: 4) {
                Text("Searching for")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Title to search for", text: $searchTerm)
                    .textFieldStyle(.roundedBorder)
                    // No onSubmit: Return here would have to guess a service,
                    // and picking one is the whole point of this screen.
            }
            .frame(maxWidth: 420)

            // Stacked, IAFD first. A row of three made them look
            // interchangeable; they are a preference order.
            //
            // MetadataSite, not ScraperEngine.searchableNames(): a button here
            // has to lead somewhere that can actually be imported, and only
            // these three map to a scraper flag. The two lists disagreed, so a
            // definition with a searchURL got a button, browsed fine, and left
            // "Use This Page" disabled forever.
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Self.chooserOrder, id: \.self) { site in
                    serviceButton(
                        site.displayName,
                        icon: site.icon,
                        prominent: site == .adultEmpire,
                        ok: hasDelivered(site.displayName),
                        okNote: note(for: site.displayName, delivered: true),
                        missingNote: note(for: site.displayName, delivered: false)
                    ) {
                        serviceChosen = true
                        start(site.displayName)
                    }
                }
            }
            .frame(maxWidth: 420)

            Divider().frame(maxWidth: 420)
            // The one decision that changes what a search DOES, so it sits
            // where the search is chosen rather than three panes away in
            // Settings.
            Toggle(isOn: Binding(get: { viewModel.metadataAutoMatch },
                                 set: { viewModel.metadataAutoMatch = $0 })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Import an exact match automatically")
                    Text(viewModel.metadataAutoMatch
                         ? "A confident match is imported without asking."
                         : "A match opens its page and waits for Use This Page.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .help("Off is the safer setting when a title is one two studios both used — "
                  + "metadata.md is never overwritten, so a wrong import is expensive to undo")
        }
        .padding(30)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
        // Seeded once. Deliberately not re-seeded on every appearance, or an
        // edit would be thrown away the moment the chooser came back after a
        // search that missed — which is exactly when the correction matters.
        .onAppear { if searchTerm.isEmpty { searchTerm = project.title } }
    }

    /// The order the chooser offers them in.
    ///
    /// Deliberately NOT `MetadataSite.allCases`. That order belongs to the
    /// enum and is read elsewhere for its own reasons (`metadataServices`),
    /// so reordering the enum to rearrange one screen would be changing a
    /// shared thing to fix a local one.
    private static let chooserOrder: [MetadataSite] = [.iafd, .marketplace, .adultEmpire]

    /// What a search actually runs with: what was typed, or the project's
    /// title when the field has been left alone or emptied.
    ///
    /// Falling back rather than refusing on empty — clearing the box and
    /// clicking a service should search for something sensible, not nothing.
    private var effectiveQuery: String {
        let typed = searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? project.title : typed
    }

    /// Has this source actually put something in the file?
    ///
    /// For IAFD the bar is higher than "the site answered": a tick means the
    /// SCENE BREAKDOWN landed, because that is what rip names are built from,
    /// so "matched but no scenes" has to read as unfinished.
    private func hasDelivered(_ service: String) -> Bool {
        let contributed = ProjectMetadataService.hasContribution(
            from: service, projectFolder: project.folderURL)
        guard service.lowercased().contains("iafd") else { return contributed }
        return contributed && ProjectMetadataService.hasSceneBreakdown(projectFolder: project.folderURL)
    }

    private func note(for service: String, delivered: Bool) -> String {
        let name = service.lowercased()
        if name.contains("iafd") {
            if delivered { return "Scene breakdown imported" }
            return ProjectMetadataService.hasContribution(from: service, projectFolder: project.folderURL)
                ? "Matched, but no scene breakdown — rip names need it"
                : "No match yet — rip names come from this"
        }
        if name.contains("empire") {
            return delivered ? "Runtime, features and scene titles imported"
                             : "Nothing imported — this is the only source for runtime and features"
        }
        return delivered ? "Release details and artwork imported" : "Nothing imported from here yet"
    }

    /// One plugin, with whether it has actually delivered for this project.
    /// The status is the point: after an organize, "did both of these run?"
    /// was only answerable by reading metadata.md by hand.
    private func serviceButton(_ title: String, icon: String, prominent: Bool,
                               ok: Bool, okNote: String, missingNote: String,
                               action: @escaping () -> Void) -> some View {
        VStack(spacing: 5) {
            // Two branches rather than a type-erased style: SwiftUI has no
            // AnyButtonStyle, and .borderedProminent/.bordered aren't the same
            // type to pick between at runtime.
            Group {
                if prominent {
                    Button(action: action) {
                        Label(title, systemImage: icon)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button(action: action) {
                        Label(title, systemImage: icon)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                }
            }
            HStack(spacing: 4) {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                Text(ok ? okNote : missingNote)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .font(.caption)
            .foregroundStyle(ok ? Color.green : Color.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@Observable
@MainActor
final class MetadataBrowserController: NSObject, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView
    var statusText = "Loading…"
    var onProductPage = false
    /// Transient toast text (auto-clears).
    var toast: String?
    /// Called when an exact title match auto-navigated to its product page —
    /// the view runs the import.
    var onExactMatch: (() -> Void)?

    /// Queued destination while the Marketplace age gate is being passed.
    private var pendingAfterGate: URL?
    /// The real URL behind a page rendered with loadHTMLString — webView.url
    /// is the base URL in that case, so this keeps the site detection honest.
    private var shownURL: URL?
    /// The normalized title we're trying to exact-match on the results page.
    private var exactMatchTitle: String?
    /// Set when navigation to a product page came from an exact match.
    private var autoIngestOnProduct = false

    override init() {
        let configuration = WKWebViewConfiguration()
        // Persistent, shared with BrowserSession — see the header note.
        configuration.websiteDataStore = .default()
        // No popups, ever — ad windows are a distraction.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    /// Abandon whatever this controller was doing.
    ///
    /// Called when an organize is stopped. Without it the hidden web view goes
    /// on loading a search nobody is waiting for, and — worse — an exact match
    /// that lands after the user pressed Cancel still fires `onExactMatch` and
    /// imports. Dropping the callback is what makes the stop mean "do not
    /// write anything", not just "stop telling me about it".
    func stop() {
        exactMatchTitle = nil
        autoIngestOnProduct = false
        pendingAfterGate = nil
        onExactMatch = nil
        webView.stopLoading()
        statusText = "Stopped"
    }

    /// Popup requests (window.open / target=_blank) are swallowed.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }

    func searchMarketplace(title: String) {
        var components = URLComponents(string: "https://www.adultdvdmarketplace.com/xcart/adult_dvd/dvd_search.php")!
        components.queryItems = [.init(name: "type", value: "title"),
                                 .init(name: "search", value: title)]
        exactMatchTitle = title
        // Auto-pass the age gate (user-configured behavior): hit the
        // disclaimer's action=enter URL first — it sets the session cookie —
        // then load the real search.
        pendingAfterGate = components.url
        load("https://www.adultdvdmarketplace.com/xcart/adult_dvd/disclaimer.php?action=enter&site=us")
    }

    /// AdultEmpire gates on a click that sets a session cookie, exactly like
    /// Marketplace's disclaimer — so it is passed the same way: request the
    /// endpoint the button calls, then load the real search.
    func searchAdultEmpire(title: String) {
        // /dvd/search, not /allsearch and not /vod: this app catalogues DISCS.
        // allsearch mixes in clips, scenes and performers, and the scraper
        // definition's own entry point is /vod/search — streaming, which is a
        // different catalogue with different titles.
        var components = URLComponents(string: "https://www.adultdvdempire.com/dvd/search")!
        components.queryItems = [.init(name: "q", value: title)]
        exactMatchTitle = title
        pendingAfterGate = components.url
        load("https://www.adultdvdempire.com/Account/AgeConfirmation?ageConfirmationClicked=true")
    }

    private func showToast(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(for: .seconds(3))
            if toast == message { toast = nil }
        }
    }

    func searchIAFD(title: String) {
        // .urlQueryAllowed leaves &, =, + and ? unescaped, which corrupts the
        // query for any title containing them — same fix MetadataFetcher needed.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?;,")
        let query = title.addingPercentEncoding(withAllowedCharacters: allowed) ?? title
        // Land on the site first, then search — exactly how the Marketplace
        // flow passes its gate. Hitting results.asp cold gives Cloudflare a
        // request with no session behind it, which is what was coming back
        // as a strange half-page instead of results.
        guard let results = URL(string: "https://www.iafd.com/results.asp?searchtype=comprehensive&searchstring=\(query)")
        else { return }
        // IAFD 403s a cold navigation from this web view, and its results are
        // drawn by DataTables after the load event, so driving it by
        // navigation was unreliable in two separate ways. Instead the page is
        // FETCHED through BrowserSession — the session that already works
        // for every other IAFD lookup — and then rendered here with its own
        // URL as the base, so styling, links and "Use This Page" all behave
        // as if we had navigated.
        // Straight to the results page. Measured on this machine: a direct
        // hit answers 21 KB with no challenge, while iafd.com's home page
        // fails outright — the opposite of what it did on the previous IP, so
        // whatever blocks it is address-based and moves around. Cookies are
        // persistent (the DEFAULT data store, shared with BrowserSession),
        // so a session earned anywhere carries over.
        // NO auto-follow. This is a browser, like the Marketplace side: it
        // lands on the results for the guessed title and the user drives from
        // there — refine the search, click through, solve a Cloudflare check
        // by hand if one appears. The old behaviour chased the matching movie
        // page itself, polling for DataTables to render for up to 30 s, which
        // is what made this feel like a stuck custom search instead of a web
        // page. "Use This Page" lights up on any title page it reaches.
        statusText = "IAFD — search or click through, then Use This Page"
        load(results.absoluteString)
    }

    /// The movie link from a results page whose title matches (normalised),
    /// or the only one when there is just one. Parsed in Swift so DataTables'
    /// render timing cannot matter.
    static func movieLink(in html: String, matching wanted: String) -> URL? {
        func normalize(_ value: String) -> String {
            value.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let want = normalize(wanted)
        let pattern = #"<a\s+href="([^"]*title\.rme[^"]*)"[^>]*>([^<]+)</a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        var candidates: [(url: String, title: String)] = []
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let href = Range(match.range(at: 1), in: html),
                  let text = Range(match.range(at: 2), in: html) else { continue }
            candidates.append((String(html[href]), String(html[text])))
        }
        let hit = candidates.first { entry in
            let found = normalize(entry.title)
            // Series rule: an unnumbered first release equals its "1".
            return found == want || found == want + "1" || found + "1" == want
        } ?? (candidates.count == 1 ? candidates[0] : nil)
        guard let hit else { return nil }
        return URL(string: hit.url.hasPrefix("http") ? hit.url : "https://www.iafd.com/" + hit.url.drop { $0 == "/" })
    }

    /// Open the results row matching `wanted`. IAFD renders its results with
    /// DataTables, which fills the table AFTER the load event — querying once
    /// at didFinish always found an empty table and gave up. So it retries
    /// for a few seconds, and stops early if the user browses elsewhere.
    private func openIAFDMatch(_ wanted: String, attempt: Int = 0) {
        guard webView.url?.path.lowercased().contains("results.asp") == true else { return }
        let script = """
        (() => {
          const wanted = \(String(reflecting: wanted));
          const normalize = v => v.toLowerCase().replace(/[^a-z0-9]/g, '');
          const w = normalize(wanted);
          const rows = [...document.querySelectorAll('a[href*="title.rme"]')];
          const exact = rows.find(a => {
            const n = normalize(a.textContent);
            return n === w || n === w + '1' || n + '1' === w;
          });
          const link = exact || (rows.length === 1 ? rows[0] : null);
          return link ? new URL(link.getAttribute('href'), document.baseURI).href : '';
        })()
        """
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            guard let self else { return }
            if let href = result as? String, !href.isEmpty, let movie = URL(string: href) {
                self.statusText = "Opening the matching title…"
                self.webView.load(URLRequest(url: movie))
            } else if attempt < 40 {
                // IAFD's results are slow AND DataTables-rendered; six
                // seconds of retries expired long before the rows existed.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(750))
                    self.openIAFDMatch(wanted, attempt: attempt + 1)
                }
            } else {
                self.showToast("Pick the right title from these results")
            }
        }
    }

    private func load(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        webView.load(URLRequest(url: url))
    }

    /// The current page's full HTML, for the scraper.
    func pageHTML() async throws -> String {
        let result = try await webView.evaluateJavaScript("document.documentElement.outerHTML")
        guard let html = result as? String, !html.isEmpty else {
            throw MetadataBrowserError.emptyPage
        }
        return html
    }

    /// The page on screen — the real URL when a fetched page was rendered
    /// with loadHTMLString. Recorded in metadata.md as the source link.
    var currentURL: URL? { shownURL ?? webView.url }

    /// Which scraper flag the current page maps to, from its host + path.
    var currentSite: MetadataSite? {
        currentURL.flatMap(MetadataSite.matching)
    }

    private func refreshPageState() {
        statusText = webView.url?.absoluteString ?? ""
        onProductPage = currentSite != nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        refreshPageState()
        // Gate passed → continue to where we were actually headed.
        if let next = pendingAfterGate {
            pendingAfterGate = nil
            webView.load(URLRequest(url: next))
            return
        }
        // Fallback: if the gate reappears mid-browse, click its ENTER link.
        if let url = webView.url, url.path.contains("disclaimer.php"),
           url.query?.contains("action=enter") != true {
            webView.evaluateJavaScript(
                #"document.querySelector('a[href*="action=enter"]')?.click()"#,
                completionHandler: nil
            )
            return
        }
        // Product page reached via exact match → hand off to the importer.
        if autoIngestOnProduct, currentSite != nil {
            autoIngestOnProduct = false
            onExactMatch?()
            return
        }
        // IAFD results page → open the matching movie page so the user lands
        // on the DVD itself, the way the Marketplace flow does. It stops
        // there rather than importing: seeing the page is the point, and
        // "Use This Page" lights up once it loads.
        if let wanted = exactMatchTitle, let url = webView.url,
           url.path.lowercased().contains("results.asp") {
            exactMatchTitle = nil
            openIAFDMatch(wanted)
            return
        }
        // Results page while an exact-match search is pending → look for the
        // one result whose title matches exactly (normalized) and open it.
        //
        // Two sites, one rule. AdultEmpire had NO branch here at all: the
        // search loaded and nothing ever read it, so the 45-second timeout in
        // autoFetchAdultEmpire was the only thing that ever happened and every
        // disc logged "no exact match". Its product pages are /<id>/<slug>.html
        // — the numeric id is what separates a title from the browse pages
        // sharing the host.
        if let wanted = exactMatchTitle, let url = webView.url {
            let host = url.host?.lowercased() ?? ""
            let selector: String?
            if url.path.contains("dvd_search.php") {
                selector = #"a[href*="dvd_view_"]"#
            } else if host.contains("empire"), url.path.contains("/search") {
                selector = #"a[href*=".html"]"#
            } else {
                selector = nil
            }
            guard let selector else { return }
            exactMatchTitle = nil
            let script = """
            (() => {
              const wanted = \(String(reflecting: wanted));
              // Punctuation is dropped entirely, which is what makes
              // "The Lantern #17" and "The Lantern 17" the same disc — the # is
              // a house style, not part of the name.
              const normalize = v => v.toLowerCase().replace(/[^a-z0-9]/g, '');
              // Series rule: an unnumbered first release equals its "1"
              // ("Title" ≡ "Title 1"); explicit numbers must match exactly.
              const w = normalize(wanted);
              const link = [...document.querySelectorAll('\(selector)')]
                .filter(item => /^\\/\\d+\\/|dvd_view_/.test(new URL(item.getAttribute('href'), document.baseURI).pathname)
                                || item.getAttribute('href').includes('dvd_view_'))
                .find(item => {
                  const n = normalize(item.textContent);
                  return n === w || n === w + '1' || n + '1' === w;
                });
              return link ? new URL(link.getAttribute('href'), document.baseURI).href : '';
            })()
            """
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                guard let self else { return }
                if let href = result as? String, !href.isEmpty, let product = URL(string: href) {
                    self.statusText = "Exact match, opening…"
                    self.autoIngestOnProduct = true
                    self.webView.load(URLRequest(url: product))
                } else {
                    self.showToast("Could Not Match Exactly")
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        statusText = "Failed to load: \(error.localizedDescription)"
        onProductPage = false
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        shownURL = nil
        statusText = "Loading \(webView.url?.host ?? "")…"
        onProductPage = false
    }
}

enum MetadataSite: CaseIterable {
    case marketplace, iafd, adultEmpire

    var scraperFlag: String {
        switch self {
        case .marketplace: "--marketplace-html"
        case .iafd: "--iafd-html"
        case .adultEmpire: "--adultempire-html"
        }
    }

    var label: String {
        switch self {
        case .marketplace: "Marketplace"
        case .iafd: "IAFD"
        case .adultEmpire: "AdultEmpire"
        }
    }

    /// What the chooser calls it, and what a scraper definition has to be
    /// named to mean this site.
    var displayName: String {
        switch self {
        case .marketplace: "Adult DVD Marketplace"
        case .iafd: "IAFD"
        case .adultEmpire: "AdultEmpire"
        }
    }

    var icon: String {
        switch self {
        case .marketplace: "bag"
        case .iafd: "person.2"
        case .adultEmpire: "film"
        }
    }

    /// One sentence on what this source is actually for.
    var summary: String {
        switch self {
        case .marketplace: "Printed release facts and the sleeve scan."
        case .iafd: "The scene breakdown — who is in each scene."
        case .adultEmpire: "Runtime, features, box art and named scenes."
        }
    }

    private var hosts: [String] {
        switch self {
        case .marketplace: ["adultdvdmarketplace"]
        case .iafd: ["iafd"]
        case .adultEmpire: ["adultempire", "adultdvdempire"]
        }
    }

    /// Is this URL a DVD's own page, rather than a search or a browse page?
    private func isProductPage(_ url: URL) -> Bool {
        switch self {
        case .marketplace: url.path.contains("dvd_view")
        case .iafd: url.path.lowercased().contains("title")
        // AdultEmpire product pages are /<id>/<slug>.html — the id is what
        // separates a title from the browse pages that share the host.
        case .adultEmpire: url.path.range(of: #"^/\d+/"#, options: .regularExpression) != nil
        }
    }

    /// The site this page belongs to, or nil if nothing here can import it.
    ///
    /// ONE list. The host rules used to live here as a hardcoded chain while
    /// the chooser was built from `ScraperEngine.searchableNames()` — two lists
    /// that could disagree, and did: a definition with a searchURL and a movie
    /// scraper got a button, you could browse to its page, and "Use This Page"
    /// stayed disabled forever because nothing mapped that host to a scraper
    /// flag. A source you cannot import is not a source this window should
    /// offer.
    static func matching(_ url: URL) -> MetadataSite? {
        guard let host = url.host?.lowercased() else { return nil }
        return allCases.first { site in
            site.hosts.contains { host.contains($0) } && site.isProductPage(url)
        }
    }

    /// Named by a scraper definition, loosely — "IAFD", "IafdStreaming" and
    /// "Adult DVD Marketplace" all have to land somewhere sensible.
    static func named(_ service: String) -> MetadataSite? {
        let name = service.lowercased()
        if name.contains("iafd") { return .iafd }
        if name.contains("marketplace") || name.contains("adultdvd") && !name.contains("empire") {
            return .marketplace
        }
        if name.contains("empire") { return .adultEmpire }
        return nil
    }
}

#if DEBUG
extension MetadataSite {
    /// The naming rule is subtle enough to break silently: "adultdvdempire"
    /// contains BOTH "adultdvd" and "empire", and Swift binds && tighter than
    /// ||, so the marketplace branch has to exclude empire explicitly. Asserts
    /// the mapping — a relationship — never a display string.
    static func routingSelfTest() {
        assert(named("IAFD") == .iafd)
        assert(named("IafdStreaming") == .iafd)
        assert(named("Adult DVD Marketplace") == .marketplace)
        assert(named("adultdvdmarketplace") == .marketplace)
        assert(named("AdultEmpire") == .adultEmpire)
        assert(named("adultdvdempire") == .adultEmpire,
               "adultdvdempire contains 'adultdvd' and must not read as Marketplace")
        assert(named("AdultFilmDatabase") == nil,
               "a site with no scraper flag maps to no site")

        // A product page is recognised; a search or browse page is not — that
        // difference is what enables Use This Page.
        func url(_ s: String) -> URL { URL(string: s)! }
        assert(matching(url("https://www.adultdvdempire.com/1392237/x.html")) == .adultEmpire)
        assert(matching(url("https://www.adultdvdempire.com/dvd/search?q=x")) == nil)
        assert(matching(url("https://www.adultdvdmarketplace.com/dvd_view_30743.html")) == .marketplace)
        assert(matching(url("https://www.adultdvdmarketplace.com/dvd_search.php")) == nil)
        assert(matching(url("https://www.iafd.com/title.rme/id=abc")) == .iafd)
        assert(matching(url("https://example.com/1/x.html")) == nil)
    }
}
#endif

enum MetadataBrowserError: LocalizedError {
    case emptyPage
    case unsupportedPage
    case scraperMissing

    var errorDescription: String? {
        switch self {
        case .emptyPage: "The page returned no HTML."
        case .unsupportedPage: "Navigate to a DVD's page on IAFD or Adult DVD Marketplace first."
        case .scraperMissing: "metadata-scraper.py not found in organize-dvd-collection/scripts."
        }
    }
}

private struct WebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
