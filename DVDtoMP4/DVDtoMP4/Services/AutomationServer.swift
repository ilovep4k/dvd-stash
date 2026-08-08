import Foundation
import Network

// Headless automation endpoint for driving the app without the mouse: a tiny
// localhost HTTP server that calls the same ConversionViewModel methods the
// buttons do. OFF by default — it only starts when the app is launched with
// DVDTOMP4_AUTOMATION_PORT set, binds 127.0.0.1 only, and speaks plain JSON.
//
//   DVDTOMP4_AUTOMATION_PORT=8973 .../DVDtoMP4.app/Contents/MacOS/DVDtoMP4 &
//   curl localhost:8973/state
//   curl -X POST localhost:8973/scan -d '{"project":"Sample Movie 9"}'
//   curl -X POST localhost:8973/chapters -d '{"project":"Sample Movie 9"}'
//   curl -X POST localhost:8973/chapter-rip \
//        -d '{"project":"Sample Movie 9","title":2,"boundaries":[5],"performer":"Jane"}'
//   curl -X POST localhost:8973/full-rip -d '{"project":"…","title":2}'
//   curl -X POST localhost:8973/organize -d '{"path":"/path/to/library/Project"}'
//   curl -X POST localhost:8973/import-metadata \
//        -d '{"project":"…","html":"/tmp/page.html","site":"marketplace"}'
//   curl localhost:8973/log
final class AutomationServer: @unchecked Sendable {
    static let shared = AutomationServer()
    private var listener: NWListener?
    private var viewModel: ConversionViewModel?

