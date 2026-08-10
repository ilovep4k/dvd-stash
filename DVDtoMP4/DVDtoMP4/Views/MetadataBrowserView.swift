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
                ForEach(MetadataSite.all, id: \.self) { site in
                    Button("Search \(site.displayName)") {
                        serviceChosen = true
                        controller.search(site, title: effectiveQuery)
                    }
                }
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
        // MetadataSite.named is the same rule the chooser and the importer
        // use, so "which site is this" is answered in one place.
        guard let site = MetadataSite.named(service) else {
            // Nothing to open: fall back to letting them choose rather than
            // showing a blank web view.
            serviceChosen = false
            return
        }
        controller.search(site, title: effectiveQuery)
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
            if MetadataSite.all.isEmpty {
                // The safety net under every other empty state: the product
                // ships with no scrapers, and this is the button the user
                // actually pressed — so the fix lives right here, not three
                // panes away in Settings.
                VStack(alignment: .leading, spacing: 8) {
                    Label("No metadata plugins installed", systemImage: "puzzlepiece.extension")
                        .font(.headline)
                    Text("Metadata comes from scraper plugins, and none are installed. "
                         + "Point at your plugins repo and install the sources you want.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    PluginManagerView(compact: true)
                }
                .frame(maxWidth: 420)
            }
            VStack(alignment: .leading, spacing: 12) {
                ForEach(MetadataSite.all, id: \.self) { site in
                    serviceButton(
                        site.displayName,
                        icon: site.icon,
                        prominent: site.isProminent,
                        ok: hasDelivered(site),
                        okNote: note(for: site, delivered: true),
                        missingNote: note(for: site, delivered: false)
                    ) {
                        serviceChosen = true
                        controller.search(site, title: effectiveQuery)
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
    private func hasDelivered(_ site: MetadataSite) -> Bool {
        let contributed = ProjectMetadataService.hasContribution(
            from: site.displayName, projectFolder: project.folderURL)
        guard site.isCredits else { return contributed }
        return contributed && ProjectMetadataService.hasSceneBreakdown(projectFolder: project.folderURL)
    }

    private func note(for site: MetadataSite, delivered: Bool) -> String {
        if site.isCredits {
            // The bar is higher for the credits source: rip names are built
            // from the breakdown, so "matched but no scenes" is unfinished.
            if delivered { return "Scene breakdown imported" }
            return ProjectMetadataService.hasContribution(from: site.displayName,
                                                          projectFolder: project.folderURL)
                ? "Matched, but no scene breakdown — rip names need it"
                : "No match yet — rip names come from this"
        }
        if delivered { return "Imported" }
        let cost = site.definition.missingNote ?? "nothing imported from here yet"
        return "Nothing yet — \(cost)"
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
    /// Which site that search ran against — its definition carries the
    /// result selector and product-page shape.
    private var exactMatchSite: MetadataSite?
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

    /// Search one site, all behavior from its definition: the search URL a
    /// visible browser uses, and the gate endpoint requested FIRST so the
    /// session carries the age-gate cookie before the real search loads.
    /// Sites without a gate load the search directly.
    func search(_ site: MetadataSite, title: String) {
        let definition = site.definition
        let template = definition.browser?.searchURL
            ?? definition.search?.url ?? definition.searchURL
        guard let template else {
            // A definition that cannot search still opens its own front page
            // rather than silently doing nothing.
            if let landing = definition.landingURL.flatMap(URL.init(string:)) {
                statusText = "\(site.displayName): browse to the DVD's page, then Use This Page"
                webView.load(URLRequest(url: landing))
            }
            return
        }
        // The SAME transform+encode the background fetcher uses, so a comma or
        // ampersand title doesn't silently return zero results on the path a
        // user actually clicks. A definition with no queryTransforms just gets
        // the percent-encoding, as before.
        let query = ScraperEngine.transformedQuery(for: title, definition: definition)
        guard let url = URL(string: template.replacingOccurrences(of: "{query}", with: query))
        else { return }
        exactMatchTitle = title
        exactMatchSite = site
        statusText = "\(site.displayName) — search or click through, then Use This Page"
        if let gate = definition.browser?.gateURL.flatMap(URL.init(string:)) {
            pendingAfterGate = url
            load(gate.absoluteString)
        } else {
            load(url.absoluteString)
        }
    }

    private func showToast(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(for: .seconds(3))
            if toast == message { toast = nil }
        }
    }



    /// Open the results row matching `wanted`. Some sites render results
    /// AFTER the load event (DataTables fills the table late), so querying
    /// once at didFinish always found an empty page and gave up — it retries
    /// for a while instead, and stops early if the user browses elsewhere.
    /// The selector is the definition's; the product-path regex keeps browse
    /// links out of the candidates. Punctuation is dropped entirely, which
    /// is what makes "The Lantern #17" and "The Lantern 17" the same disc —
    /// and an unnumbered first release equals its "1", while explicit
    /// numbers must match exactly.
    private func openExactMatch(_ wanted: String, attempt: Int = 0) {
        guard let site = exactMatchSite else { return }
        let selector = site.definition.browser?.resultLinkSelector ?? "a[href]"
        // A malformed productPath would throw inside the injected `new RegExp`,
        // making evaluateJavaScript return nil — indistinguishable from "not
        // rendered yet", so the match would silently retry for ~30s and give
        // up. Validate here and drop a bad pattern to no-filter (with one log)
        // rather than shipping a throwing regex into the page.
        var productPath = site.definition.browser?.productPath ?? ""
        if !productPath.isEmpty,
           (try? NSRegularExpression(pattern: productPath)) == nil {
            showToast("\(site.displayName): its productPath filter is an invalid regex — ignoring it")
            productPath = ""
        }
        let script = """
        (() => {
          const wanted = \(String(reflecting: wanted));
          const productPath = \(String(reflecting: productPath));
          const normalize = v => v.toLowerCase().replace(/[^a-z0-9]/g, '');
          const w = normalize(wanted);
          const rows = [...document.querySelectorAll(\(String(reflecting: selector)))]
            .filter(a => !productPath
                         || new RegExp(productPath, 'i').test(new URL(a.getAttribute('href'), document.baseURI).pathname));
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
                self.statusText = "Exact match, opening…"
                // Whether landing there IMPORTS is onExactMatch's decision —
                // nil when the user is browsing with auto-match off.
                self.autoIngestOnProduct = true
                self.webView.load(URLRequest(url: movie))
            } else if attempt < 40 {
                // Slow sites render results after the load event; six
                // seconds of retries expired long before the rows existed.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(750))
                    self.openExactMatch(wanted, attempt: attempt + 1)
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
        // Fallback: if a gate reappears mid-browse, click through it — the
        // gate URL and its click selector are the definition's to know.
        if let url = webView.url,
           let definition = ScraperEngine.shared.definition(for: url),
           let selector = definition.browser?.gateClickSelector,
           let gatePath = definition.browser?.gateURL.flatMap(URL.init(string:))?.path,
           url.path == gatePath, url.query?.contains("action=") != true {
            webView.evaluateJavaScript(
                "document.querySelector('\(selector.replacingOccurrences(of: "'", with: "\\'"))')?.click()",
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
        // Results page while an exact-match search is pending → look for the
        // one result whose title matches exactly (normalized) and open it.
        // One rule for every site; the selector and the product-page shape
        // come from the definition that ran the search.
        if let wanted = exactMatchTitle, exactMatchSite != nil {
            exactMatchTitle = nil
            openExactMatch(wanted)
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

/// One importable metadata source: a scraper definition, seen the way the
/// browser and the chooser need to see it. A struct over the REGISTRY, never
/// an enum — an enum here is a list of sites compiled into an app whose
/// whole point is that sites are data.
struct MetadataSite: Hashable {
    let definition: ScraperDefinition

    var displayName: String { definition.name }
    var icon: String { definition.icon ?? "globe" }
    var summary: String { definition.summary ?? "" }
    /// The credits source: its movie page yields the scene breakdown that
    /// rip names are built from.
    var isCredits: Bool { definition.movie?.scenes != nil }
    /// The chooser's visually-led button: the release-facts leader (lowest
    /// priority number that isn't the credits source).
    var isProminent: Bool {
        !isCredits && definition.priority != nil
            && definition.priority == Self.all.compactMap({ $0.isCredits ? nil : $0.definition.priority }).min()
    }

    static func == (a: Self, b: Self) -> Bool { a.definition.name == b.definition.name }
    func hash(into hasher: inout Hasher) { hasher.combine(definition.name) }

    /// Every importable source, in the order the chooser offers them: the
    /// credits site leads (rip names come from it), then the facts sites
    /// descending the merge order so the richest source sits nearest the
    /// prominent button.
    static var all: [MetadataSite] {
        ScraperEngine.shared.definitions()
            .filter { $0.movie != nil }
            .map(MetadataSite.init(definition:))
            .sorted {
                ($0.isCredits ? 0 : 1, -($0.definition.priority ?? 0), $0.displayName)
                    < ($1.isCredits ? 0 : 1, -($1.definition.priority ?? 0), $1.displayName)
            }
    }

    /// The site this page belongs to, or nil if nothing here can import it.
    /// ONE list — the same registry the importer reads — so a definition
    /// that loads is a definition whose pages "Use This Page" accepts.
    static func matching(_ url: URL) -> MetadataSite? {
        matching(url, among: ScraperEngine.shared.definitions())
    }

    static func matching(_ url: URL, among definitions: [ScraperDefinition]) -> MetadataSite? {
        guard let host = url.host?.lowercased() else { return nil }
        return definitions.first {
            $0.movie != nil
                && $0.hosts.contains { host == $0 || host.hasSuffix("." + $0) }
                && $0.isProductPage(url)
        }.map(MetadataSite.init(definition:))
    }

    /// Named by a scraper definition, loosely — a definition family
    /// ("IAFD", "IafdStreaming") has to land somewhere sensible. Longest
    /// normalized overlap wins, so a name containing another name's whole
    /// text cannot be stolen by the shorter one.
    static func named(_ service: String) -> MetadataSite? {
        named(service, among: ScraperEngine.shared.definitions())
    }

    static func named(_ service: String, among definitions: [ScraperDefinition]) -> MetadataSite? {
        func norm(_ value: String) -> String {
            value.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let wanted = norm(service)
        guard !wanted.isEmpty else { return nil }
        let importable = definitions.filter { $0.movie != nil }
        // An exact name wins outright: "IAFD" must resolve to "IAFD" even when
        // "IAFDStreaming" is also installed. Only when nothing matches exactly
        // do we fall back to the loose substring family match (longest wins).
        if let exact = importable.first(where: { norm($0.name) == wanted }) {
            return MetadataSite(definition: exact)
        }
        return importable
            .filter { wanted.contains(norm($0.name)) || norm($0.name).contains(wanted) }
            .max { norm($0.name).count < norm($1.name).count }
            .map(MetadataSite.init(definition:))
    }
}

#if DEBUG
extension MetadataSite {
    /// The routing rules are subtle enough to break silently, so they are
    /// pinned against SYNTHETIC definitions: one name containing another
    /// whole name, and product-page shapes per site. Relationships, never
    /// display strings.
    static func routingSelfTest() {
        func def(_ json: String) -> ScraperDefinition {
            try! JSONDecoder().decode(ScraperDefinition.self, from: Data(json.utf8))
        }
        let credits = def(#"""
        { "name": "SampleDB", "hosts": ["sampledb.test"], "priority": 30,
          "movie": { "scenes": { "rows": "//tr", "number": "./td[1]", "performers": "./td[2]" } },
          "browser": { "productPath": "title" } }
        """#)
        let shop = def(#"""
        { "name": "Sample DVD Shop", "hosts": ["sampledvdshop.test"], "priority": 20,
          "movie": { "title": { "xpath": "//h1" } },
          "browser": { "productPath": "dvd_view" } }
        """#)
        let empire = def(#"""
        { "name": "SampleDVDEmpireShop", "hosts": ["sampledvdempireshop.test", "sampleempire.test"], "priority": 10,
          "movie": { "title": { "xpath": "//h1" } },
          "browser": { "productPath": "^/\\d+/" } }
        """#)
        let defs = [shop, empire, credits]

        // Loose naming: a name CONTAINING another whole name must not be
        // stolen by the shorter one — longest overlap wins.
        assert(named("SampleDB", among: defs)?.displayName == "SampleDB")
        assert(named("SampleDBStreaming", among: defs)?.displayName == "SampleDB")
        assert(named("sampledvdshop", among: defs)?.displayName == "Sample DVD Shop")
        assert(named("SampleDVDEmpireShop", among: defs)?.displayName == "SampleDVDEmpireShop",
               "the long name contains the short one and must keep itself")
        assert(named("Nowhere", among: defs) == nil)

        // The reverse: an EXACT short name, while a strict-superstring
        // definition is ALSO installed, must resolve to itself — not lose to
        // the longer family member. This is the "IAFD" vs "IAFDStreaming" case.
        let short = def(#"{ "name": "Snap", "hosts": ["snap.test"], "movie": { "title": { "xpath": "//h1" } } }"#)
        let long = def(#"{ "name": "SnapStreaming", "hosts": ["snapstreaming.test"], "movie": { "title": { "xpath": "//h1" } } }"#)
        assert(named("Snap", among: [long, short])?.displayName == "Snap",
               "an exact name must win over an installed superstring")
        assert(named("SnapStreaming", among: [short, long])?.displayName == "SnapStreaming")

        // A product page is recognised; a search or browse page is not —
        // that difference is what enables Use This Page.
        func url(_ s: String) -> URL { URL(string: s)! }
        assert(matching(url("https://www.sampledvdempireshop.test/1392237/x.html"), among: defs)?.displayName == "SampleDVDEmpireShop")
        assert(matching(url("https://www.sampledvdempireshop.test/dvd/search?q=x"), among: defs) == nil)
        assert(matching(url("https://www.sampledvdshop.test/dvd_view_30743.html"), among: defs)?.displayName == "Sample DVD Shop")
        assert(matching(url("https://www.sampledvdshop.test/dvd_search.php"), among: defs) == nil)
        assert(matching(url("https://www.sampledb.test/title.rme/id=abc"), among: defs)?.displayName == "SampleDB")
        assert(matching(url("https://example.com/1/x.html"), among: defs) == nil)

        // The chooser derives everything: credits first, richest facts
        // source prominent — from priorities, never from names.
        let sites = defs.filter { $0.movie != nil }.map(MetadataSite.init(definition:))
        assert(sites.first(where: \.isCredits)?.displayName == "SampleDB")
    }
}
#endif

enum MetadataBrowserError: LocalizedError {
    case emptyPage

    var errorDescription: String? {
        switch self {
        case .emptyPage: "The page returned no HTML."
        }
    }
}

private struct WebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