    func start(port: UInt16, viewModel: ConversionViewModel) {
        guard listener == nil else { return }
        self.viewModel = viewModel
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                self?.serve(connection)
            }
            listener.start(queue: .global(qos: .utility))
            self.listener = listener
            Task { @MainActor in
                viewModel.log("Automation endpoint listening on 127.0.0.1:\(port)")
            }
        } catch {
            Task { @MainActor in
                viewModel.log("Automation endpoint failed to start: \(error.localizedDescription)", level: .error)
            }
        }
    }

    // MARK: - HTTP plumbing (deliberately dumb: one request per connection)

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .utility))
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }

            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete { connection.cancel() } else { self.receiveRequest(connection, buffer: buffer) }
                return
            }
            let headerText = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
            let contentLength = headerText
                .split(separator: "\r\n")
                .first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            let bodySoFar = buffer[headerEnd.upperBound...]
            guard bodySoFar.count >= contentLength else {
                self.receiveRequest(connection, buffer: buffer)
                return
            }

            let requestLine = headerText.split(separator: "\r\n").first.map(String.init) ?? ""
            let parts = requestLine.split(separator: " ")
            let method = parts.count > 0 ? String(parts[0]) : ""
            let path = parts.count > 1 ? String(parts[1]) : "/"
            let body = Data(bodySoFar.prefix(contentLength))

            Task {
                let (status, payload) = await self.route(method: method, path: path, body: body)
                let json = (try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
                var response = Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(json.count)\r\nConnection: close\r\n\r\n".utf8)
                response.append(json)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    // MARK: - Routes

    private func route(method: String, path: String, body: Data) async -> (String, [String: Any]) {
        guard let vm = viewModel else { return ("500 Internal Server Error", ["error": "no view model"]) }
        let args = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]

        switch (method, path.split(separator: "?").first.map(String.init) ?? path) {
        case ("GET", "/state"):
            return ("200 OK", await state(vm))

        case ("POST", "/reload"):
            // {"force": true} = the sidebar's rescan button: skip the cache and
            // re-read every folder. Scanner changes can't be tested without it.
            let force = args["force"] as? Bool ?? false
            let root = await MainActor.run { () -> String in
                vm.loadLibrary(forceRescan: force)
                return AppSettings.shared.libraryRoot?.path ?? ""
            }
            return ("200 OK", ["ok": true, "libraryRoot": root, "forced": force])

        // Drives the real sidebar search: sets viewModel.librarySearch (the
        // same property the search field is bound to) and reports what the
        // library filter matches. Lets the search be regression-tested
        // headlessly instead of by hand.
        case ("POST", "/search"):
            let query = (args["q"] as? String) ?? ""
            let titles = await MainActor.run { () -> [String] in
                vm.librarySearch = query
                let terms = query.lowercased().split(separator: " ").map(String.init)
                guard !terms.isEmpty else { return vm.projects.map(\.title) }
                return vm.projects.filter { p in terms.allSatisfy { p.matches(term: $0) } }.map(\.title)
            }
            return ("200 OK", ["query": query, "count": titles.count, "titles": Array(titles.prefix(10))])

        case ("GET", "/log"):
            let lines = await MainActor.run { vm.logEntries.suffix(100).map { $0.message } }
            return ("200 OK", ["log": Array(lines)])

        case ("POST", "/scan"):
            guard let project = await findProject(vm, args) else { return ("404 Not Found", ["error": "project not found"]) }
            await MainActor.run { vm.scanSource(of: project) }
            return ("200 OK", ["ok": true, "project": project.title])

        // Every title's Feature/Extra/Junk, and the Role menu on each row.
        // {"role": "junk"} sets one by hand; omitting it goes back to the
        // app's own suggestion.
        case ("POST", "/roles"):
            guard let project = await findProject(vm, args) else { return ("404 Not Found", ["error": "project not found"]) }
            return await MainActor.run {
                // What viewing the project in the app does.
                vm.adoptStoredScans(project)
                if let index = args["title"] as? Int {
                    vm.setTitleRole((args["role"] as? String).flatMap(TitleRole.init(rawValue:)),
                                    title: index, of: project)
                }
                guard let scan = project.scan else {
                    return ("409 Conflict", ["error": "project not scanned — POST /scan first"])
                }
                let roles = scan.effectiveRoles
                let titles: [[String: Any]] = scan.titles.map {
                    ["index": $0.index, "duration": $0.duration, "chapters": $0.chapters.count,
                     "role": roles[$0.index]?.role.rawValue ?? "?",
                     "reason": roles[$0.index]?.reason ?? "",
                     "byHand": roles[$0.index]?.userSet ?? false]
                }
                return ("200 OK", ["project": project.title, "titles": titles,
                                   "ripworthy": scan.ripworthyTitles.map(\.index)])
            }

        // What the bell says: open conditions across the whole library.
        case ("GET", "/notices"):
            return await MainActor.run {
                let notices = vm.notices
                var byKind: [String: [String]] = [:]
                for notice in notices {
                    byKind[notice.kind.rawValue, default: []].append(notice.projectTitle)
                }
                return ("200 OK", ["count": notices.count,
                                   "byKind": byKind.mapValues { ["count": $0.count,
                                                                 "sample": Array($0.prefix(5))] },
                                   "recent": NoticeBuilder.recent(vm.projects, limit: 8).map(\.title)])
            }

        // One scene's record: what it is, and whether it's a favourite.
        // {"file": "…​.mkv"} names it; "favourite"/"kind" set it.
        case ("POST", "/scene"):
            guard let project = await findProject(vm, args) else { return ("404 Not Found", ["error": "project not found"]) }
            return await MainActor.run {
                let name = args["file"] as? String
                guard let file = project.sceneFiles.first(where: { $0.lastPathComponent == name })
                        ?? (name == nil ? project.sceneFiles.first : nil) else {
                    return ("404 Not Found", ["error": "no such scene",
                                              "scenes": project.sceneFiles.map(\.lastPathComponent)])
                }
                var record = SceneStore.record(project: project.folderURL, file: file)
                var changed = false
                if let favourite = args["favourite"] as? Bool { record.favourite = favourite; changed = true }
                if let kind = (args["kind"] as? String).flatMap(SceneKind.init(rawValue:)) {
                    record.kind = kind
                    record.kindByHand = true
                    changed = true
                }
                if changed { SceneStore.save(record, project: project.folderURL) }
                return ("200 OK", ["project": project.title, "file": record.file,
                                   "kind": record.kind.rawValue, "kindByHand": record.kindByHand,
                                   "favourite": record.favourite, "note": record.note,
                                   "proposed": SceneKind.propose(filename: record.file).rawValue])
            }

        // Read the disc once into a Master per non-Junk title.
        case ("POST", "/rip-masters"):
            guard let project = await findProject(vm, args) else { return ("404 Not Found", ["error": "project not found"]) }
            return await MainActor.run {
                vm.adoptStoredScans(project)
                vm.ripMasters(of: project)
                return ("200 OK", ["ok": true, "project": project.title,
                                   "masters": MasterStore.all(
                                       sourceURL: project.source?.url ?? project.folderURL,
                                       project: project.folderURL).map(\.lastPathComponent)])
            }

        // Runs the field-cadence probe (or backfills a cached one into
        // metadata.md) — the DVD page does this on view, which headless
        // testing can't reach.
        case ("POST", "/cadence"):
            guard let project = await findProject(vm, args) else { return ("404 Not Found", ["error": "project not found"]) }
            await MainActor.run { vm.verifyFieldCadence(for: project) }
            try? await Task.sleep(for: .seconds(args["wait"] as? Int ?? 20))
            return await MainActor.run {
                ("200 OK", ["ok": true,
                            "cadence": project.fieldCadence ?? "",
                            "detail": project.fieldCadenceDetail ?? ""])
            }

        // Queues MP4 encodes for a project's masters, same call the Scenes
        // section makes. Returns immediately — encodes are long, so poll /state.
        case ("POST", "/encode-mp4"):
            guard let project = await findProject(vm, args) else { return ("404 Not Found", ["error": "project not found"]) }
            let dir = project.masterFolder
            let waiting = MP4EncodeService.pending(in: dir, finished: project.scenesFolder)
                .map(\.lastPathComponent)
            await MainActor.run { vm.encodeToMP4(project) }
            return await MainActor.run {
                ("200 OK", ["ok": true, "folder": dir.path, "queued": waiting,
                            "jobs": vm.jobs.filter { $0.status != .completed }.count])
            }

        // What needs a person: every project whose automatic metadata pass
        // came back short, and why.
        case ("GET", "/metadata-issues"):
            return await MainActor.run {
                let issues = vm.metadataIssues.map { ["folder": $0.key.lastPathComponent, "why": $0.value] }
                return ("200 OK", ["count": issues.count, "issues": issues])
            }

        case ("POST", "/chapters"):
            guard let project = await findProject(vm, args) else { return ("404 Not Found", ["error": "project not found"]) }
            return ("200 OK", await chapters(of: project))

        // Drives the Detect Scenes tile and reports whether the window is
        // still open afterwards — "it detects then closes" needs an observer.
        case ("POST", "/detect-scenes"):
            guard let project = await findProject(vm, args) else { return ("404 Not Found", ["error": "project not found"]) }
            await MainActor.run { vm.detectScenesAndOpen(project) }
            try? await Task.sleep(for: .seconds(args["wait"] as? Int ?? 12))
            return await MainActor.run {
                let session = vm.activeChapterSession
                return ("200 OK", ["ok": true,
                                   "open": session != nil,
                                   "title": session?.title.index ?? -1,
                                   "starts": session?.sceneStarts.sorted() ?? [],
                                   "groups": session?.groups.count ?? 0])
            }

        case ("POST", "/chapter-rip"):
            return await chapterRip(vm, args, fullTitle: false)

        case ("POST", "/full-rip"):
            return await chapterRip(vm, args, fullTitle: true)

        // Bin the scene cuts so boundaries can be redone. The whole-title
        // master stays, so the re-cut never touches the disc.
        case ("POST", "/undo-rip"):
            guard let project = await findProject(vm, args) else {
                return ("404 Not Found", ["error": "project not found"])
            }
            return await MainActor.run {
                let names = project.masterScenes.map(\.lastPathComponent)
                guard !names.isEmpty else {
                    return ("409 Conflict", ["error": "no scene MKVs to undo"])
                }
                vm.undoChapterRip(project)
                return ("200 OK", ["ok": true, "project": project.title, "binned": names])
            }

        case ("POST", "/organize"):
            // {"full": true} runs the whole button — layout, scan, metadata,
            // detect — instead of just the layout script.
            if args["full"] as? Bool == true, let project = await findProject(vm, args) {
                await MainActor.run { vm.runFullOrganize(project) }
                return ("200 OK", ["ok": true, "project": project.title, "full": true])
            }
            guard let path = args["path"] as? String else { return ("400 Bad Request", ["error": "path or project required"]) }
            await MainActor.run { vm.organizeFolder(URL(fileURLWithPath: path)) }
            return ("200 OK", ["ok": true])

        // Drive the metadata browser exactly as the sheet does and report
        // where it ended up — the only way to test "the IAFD search doesn't
        // behave like the Marketplace one" without watching a window.
        case ("POST", "/metadata-search"):
            guard let title = args["title"] as? String else {
                return ("400 Bad Request", ["error": "title required"])
            }
            let requested = args["site"] as? String
            let seconds = (args["wait"] as? Double) ?? 20
            let report = await MainActor.run { () -> MetadataBrowserController in
                let controller = MetadataBrowserController()
                // Named site if the caller asked for one, else the credits
                // source — the registry decides what those are.
                let site = requested.flatMap { MetadataSite.named($0) }
                    ?? MetadataSite.all.first(where: \.isCredits)
                    ?? MetadataSite.all.first
                if let site { controller.search(site, title: title) }
                return controller
            }
            try? await Task.sleep(for: .seconds(seconds))
            // Probe the LIVE dom — the results table is JS-rendered, so what
            // the controller can see is the whole question.
            let probe: String = await withCheckedContinuation { continuation in
                Task { @MainActor in
                    report.webView.evaluateJavaScript("""
                    (() => {
                      const links = document.querySelectorAll('a[href*="title.rme"]').length;
                      const rows = document.querySelectorAll('#titleresult tbody tr').length;
                      const frames = window.frames.length;
                      const html = document.documentElement.outerHTML;
                      return `links=${links} rows=${rows} chars=${html.length} :: ` + html.replace(/\\s+/g, " ").slice(0, 400);
                    })()
                    """) { value, error in
                        continuation.resume(returning: (value as? String) ?? "probe failed: \(error?.localizedDescription ?? "?")")
                    }
                }
            }
            return await MainActor.run {
                ("200 OK", ["url": report.webView.url?.absoluteString ?? "",
                            "status": report.statusText,
                            "onProductPage": report.onProductPage,
                            "dom": probe,
                            "site": report.currentSite?.displayName ?? "none"])
            }

        // What does a page actually look like to the app's browser? Reports
        // the <title>, size and whether Cloudflare is challenging — the only
        // honest way to debug "the site won't show" without a screenshot.
        case ("POST", "/fetch-url"):
            guard let urlString = args["url"] as? String, let url = URL(string: urlString) else {
                return ("400 Bad Request", ["error": "url required"])
            }
            do {
                let html = try await BrowserSession.shared.fetchHTML(from: url)
                let title = html.range(of: "<title>").flatMap { start in
                    html.range(of: "</title>").map { String(html[start.upperBound..<$0.lowerBound]) }
                } ?? ""
                // "save": write the page out — how scraper fixtures get
                // captured for a definition's selectors.
                var saved = ""
                if let path = args["save"] as? String {
                    try? html.write(toFile: path, atomically: true, encoding: .utf8)
                    saved = path
                }
                return ("200 OK", ["ok": true, "bytes": html.utf8.count,
                                   "title": title.trimmingCharacters(in: .whitespacesAndNewlines),
                                   "challenge": BrowserSession.looksLikeChallenge(html),
                                   "saved": saved])
            } catch {
                return ("200 OK", ["ok": false, "error": error.localizedDescription])
            }

        // Fetch + parse one IAFD movie page for a project — the path that
        // runs the scrapers/ definitions, so it can be regression-tested
        // headlessly against real pages.
        // The real IAFD search, through the real transport — the only way to
        // tell a parser fix from a hopeful one.
        case ("POST", "/credits-search"), ("POST", "/iafd-search"):
            guard let title = args["title"] as? String else {
                return ("400 Bad Request", ["error": "title required"])
            }
            do {
                let hits = try await MetadataFetcher().search(title: title)
                return ("200 OK", ["query": title,
                                   "sent": ScraperEngine.shared.creditsDefinition.flatMap { ScraperEngine.searchURL(for: title, definition: $0)?.absoluteString } ?? "",
                                   "count": hits.count,
                                   "results": hits.prefix(10).map {
                                       ["title": $0.title, "year": $0.year ?? 0, "url": $0.url]
                                   }])
            } catch {
                return ("200 OK", ["query": title, "error": error.localizedDescription])
            }

        case ("POST", "/credits-import"), ("POST", "/iafd-import"):
            guard let project = await findProject(vm, args),
                  let urlString = args["url"] as? String else {
                return ("400 Bad Request", ["error": "project + url required"])
            }
            do {
                try await vm.importCredits(fromMovieURL: urlString, for: project)
                return ("200 OK", ["ok": true, "project": project.title])
            } catch {
                // alreadyHasCredits and friends are useful answers, not crashes.
                return ("200 OK", ["ok": false, "project": project.title,
                                   "error": error.localizedDescription])
            }

        case ("POST", "/import-metadata"):
            guard let project = await findProject(vm, args),
                  let html = args["html"] as? String else {
                return ("400 Bad Request", ["error": "project + html required"])
            }
            // "site" is accepted for compatibility and ignored — the page
            // itself says which definition claims it.
            await vm.importMetadataFile(URL(fileURLWithPath: html), project: project)
            return ("200 OK", ["ok": true])

        default:
            return ("404 Not Found", ["error": "unknown route", "method": method, "path": path])
        }
    }

    private func state(_ vm: ConversionViewModel) async -> [String: Any] {
        await MainActor.run {
            let projects: [[String: Any]] = vm.projects.map { p in
                [
                    "title": p.title,
                    "displayName": p.displayName,
                    "folder": p.folderURL.path,
                    "source": p.source.map { "\($0.kind)" } ?? "none",
                    "scanned": p.scan != nil,
                    "scanning": p.isScanning,
                    "scanError": p.scanError ?? "",
                    "sceneFiles": p.sceneFiles.map(\.lastPathComponent),
                    "hasMetadata": p.metadataMD != nil,
                    "organized": p.isOrganized,
                    "collection": p.collection ?? "",
                ]
            }
            let jobs: [[String: Any]] = vm.jobs.map { j in
                [
                    "label": j.displayName,
                    "status": j.status.rawValue,
                    "stage": j.currentStage.rawValue,
                    "progress": Int(j.progress * 100),
                    "message": j.currentMessage ?? "",
                    "error": j.errorMessage ?? "",
                    "outputs": j.rippedOutputs.map(\.lastPathComponent),
                ]
            }
            return ["projects": projects, "jobs": jobs, "processing": vm.isProcessing]
        }
    }

    private func chapters(of project: DVDProject) async -> [String: Any] {
        await MainActor.run {
            guard let scan = project.scan else {
                return ["scanned": false, "scanning": project.isScanning, "error": project.scanError ?? ""]
            }
            let titles: [[String: Any]] = scan.titles.map { t in
                [
                    "index": t.index,
                    "duration": Int(t.duration),
                    "isMain": t.index == scan.mainFeature,
                    "chapters": t.chapters.map { ["index": $0.index, "duration": Int($0.duration), "name": $0.name ?? ""] },
                    "suggestedBoundaries": ChapterRipSession.suggestedBoundaries(for: t.chapters).sorted(),
                ]
            }
            return ["scanned": true, "titles": titles]
        }
    }

    private func findProject(_ vm: ConversionViewModel, _ args: [String: Any]) async -> DVDProject? {
        guard let name = args["project"] as? String else { return nil }
        return await MainActor.run {
            vm.projects.first { $0.folderURL.lastPathComponent == name }
                ?? vm.projects.first { $0.title.localizedCaseInsensitiveContains(name) }
                ?? vm.projects.flatMap(\.discs).first { $0.title.localizedCaseInsensitiveContains(name) }
        }
    }

    private func chapterRip(_ vm: ConversionViewModel, _ args: [String: Any], fullTitle: Bool) async -> (String, [String: Any]) {
        guard let project = await findProject(vm, args) else { return ("404 Not Found", ["error": "project not found"]) }
        return await MainActor.run {
            guard let scan = project.scan else { return ("409 Conflict", ["error": "project not scanned — POST /scan first"]) }
            let titleIndex = args["title"] as? Int ?? scan.mainFeature
            guard let title = scan.titles.first(where: { $0.index == titleIndex }) else {
                return ("404 Not Found", ["error": "title \(titleIndex) not in scan"])
            }
            let session = ChapterRipSession(project: project, title: title)
            // Boundaries exactly as given — the picker doesn't force chapter 1
            // either (chapters before the first start are intros, left out),
            // so forcing it here would test a flow that doesn't exist.
            if let boundaries = args["boundaries"] as? [Int] {
                session.sceneStarts = Set(boundaries)
            }
            if let ignore = args["ignoreFrom"] as? Int {
                session.ignoreFrom = ignore
            }
            if let performer = args["performer"] as? String {
                for group in session.groups {
                    session.performersByStart[group.range.lowerBound] = [performer]
                }
            }
            let groups = session.groups.map { "Scene \($0.sceneNumber): ch \($0.range.lowerBound)–\($0.range.upperBound)" }
            if fullTitle {
                vm.startFullTitleRip(session)
            } else {
                vm.enqueueExport(session)
                vm.startExportQueue()
            }
            if !vm.isProcessing { vm.processQueue() }
            return ("200 OK", ["ok": true, "title": titleIndex, "groups": groups])
        }
    }
}
