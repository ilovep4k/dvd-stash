import Foundation
import Network

// Serves the library to a remote viewer (the iOS app) over the LAN.
//
// DELIBERATELY SEPARATE FROM AutomationServer. That one binds 127.0.0.1, has no
// auth, and exposes /chapter-rip, /organize and /full-rip — putting a
// LAN-reachable endpoint on it would let anything on the network start a rip or
// rewrite a folder. This service is read-only by construction: it has no route
// that mutates anything, so the worst a bad actor on the LAN can do is read.
//
// Still off by default, still token-gated, because "read" here means the whole
// collection including cover art.
//
// The Mac stays the single source of truth: it has already parsed metadata.md,
// resolved the five disc layouts and picked the covers, so the phone consumes
// finished answers instead of re-implementing any of it. That is the reason to
// prefer this over the phone speaking SMB directly — one parser, not two that
// can drift.
final class LibraryServer {
    static let shared = LibraryServer()

    private var listener: NWListener?
    private(set) var isRunning = false
    private weak var viewModel: ConversionViewModel?

    /// Shared secret. Every request must carry `?token=` matching it.
    private var token: String { AppSettings.shared.remoteAccessToken }

    // MARK: - Lifecycle

    func start(port: UInt16, viewModel: ConversionViewModel) {
        stop()
        self.viewModel = viewModel
        guard !token.isEmpty else {
            viewModel.log("Remote library: refusing to start without a token", level: .error)
            return
        }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            // No requiredLocalEndpoint: unlike the automation server this must
            // be reachable from the phone, so it listens on every interface.
            let listener = try NWListener(using: params,
                                          on: NWEndpoint.Port(rawValue: port)!)
            listener.newConnectionHandler = { [weak self] conn in
                conn.start(queue: .global(qos: .userInitiated))
                self?.receive(on: conn)
            }
            // start() does NOT throw when the bind fails — the failure arrives
            // here, asynchronously. Without this handler the old code logged
            // "Remote library on port 8971", set isRunning = true, and handed
            // out a link to a listener that had already died. A server that
            // reports success it did not earn is worse than one that fails.
            listener.stateUpdateHandler = { [weak self, weak viewModel] state in
                Task { @MainActor in
                    switch state {
                    case .ready:
                        self?.isRunning = true
                        viewModel?.log("Remote library on port \(port) — "
                                       + Self.lanHints().map { "http://\($0):\(port)" }
                                           .joined(separator: ", "))
                    case .failed(let error):
                        self?.isRunning = false
                        viewModel?.log("Remote library failed to bind port \(port): \(error)",
                                       level: .error)
                    case .waiting(let error):
                        // macOS 15+ holds a listener here until Local Network
                        // access is granted, so this is the state to name
                        // rather than let it look like a hang.
                        self?.isRunning = false
                        viewModel?.log("Remote library waiting on port \(port): \(error) — "
                                       + "check System Settings › Privacy & Security › Local Network",
                                       level: .warning)
                    case .cancelled:
                        self?.isRunning = false
                    default:
                        break
                    }
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
            self.listener = listener
            viewModel.log("Remote library starting on port \(port)…")
        } catch {
            viewModel.log("Remote library failed to start: \(error.localizedDescription)", level: .error)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    /// Addresses the phone can actually use, for the Settings hint.
    static func lanHints() -> [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  ptr.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(ptr.pointee.ifa_addr, socklen_t(ptr.pointee.ifa_addr.pointee.sa_len),
                           &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if !ip.hasPrefix("169.254") { out.append(ip) }
            }
        }
        return out
    }

    // MARK: - Request handling

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, _ in
            guard let self, let data, !data.isEmpty else {
                if done { conn.cancel() }
                return
            }
            let request = String(decoding: data, as: UTF8.self)
            self.route(request, on: conn)
        }
    }

    private func route(_ request: String, on conn: NWConnection) {
        let firstLine = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" || parts[0] == "POST" else {
            return send(status: "405 Method Not Allowed",
                        body: Data("GET or POST".utf8), type: "text/plain", on: conn)
        }
        let method = String(parts[0])
        let target = String(parts[1])
        let path = target.split(separator: "?").first.map(String.init) ?? target
        #if DEBUG
        _ = Self.selfTest
        #endif
        let query = Self.parseQuery(target)

        // Constant-time-ish comparison: not a timing-attack target on a LAN, but
        // there is no reason to leak the prefix length either.
        let supplied = query["token"] ?? ""
        guard !token.isEmpty, supplied.count == token.count,
              zip(supplied.utf8, token.utf8).reduce(0, { $0 | ($1.0 ^ $1.1) }) == 0 else {
            return send(status: "401 Unauthorized",
                        body: Data("bad token".utf8), type: "text/plain", on: conn)
        }

        // Anything that CHANGES something is POST only, and not for REST
        // tidiness: a GET route fires from any page's <img src> or a stray
        // link, so a drive-by page could start an organize. POST needs a real
        // fetch, which this page issues and a drive-by cannot.
        let controlRoutes = ["/step", "/metadata-search", "/metadata-import",
                             "/queue-clear", "/job-cancel", "/backlog-dismiss",
                             "/boundary", "/auto-scenes", "/rip-scenes",
                             "/scene-favorite", "/performer-favorite", "/title-kind"]
        if controlRoutes.contains(path) {
            guard method == "POST" else {
                return send(status: "405 Method Not Allowed",
                            body: Data("POST only".utf8), type: "text/plain", on: conn)
            }
            guard AppSettings.shared.remoteControlEnabled else {
                return send(status: "403 Forbidden",
                            body: Data("Remote control is off. Turn it on in Settings > Remote Library".utf8),
                            type: "text/plain", on: conn)
            }
            return control(path, query: query, on: conn)
        }

        switch path {
        case "/", "/index.html":
            send(status: "200 OK", body: Data(Self.webPage.utf8),
                 type: "text/html; charset=utf-8", on: conn)
        case "/library":  serveLibrary(on: conn)
        case "/queue":    serveQueue(on: conn)
        case "/titles":   serveTitles(query["key"], on: conn)
        case "/files":    serveFiles(query["key"], sub: query["sub"], on: conn)
        case "/plan":     servePlan(query["key"], on: conn)
        case "/images":   serveImages(query["key"], sub: query["sub"], on: conn)
        case "/notices":  serveNotices(on: conn)
        case "/chapters": serveChapters(query["key"], title: query["title"], on: conn)
        case "/scene-thumb": serveSceneThumb(query["path"], on: conn)
        case "/thumb":    serveThumb(query["key"], title: query["title"],
                                     chapter: query["chapter"], on: conn)
        case "/log":      serveLog(on: conn)
        case "/cover":    serveFile(query["path"], expecting: ["jpg", "jpeg", "png", "webp", "gif"],
                                    request: request, on: conn)
        case "/headshot": serveHeadshot(query["name"], request: request, on: conn)
        case "/favorites": serveFavorites(query["page"], on: conn)
        case "/scene-details": serveSceneDetails(query["path"], on: conn)
        case "/performers": servePerformers(on: conn)
        // Anything a browser can't play natively — the MKV masters, chiefly —
        // converted on the way out rather than encoded early.
        case "/stream":   serveTranscode(query["path"], on: conn)
        case "/video":    serveFile(query["path"], expecting: ["mp4", "m4v", "mov"],
                                    request: request, on: conn)
        default:
            send(status: "404 Not Found", body: Data("no such route".utf8),
                 type: "text/plain", on: conn)
        }
    }

    static func parseQuery(_ target: String) -> [String: String] {
        guard let q = target.split(separator: "?").dropFirst().first else { return [:] }
        var out: [String: String] = [:]
        for pair in q.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            // "+" IS a space. The page builds its queries with
            // URLSearchParams, which encodes a space as "+" (the
            // form-urlencoded rule), and removingPercentEncoding does not undo
            // that. Without this line every project whose name contains a
            // space — which is nearly all of them — arrived as
            // "Blue+Harbour+3", matched nothing, and came back "unknown
            // project". A real "+" in a value reaches us as %2B, so this is
            // safe to do before decoding.
            let value = String(kv[1]).replacingOccurrences(of: "+", with: " ")
            out[String(kv[0])] = value.removingPercentEncoding ?? value
        }
        return out
    }

    #if DEBUG
    /// Pinned to what the page actually sends. URLSearchParams is the client
    /// here, so its encoding is the contract — not whatever a hand-written
    /// curl produces, which is how this went unnoticed.
    static let selfTest: Void = {
        // URLSearchParams({key: "Blue Harbour 3"}) → key=Blue+Harbour+3
        assert(parseQuery("/step?token=t&key=Blue+Harbour+3&step=full")["key"]
               == "Blue Harbour 3")
        // A collection member: URLSearchParams escapes "/" and "," too.
        assert(parseQuery("/step?key=%21+Chapter+House+Collection%2FChapter+House+3")["key"]
               == "! Chapter House Collection/Chapter House 3")
        // A literal plus survives, because it arrives as %2B.
        assert(parseQuery("/step?key=Rock%2BRoll")["key"] == "Rock+Roll")
        // An ampersand in a title can't split the query — it arrives as %26.
        assert(parseQuery("/step?key=Thick+%26+Bramble+25&step=tidy")["key"] == "Thick & Bramble 25")
        assert(parseQuery("/step?key=Thick+%26+Bramble+25&step=tidy")["step"] == "tidy")

        // /files walks a project's folders, so its sub-path is the one place a
        // client's string becomes a filesystem location. It must not escape.
        let root = URL(fileURLWithPath: "/Volumes/DVD/DVDISO/Night Shift 3")
        assert(resolve(sub: "", under: root)?.path == root.path)
        assert(resolve(sub: "Source", under: root)?.path == root.path + "/Source")
        assert(resolve(sub: "Source/MKV", under: root)?.path == root.path + "/Source/MKV")
        // Escapes, in the shapes that actually get tried.
        assert(resolve(sub: "..", under: root) == nil)
        assert(resolve(sub: "../Night Shift 34", under: root) == nil)
        assert(resolve(sub: "Source/../../..", under: root) == nil)
        assert(resolve(sub: "Source/../../etc/passwd", under: root) == nil)
        // "." resolves back to the root, which is inside it — allowed.
        assert(resolve(sub: "Source/..", under: root)?.path == root.path)
        // The trailing-slash trap: a SIBLING whose name merely extends this
        // one's is not inside it, however similar the prefix looks.
        assert(resolve(sub: "../Night Shift 34/Scenes", under: root) == nil)
    }()
    #endif

    // MARK: - Control

    /// Resolve a project the client named. Deliberately a LOOKUP against the
    /// library already in memory, never a path built from the request — so
    /// there is no traversal surface here to get wrong, only a key that either
    /// matches a project the Mac already knows or doesn't.
    private func project(forKey key: String?) -> DVDProject? {
        guard let key, !key.isEmpty else { return nil }
        let all = DispatchQueue.main.sync { viewModel?.projects ?? [] }
        return all.first { Self.relativePath($0.folderURL) == key }
    }

    private func control(_ path: String, query: [String: String], on conn: NWConnection) {
        func json(_ status: String, _ object: [String: Any]) {
            let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            send(status: status, body: body, type: "application/json", on: conn)
        }

        // Queue control needs no project.
        switch path {
        case "/queue-clear":
            DispatchQueue.main.sync { viewModel?.clearQueue() }
            return json("200 OK", ["ok": true])
        case "/backlog-dismiss":
            // Separate button from Clear Queue on purpose: one drops work that
            // hasn't started, the other changes a standing answer about the
            // library. Conflating them would make Clear feel unpredictable.
            let n = DispatchQueue.main.sync { viewModel?.dismissEncodeBacklog() ?? 0 }
            return json("200 OK", ["ok": true, "dismissed": n])
        case "/job-cancel":
            guard let id = query["id"] else { return json("400 Bad Request", ["error": "id required"]) }
            let cancelled = DispatchQueue.main.sync { () -> Bool in
                guard let vm = viewModel,
                      let job = vm.jobs.first(where: { $0.id.uuidString == id }) else { return false }
                // Cancel stops a running job; remove takes a queued one off the
                // list. removeJob already routes to cancel when it's running,
                // so one call covers both and the phone needs one button.
                vm.removeJob(job)
                return true
            }
            return json(cancelled ? "200 OK" : "404 Not Found", ["ok": cancelled])
        default: break
        }

        guard let project = project(forKey: query["key"]) else {
            return json("404 Not Found", ["error": "unknown project"])
        }

        switch path {
        // MARK: Scene Ripper
        //
        // The session is built PER REQUEST rather than held open, because
        // rip-choices.json is the state — the Mac's ripper autosaves on every
        // click, so loading, mutating and saving is the same sequence it
        // performs, just without a window. The knock-on is honest and worth
        // naming: a ripper already open on the Mac won't see a change made
        // from the phone until it reopens, and vice versa. Holding a session
        // per client would trade that for two writers racing the same file,
        // which is worse.
        case "/boundary", "/auto-scenes", "/rip-scenes":
            // Same reason /chapters needs it: these read project.scan, and a
            // disc scanned weeks ago has its titles in Metadata/ rather than
            // in memory. Without this the ripper's own buttons answered "not
            // scanned" about the very title the strip above them had just
            // drawn 42 chapters of.
            adoptStoredScans(project)
            let result = DispatchQueue.main.sync { () -> (Bool, String) in
                guard let vm = viewModel, let scan = project.scan else {
                    return (false, "not scanned")
                }
                let index = query["title"].flatMap(Int.init) ?? scan.mainFeature
                guard let title = scan.titles.first(where: { $0.index == index }) else {
                    return (false, "no title \(index)")
                }
                let session = ChapterRipSession(project: project, title: title)
                // A bare session has no frames, and Auto-Detect reads their
                // BRIGHTNESS — the fade-in model is the whole algorithm. The
                // Mac loads them as a separate step after constructing the
                // session; without the same call here, auto-detect looked at
                // an empty dictionary and reported "no scene starts found —
                // generate frames first" on a title whose 42 frames were all
                // sitting in the cache.
                vm.loadCachedChapterFrames(for: session)
                switch path {
                case "/boundary":
                    guard let chapter = query["chapter"].flatMap(Int.init) else {
                        return (false, "chapter required")
                    }
                    session.toggleBoundary(at: chapter)     // autosaves
                    return (true, "")
                case "/auto-scenes":
                    // The fade-in model, run on the Mac. Returns false when
                    // the frames aren't decoded yet — which is a real answer,
                    // not a failure, so the phone can say so.
                    let found = session.autoDetectScenes()
                    session.saveChoices()
                    return (found, found ? "" : "no scene starts found; generate the chapter frames first")
                default:
                    guard !session.groups.isEmpty else { return (false, "no scenes marked") }
                    vm.enqueueExport(session)
                    vm.startExportQueue()
                    return (true, "")
                }
            }
            return json(result.0 ? "200 OK" : "400 Bad Request",
                        result.0 ? ["ok": true] : ["error": result.1])
        case "/step":
            // The client is a dumb remote: it names one of the Mac's OWN
            // steps and the Mac does the whole thing exactly as the tile does,
            // including everything downstream. Nothing about the work lives
            // here — no chapter logic, no layout rules, no naming — so the two
            // surfaces cannot drift into doing it differently.
            let step = query["step"] ?? "full"
            let started = DispatchQueue.main.sync { () -> Bool in
                guard let vm = viewModel else { return false }
                switch step {
                case "full":       vm.runFullOrganize(project)
                case "tidy":       vm.tidyProject(project)
                case "scan":       vm.scanSource(of: project, force: true)
                case "scenes":     vm.detectScenesAndOpen(project)
                case "encode":     vm.encodeToMP4(project)
                case "rip-all":
                    // Same call the disc row's "Rip All" makes — the whole
                    // disc through the HandBrake pipeline.
                    guard let source = project.source else { return false }
                    vm.addJob(from: source.url)
                case "rip-title":
                    // Whole title, lossless, for scrubbing later — the picker
                    // footer's button. Needs a scanned title to aim at.
                    guard let scan = project.scan else { return false }
                    let index = query["title"].flatMap(Int.init) ?? scan.mainFeature
                    guard let title = scan.titles.first(where: { $0.index == index }) else { return false }
                    vm.startFullTitleRip(ChapterRipSession(project: project, title: title))
                // Every source in order, no browser — the Mac's "Scrape All".
                // Its siblings in that menu aim the Mac's OWN browser window
                // at one site, which is not something a phone can usefully ask
                // for; this is the half of the menu that means anything here.
                case "scrape-all":      vm.scrapeAllMetadata(for: project)
                case "encode-all":       vm.encodeBacklog()
                case "dismiss-encode":   vm.setEncodeDismissed(project, true)
                case "restore-encode":   vm.setEncodeDismissed(project, false)
                case "rename":
                    guard let name = query["name"], !name.isEmpty else { return false }
                    vm.renameProject(project, to: name)
                default:           return false
                }
                return true
            }
            json(started ? "200 OK" : "400 Bad Request",
                 started ? ["ok": true, "project": project.title, "step": step]
                         : ["error": "unknown step \(step)"])

        case "/metadata-search":
            // The MAC does the searching, with the persistent browser session
            // that actually gets past the challenge. The phone only shows the
            // candidates and says which one — mirroring the real site onto a
            // phone isn't possible (X-Frame-Options, and the challenge would
            // have to be solved there too).
            let title = query["q"]?.isEmpty == false ? query["q"]! : project.title
            Task {
                do {
                    let results = try await MetadataFetcher().search(title: title)
                    json("200 OK", ["query": title, "results": results.map {
                        ["title": $0.title, "year": $0.year ?? 0, "url": $0.url]
                    }])
                } catch {
                    json("502 Bad Gateway", ["error": error.localizedDescription])
                }
            }

        case "/metadata-import":
            guard let url = query["url"], !url.isEmpty else {
                return json("400 Bad Request", ["error": "url required"])
            }
            Task {
                do {
                    try await viewModel?.importCredits(fromMovieURL: url, for: project)
                    json("200 OK", ["ok": true])
                } catch {
                    json("502 Bad Gateway", ["error": error.localizedDescription])
                }
            }

        case "/scene-favorite":
            guard let pathStr = query["path"] else {
                return json("400 Bad Request", ["error": "path required"])
            }
            guard let value = query["on"], (value == "true" || value == "false") else {
                return json("400 Bad Request", ["error": "on required (true/false)"])
            }
            let on = value == "true"
            DispatchQueue.main.sync { () -> Void in
                guard let url = Self.resolve(pathStr, expecting: ["mp4", "m4v", "mov", "mkv"]) else {
                    return json("404 Not Found", ["error": "scene not found"])
                }
                var record = SceneStore.record(project: project.folderURL, file: url)
                guard record.favourite != on else { return json("200 OK", ["ok": true]) }
                record.favourite = on
                // saveScene, NOT SceneStore.save — it does the same write and
                // then bumps sceneRecordsVersion. SceneStore is a static cache
                // that observes nothing, so a heart saved around the ViewModel
                // lands on disk perfectly and the Mac's card never repaints.
                guard let vm = viewModel else {
                    return json("503 Service Unavailable", ["error": "no library loaded"])
                }
                vm.saveScene(record, project: project.folderURL)
                json("200 OK", ["ok": true])
            }

        // What a whole title IS. Set through a session for the same reason the
        // ripper's own controls do: the Kind lives in TWO stores (the role in
        // the scan record, the category in rip-choices.json) and
        // `ChapterRipSession.titleKind` is the one setter that keeps them in
        // step. Writing either half from here would be the bug that made every
        // bonus scene read as the main title of its disc.
        case "/title-kind":
            guard let raw = query["kind"], let kind = TitleKind(rawValue: raw) else {
                return json("400 Bad Request", ["error": "kind required"])
            }
            adoptStoredScans(project)
            let set = DispatchQueue.main.sync { () -> (Bool, String) in
                guard let scan = project.scan else { return (false, "not scanned") }
                let index = query["title"].flatMap(Int.init) ?? scan.mainFeature
                guard let title = scan.titles.first(where: { $0.index == index }) else {
                    return (false, "no title \(index)")
                }
                ChapterRipSession(project: project, title: title).titleKind = kind
                return (true, "")
            }
            return json(set.0 ? "200 OK" : "400 Bad Request",
                        set.0 ? ["ok": true] : ["error": set.1])

        case "/performer-favorite":
            guard let name = query["name"] else {
                return json("400 Bad Request", ["error": "name required"])
            }
            guard let value = query["on"], (value == "true" || value == "false") else {
                return json("400 Bad Request", ["error": "on required (true/false)"])
            }
            let on = value == "true"
            DispatchQueue.main.sync { () -> Void in
                PerformerStore.shared.setFavorite(name, on)
                return json("200 OK", ["ok": true])
            }

        default:
            json("404 Not Found", ["error": "no such route"])
        }
    }

    /// What the Mac is doing right now, so the phone isn't controlling it blind.
    private func serveQueue(on conn: NWConnection) {
        let payload = DispatchQueue.main.sync { () -> [String: Any] in
            guard let vm = viewModel else { return ["jobs": [], "gathered": 0] }
            let jobs: [[String: Any]] = vm.jobs
                .filter { $0.status == .running || $0.status == .queued }
                .map {
                    ["id": $0.id.uuidString,
                     "name": $0.displayName,
                     "running": $0.status == .running,
                     "progress": $0.progress,
                     "message": $0.currentMessage ?? $0.currentStage.rawValue]
                }
            // Per-project step state, so a phone that just sent "tidy" can
            // watch that project's tile fill in rather than guessing whether
            // the tap registered. Keyed the same way control routes name a
            // project.
            var steps: [String: Any] = [:]
            for (folder, step) in vm.organizeStep {
                steps[Self.relativePath(folder)] = [
                    "step": step.rawValue,
                    "progress": vm.organizeProgress[folder] ?? 0,
                ]
            }
            // The backlog is a derived answer, not a list of items — recomputed
            // from disk each time — so it ships as a count plus names rather
            // than as cancellable entries.
            let backlog = vm.mp4Backlog
            return ["jobs": jobs,
                    "gathered": vm.exportQueue.count,
                    "backlog": backlog.count,
                    "backlogNames": backlog.prefix(8).map(\.title),
                    "backlogMasters": backlog.reduce(0) { $0 + $1.masterScenes.count },
                    "steps": steps,
                    "control": AppSettings.shared.remoteControlEnabled]
        }
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    /// A project's discs and their titles — the Source section's dropdown.
    /// Served separately from /library because a scan is lazy: most projects
    /// have never been read, and 300 of these in one payload would be most of
    /// a megabyte of chapter lists nobody asked for.
    /// Which title carries a saved scene plan, if any.
    ///
    /// Copied rule for rule from the Mac's detected-scenes section, including
    /// the bit that took a bug to learn: preference is main feature then
    /// longest, but ONLY among titles somebody actually marked up. Checking
    /// the main feature and stopping there made a plan saved on title 2
    /// disappear from the page entirely.
    @MainActor
    private static func plannedSession(for project: DVDProject) -> ChapterRipSession? {
        guard let scan = project.scan else { return nil }
        let ordered = scan.titles.sorted { a, b in
            if (a.index == scan.mainFeature) != (b.index == scan.mainFeature) {
                return a.index == scan.mainFeature
            }
            return a.duration > b.duration
        }
        guard let title = ordered.first(where: {
            RipChoicesStore.load(folder: project.folderURL,
                                 disc: project.activeChoicesDisc, title: $0.index)?
                .boundaries.isEmpty == false
        }) else { return nil }
        return ChapterRipSession(project: project, title: title)
    }

    /// The scene plan the Scene Ripper saved — what a rip would actually cut.
    private func servePlan(_ key: String?, on conn: NWConnection) {
        guard let project = project(forKey: key) else {
            return send(status: "404 Not Found", body: Data("unknown project".utf8),
                        type: "text/plain", on: conn)
        }
        adoptStoredScans(project)
        let payload = DispatchQueue.main.sync { () -> [String: Any] in
            guard let session = Self.plannedSession(for: project),
                  let source = project.source ?? project.discs.compactMap(\.source).first
            else { return ["scenes": []] }
            let thumbs = ChapterThumbnailService.cached(source: source.url,
                                                        titleIndex: session.title.index)
            let scenes: [[String: Any]] = session.groups.map { group in
                // The BRIGHTEST decoded frame in the scene, not its first.
                // Scenes are found by their fade-in, so a first frame is black
                // almost by definition — a row of black rectangles describes
                // five different scenes equally badly. Costs no new decoding.
                let poster = group.range
                    .compactMap { chapter in thumbs[chapter].map { (chapter, $0.yavg) } }
                    .max { $0.1 < $1.1 }?.0 ?? group.range.lowerBound
                return ["number": group.sceneNumber,
                        "from": group.range.lowerBound,
                        "to": group.range.upperBound,
                        "duration": group.duration,
                        "performer": group.performer,
                        "category": group.category?.rawValue ?? "",
                        "label": group.label,
                        "poster": poster,
                        "hasThumb": thumbs[poster] != nil]
            }
            return ["title": session.title.index,
                    "titleDuration": session.title.duration,
                    "ignored": session.ignoredChapters.sorted(),
                    "scenes": scenes]
        }
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    /// A cached chapter frame. Like `/headshot`, these live in Application
    /// Support rather than a library root, so they are addressed by what they
    /// ARE — project, title, chapter — and looked up, never by a path the
    /// client hands us.
    private func serveThumb(_ key: String?, title: String?, chapter: String?,
                            on conn: NWConnection) {
        guard let project = project(forKey: key),
              let titleIndex = title.flatMap(Int.init),
              let chapterIndex = chapter.flatMap(Int.init) else {
            return send(status: "404 Not Found", body: Data("no such frame".utf8),
                        type: "text/plain", on: conn)
        }
        let source = DispatchQueue.main.sync {
            (project.source ?? project.discs.compactMap(\.source).first)?.url
        }
        guard let source,
              let thumb = ChapterThumbnailService.cached(source: source, titleIndex: titleIndex)[chapterIndex],
              let data = try? Data(contentsOf: thumb.url) else {
            return send(status: "404 Not Found", body: Data("no such frame".utf8),
                        type: "text/plain", on: conn)
        }
        send(status: "200 OK", body: data,
             type: Self.contentType(for: thumb.url.pathExtension.lowercased()), on: conn,
             extraHeaders: ["Cache-Control": "max-age=86400"])
    }

    /// Load the project's own scan records into memory, exactly as opening it
    /// in the Mac app does.
    ///
    /// Without this a route reports "not scanned" for a disc whose titles are
    /// sitting in its `Metadata/` folder — two surfaces giving different
    /// answers to the same question, and the phone's answer sends you off to
    /// re-read a disc that was read weeks ago. `/titles` learned this the hard
    /// way; every route that reads `project.scan` needs it, so it lives here
    /// rather than in one of them.
    ///
    /// Off the main queue on purpose: these are SMB reads, one per disc.
    private func adoptStoredScans(_ project: DVDProject) {
        let (folder, sources, known) = DispatchQueue.main.sync {
            (project.folderURL, project.allSources, project.knownScans)
        }
        let adopted = DiscScanStore.loadAll(project: folder, sources: sources, known: known)
        // Applied unconditionally, even with no scans in it: Adoption also
        // carries the records that EXIST but wouldn't parse, and apply() is
        // what says so out loud. Silence there costs a whole disc pass.
        DispatchQueue.main.sync { viewModel?.apply(adopted, to: project) }
    }

    /// The Scene Ripper's chapter strip: every chapter, its frame, and where
    /// the scene boundaries currently sit.
    ///
    /// Frames are NOT generated here. Decoding a disc's chapters is a minute
    /// of disc work, and a GET that a phone fires on open is the wrong place
    /// to start it — `hasThumb` says which ones exist, and Detect Scenes on
    /// the Mac is what fills the rest. Cached frames come back immediately.
    private func serveChapters(_ key: String?, title: String?, on conn: NWConnection) {
        guard let project = project(forKey: key) else {
            return send(status: "404 Not Found", body: Data("unknown project".utf8),
                        type: "text/plain", on: conn)
        }
        adoptStoredScans(project)
        let payload = DispatchQueue.main.sync { () -> [String: Any] in
            guard let scan = project.scan else { return ["chapters": [], "scanned": false] }
            let index = title.flatMap(Int.init) ?? scan.mainFeature
            guard let title = scan.titles.first(where: { $0.index == index }),
                  let source = project.source ?? project.discs.compactMap(\.source).first
            else { return ["chapters": [], "scanned": true] }

            let session = ChapterRipSession(project: project, title: title)
            let thumbs = ChapterThumbnailService.cached(source: source.url, titleIndex: title.index)
            let ignored = Set(session.ignoredChapters)
            let starts = Set(session.groups.map { $0.range.lowerBound })
            let chapters: [[String: Any]] = title.chapters.map {
                ["index": $0.index,
                 "duration": $0.duration,
                 "name": $0.name ?? "",
                 "start": starts.contains($0.index),
                 "ignored": ignored.contains($0.index),
                 "hasThumb": thumbs[$0.index] != nil]
            }
            let groups: [[String: Any]] = session.groups.map {
                ["number": $0.sceneNumber, "from": $0.range.lowerBound,
                 "to": $0.range.upperBound, "duration": $0.duration,
                 "performer": $0.performer, "label": $0.label]
            }
            return ["scanned": true,
                    "title": title.index,
                    "titles": scan.titles.map { ["index": $0.index, "duration": $0.duration,
                                                 "chapters": $0.chapters.count] },
                    "thumbsReady": thumbs.count >= title.chapters.count,
                    "chapters": chapters,
                    "groups": groups]
        }
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    /// The bell's NEEDS ATTENTION list — what is still true, library-wide.
    ///
    /// Only that half. Recent is a log of events this Mac saw in this session,
    /// which is a different thing from a shared view of the library and would
    /// read as someone else's history on a phone that wasn't there for it.
    /// Conditions are derived live and belong to the library itself, so they
    /// mean the same thing on both screens.
    ///
    /// `NoticeBuilder` is pure and works off what is already in memory — no
    /// folder is read to answer this, which is what makes it safe to poll.
    private func serveNotices(on conn: NWConnection) {
        let notices = DispatchQueue.main.sync {
            NoticeBuilder.needsAttention(viewModel?.projects ?? [])
        }
        let payload: [[String: Any]] = notices.map {
            ["kind": $0.kind.rawValue,
             "title": $0.kind.title,
             "advice": $0.kind.advice,
             "project": $0.projectTitle,
             "key": Self.relativePath($0.folder)]
        }
        let body = (try? JSONSerialization.data(withJSONObject: ["notices": payload])) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    /// A poster frame for a scene video.
    ///
    /// Goes through the SAME resolver as /video — the path is one the library
    /// payload handed out, and it is checked against the roots exactly as the
    /// file itself would be, so a thumbnail can't reach anything the video
    /// route wouldn't already serve.
    private func serveSceneThumb(_ relative: String?, on conn: NWConnection) {
        guard let relative,
              let url = Self.resolve(relative, expecting: ["mp4", "m4v", "mov", "mkv"]) else {
            return send(status: "404 Not Found", body: Data("not in the library".utf8),
                        type: "text/plain", on: conn)
        }
        Task {
            guard let data = await SceneThumbs.jpegData(for: url) else {
                return send(status: "404 Not Found", body: Data("no frame".utf8),
                            type: "text/plain", on: conn)
            }
            send(status: "200 OK", body: data, type: "image/jpeg", on: conn,
                 extraHeaders: ["Cache-Control": "max-age=86400"])
        }
    }

    /// A client-supplied sub-path resolved under `root`, or nil if it escapes.
    ///
    /// `standardizedFileURL` is what does the work — it collapses `..` BEFORE
    /// the prefix check, so "Source/../../../etc" is compared as the path it
    /// actually names rather than the one it spells. The trailing "/" on the
    /// prefix matters too: without it a sibling project whose folder name
    /// merely STARTS with this one's ("Night Shift 3" vs "Night Shift 34")
    /// would pass as if it were inside.
    static func resolve(sub: String, under root: URL) -> URL? {
        let root = root.standardizedFileURL
        let directory = (sub.isEmpty ? root : root.appendingPathComponent(sub))
            .standardizedFileURL
        guard directory.path == root.path || directory.path.hasPrefix(root.path + "/") else {
            return nil
        }
        return directory
    }

    /// One directory's children — the Mac's Files browser, folder by folder.
    ///
    /// Deliberately NOT a whole-tree walk. The Mac expands lazily because a
    /// project on this library lives on SMB, where listing every folder to
    /// draw one is a visible stall; the phone gets the same deal. `sub` is
    /// resolved UNDER the project the key names and then checked to still be
    /// inside it, so "../../.." resolves to something outside and is refused
    /// rather than served.
    private func serveFiles(_ key: String?, sub: String?, on conn: NWConnection) {
        guard let project = project(forKey: key) else {
            return send(status: "404 Not Found", body: Data("unknown project".utf8),
                        type: "text/plain", on: conn)
        }
        let root = DispatchQueue.main.sync { project.folderURL }.standardizedFileURL
        let sub = (sub ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let directory = Self.resolve(sub: sub, under: root) else {
            return send(status: "403 Forbidden", body: Data("outside the project".utf8),
                        type: "text/plain", on: conn)
        }
        let fm = FileManager.default
        let children = (try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles])) ?? []
        let entries: [[String: Any]] = children
            .map { url -> (URL, Bool) in
                (url, (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true)
            }
            // Folders first, then files, each alphabetical — Finder's list view,
            // which is what the Mac's browser copies too.
            .sorted {
                $0.1 != $1.1 ? $0.1 && !$1.1
                    : $0.0.lastPathComponent.localizedStandardCompare($1.0.lastPathComponent)
                        == .orderedAscending
            }
            .map { url, isDirectory in
                let bytes = isDirectory ? 0
                    : ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                return ["name": url.lastPathComponent,
                        "dir": isDirectory,
                        "bytes": bytes,
                        // Relative to the PROJECT for walking back in here…
                        "sub": sub.isEmpty ? url.lastPathComponent : sub + "/" + url.lastPathComponent,
                        // …and relative to the library root for /cover and
                        // /video, which resolve against roots, not projects.
                        "path": Self.relativePath(url),
                        "ext": url.pathExtension.lowercased()]
            }
        let body = (try? JSONSerialization.data(withJSONObject: ["sub": sub, "entries": entries])) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    /// The project's picture folders and what is in them — the Mac's Images
    /// sections.
    ///
    /// Its own route rather than a key on `/library`, for the reason `/titles`
    /// and `/plan` are: this needs a directory listing per project, and 328 of
    /// those at ~13 ms over SMB is four seconds welded onto every library load,
    /// to answer a question about the one project somebody is looking at.
    ///
    /// WHICH folders count is `ProjectLayout.isImagesFolder` — the Mac's rule,
    /// asked here rather than reimplemented in the page. The page is handed a
    /// list of folders and pictures and does not know that "Screens" means
    /// anything.
    ///
    /// `sub` drills into a subfolder, and is resolved by the same guard
    /// `/files` uses, so it cannot address anything outside the project.
    private func serveImages(_ key: String?, sub: String?, on conn: NWConnection) {
        guard let project = project(forKey: key) else {
            return send(status: "404 Not Found", body: Data("unknown project".utf8),
                        type: "text/plain", on: conn)
        }
        let root = DispatchQueue.main.sync { project.folderURL }.standardizedFileURL
        let fm = FileManager.default
        func listing(_ directory: URL) -> [[String: Any]] {
            let children = (try? fm.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles])) ?? []
            return children
                .map { ($0, (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true) }
                // Not every file in a pictures folder is a picture — the
                // contact-sheet JSON sits in there too, and a broken <img> is a
                // worse answer than no tile.
                .filter { $0.1 || ["jpg", "jpeg", "png", "webp", "gif"].contains($0.0.pathExtension.lowercased()) }
                .sorted {
                    $0.1 != $1.1 ? $0.1 && !$1.1
                        : $0.0.lastPathComponent.localizedStandardCompare($1.0.lastPathComponent)
                            == .orderedAscending
                }
                .map { url, isDirectory in
                    ["name": url.lastPathComponent,
                     "dir": isDirectory,
                     "sub": Self.projectRelative(url, under: root),
                     "path": Self.relativePath(url)]
                }
        }
        // Drilled in: one folder, its own contents, nothing else.
        if let sub, !sub.isEmpty {
            guard let directory = Self.resolve(sub: sub.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                                               under: root) else {
                return send(status: "403 Forbidden", body: Data("outside the project".utf8),
                            type: "text/plain", on: conn)
            }
            let payload: [String: Any] = ["folders": [["name": directory.lastPathComponent,
                                                       "sub": Self.projectRelative(directory, under: root),
                                                       "entries": listing(directory)]]]
            let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
            return send(status: "200 OK", body: body, type: "application/json", on: conn)
        }
        let folders: [[String: Any]] = ((try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .filter { ProjectLayout.isImagesFolder($0.lastPathComponent) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { ["name": $0.lastPathComponent,
                    "sub": Self.projectRelative($0, under: root),
                    "entries": listing($0)] }
        let body = (try? JSONSerialization.data(withJSONObject: ["folders": folders])) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    /// A path inside a project, as the `sub` the client hands back to drill in.
    static func projectRelative(_ url: URL, under root: URL) -> String {
        let path = url.standardizedFileURL.path, base = root.standardizedFileURL.path
        guard path.hasPrefix(base + "/") else { return url.lastPathComponent }
        return String(path.dropFirst(base.count + 1))
    }

    private func serveTitles(_ key: String?, on conn: NWConnection) {
        guard let project = project(forKey: key) else {
            return send(status: "404 Not Found", body: Data("unknown project".utf8),
                        type: "text/plain", on: conn)
        }
        adoptStoredScans(project)
        let payload = DispatchQueue.main.sync { () -> [String: Any] in
            let discs: [[String: Any]] = project.allSources.map { source in
                let scan = project.scansBySource[source.url]
                    ?? (source.url == project.source?.url ? project.scan : nil)
                let roles = scan?.effectiveRoles ?? [:]
                let disc = project.choicesDisc(source)
                let titles: [[String: Any]] = (scan?.titles ?? []).map {
                    // What this title IS, in the Mac's one list. Needs BOTH
                    // stores — the category says "main" for the feature AND for
                    // every bonus scene, so only the role separates them — which
                    // is why this is read here and not worked out from `role`.
                    // `RipChoicesStore.load` is memoised per project, so asking
                    // per title costs one file read for the whole disc, not one
                    // each — the same call, on the same queue, that the Mac's
                    // own view bodies make, and the memo is why that is safe.
                    let category = RipChoicesStore.load(folder: project.folderURL,
                                                        disc: disc, title: $0.index)?.titleCategory
                    let kind = TitleKind.from(role: roles[$0.index]?.role, category: category)
                    return ["index": $0.index,
                     "duration": $0.duration,
                     "chapters": $0.chapters.count,
                     // Kind is what the Mac shows and what the phone can change;
                     // role rides along as a SIBLING because it is what decides
                     // whether a title gets ripped, and the iOS viewer decodes
                     // this field for field.
                     "kind": kind.rawValue,
                     "kindLabel": kind.label,
                     "role": roles[$0.index]?.role.rawValue ?? "extra",
                     "roleReason": roles[$0.index]?.reason ?? "",
                     // Chapter names are the boundary hint the picker uses;
                     // showing them is how you tell a Sc_NN disc at a glance.
                     "chapterNames": $0.chapters.compactMap(\.name).filter { !$0.isEmpty }]
                }
                return ["name": source.url.lastPathComponent,
                        "badge": source.kind.badge,
                        "active": source.url == project.source?.url,
                        "scanned": scan != nil,
                        "main": scan?.mainFeature ?? 0,
                        "titles": titles]
            }
            return ["project": project.title,
                    "scanning": project.isScanning,
                    "error": project.scanError ?? "",
                    // The list itself, from the Mac. The page builds its menu
                    // from this rather than carrying its own copy of the eleven
                    // kinds — add one to TitleKind and the phone has it too.
                    "kinds": TitleKind.allCases.map { ["value": $0.rawValue, "label": $0.label] },
                    "discs": discs]
        }
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    /// Every favourite scene across the library, paginated.
    ///
    /// Two ways a scene becomes a favourite: explicit heart (starring in
    /// SceneDetailsView) or credited to a favourite performer (derived from
    /// filename).
    private func serveFavorites(_ pageStr: String?, on conn: NWConnection) {
        let (projects, performers) = DispatchQueue.main.sync {
            (viewModel?.projects ?? [], PerformerStore.shared.all.filter(\.preferred).map(\.name))
        }
        let all = FavoriteScenes.gather(projects: projects,
                                        favorites: performers,
                                        starredLookup: SceneStore.favourites)
        let page = pageStr.flatMap(Int.init) ?? 0
        let items = FavoriteScenes.page(all, index: page)
        let itemData: [[String: Any]] = items.map { item in
            var entry: [String: Any] = [
                "name": item.name,
                "path": Self.relativePath(item.file),
                "project": item.projectTitle,
                "projectKey": Self.relativePath(item.projectFolder),
                "starred": item.starred
            ]
            if let via = item.via {
                entry["via"] = via
            }
            let needsStream = item.file.pathExtension.lowercased() != "mp4"
            entry["stream"] = needsStream
            return entry
        }
        let payload: [String: Any] = [
            "items": itemData,
            "page": page,
            "pageCount": FavoriteScenes.pageCount(all.count),
            "total": all.count
        ]
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    /// One scene, all the details the Mac's SceneDetailsView shows.
    ///
    /// Returns: name, bytes, project, cast/breakdown entry, heart status, and
    /// which of the three copies exist (disc / master / MP4).
    private func serveSceneDetails(_ relative: String?, on conn: NWConnection) {
        guard let relative, let url = Self.resolve(relative, expecting: ["mp4", "m4v", "mov", "mkv"]) else {
            return send(status: "404 Not Found", body: Data("scene not found".utf8),
                        type: "text/plain", on: conn)
        }
        let payload = DispatchQueue.main.sync { () -> [String: Any] in
            // Boundary-anchored, not a bare prefix. "Night Shift 3" is a
            // prefix of "Night Shift 34", and that trap is exactly what the
            // /files self-test exists to catch — a scene would be attributed
            // to the wrong film, and its heart written into that film's
            // scenes.json.
            guard let project = viewModel?.projects.first(where: {
                url.path.hasPrefix($0.folderURL.path + "/")
            }) else {
                return ["error": "project not found"]
            }

            let record = SceneStore.record(project: project.folderURL, file: url)
            let meta = ProjectMetadataService.read(projectFolder: project.folderURL)
            let bytes = (try? FileManager.default
                .attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0

            // The same two questions SceneDetailsView asks, and it asks them
            // WHICHEVER WAY YOU CAME IN — that is the whole point of offering
            // the copies side by side. Asking "is the file I was handed an
            // MP4" answers a different question: open the master and the
            // finished MP4 sitting beside it would report as absent.
            let name = url.deletingPathExtension().lastPathComponent
            let isMaster = url.pathExtension.lowercased() == "mkv"
            let mp4 = url.pathExtension.lowercased() == "mp4"
                ? url
                : MP4EncodeService.mp4(for: url, finished: project.scenesFolder)
            // Masters are NOT in Source/MKV — that folder means "owes an
            // encode" in this library. They are found through the project,
            // which knows where its own scene files are.
            let master = isMaster ? url : project.masterScenes.first {
                $0.deletingPathExtension().lastPathComponent == name
            }

            // Find breakdown entry if any
            var breakdownEntry: [String: Any]? = nil
            if let breakdown = meta?.scenes {
                if let num = SceneRename.sceneNumber(from: url.lastPathComponent),
                   let entry = breakdown.first(where: { $0.number == num }) {
                    breakdownEntry = [
                        "number": entry.number,
                        "performer": entry.femalePerformer ?? "",
                        "detail": entry.detail ?? ""
                    ]
                }
            }

            var entry: [String: Any] = [
                "name": name,
                "bytes": bytes,
                "project": project.title,
                "projectKey": Self.relativePath(project.folderURL),
                "favourite": record.favourite,
                "kind": record.kind.rawValue
            ]

            if let breakdown = breakdownEntry {
                entry["breakdown"] = breakdown
            }

            // Two of the Mac's three copies. There is deliberately no
            // `hasDisc` here: this route is addressed BY A FILE, so a scene it
            // can be asked about has been cut by definition, and the disc copy
            // is the one that exists before any cut. Reporting a constant
            // false for it would read as "this scene isn't on the disc", which
            // is the opposite of true. Unripped scenes are addressed by
            // project + title + chapters (SceneStore.discRecord) and want
            // their own route; the Mac plays that one through libdvdnav, which
            // a browser has no equivalent for.
            entry["hasMP4"] = mp4 != nil
            entry["hasMaster"] = master != nil
            if let mp4 { entry["mp4Path"] = Self.relativePath(mp4) }
            if let master { entry["masterPath"] = Self.relativePath(master) }

            return entry
        }
        if let error = payload["error"] as? String {
            return send(status: "404 Not Found", body: Data(error.utf8),
                        type: "text/plain", on: conn)
        }
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    /// The sidebar's Performers mode: favourite performers with headshot status
    /// and film counts.
    private func servePerformers(on conn: NWConnection) {
        let projects = DispatchQueue.main.sync { viewModel?.projects ?? [] }
        let allPerformers = PerformerStore.shared.all.filter(\.preferred)

        // How many films credit each of them. Walk the cast, not the
        // favourites: the inner loop was every favourite against every name on
        // every project, each a linear scan — 330 projects x N favourites x
        // the cast list, to answer a question one Set lookup answers. Names
        // are lowercased ONCE, not per comparison.
        let wanted = Set(allPerformers.map { $0.name.lowercased() })
        var filmCounts: [String: Int] = [:]
        for project in projects {
            let meta = ProjectMetadataService.read(projectFolder: project.folderURL)
            var creditedHere = Set<String>()
            for person in meta?.allPerformers ?? [] where person.female {
                let key = person.name.lowercased()
                // A disc that credits the same person twice is one film.
                if wanted.contains(key) { creditedHere.insert(key) }
            }
            for key in creditedHere { filmCounts[key, default: 0] += 1 }
        }

        let items: [[String: Any]] = allPerformers.sorted { $0.name < $1.name }.map { performer in
            var entry: [String: Any] = [
                "name": performer.name,
                "films": filmCounts[performer.name.lowercased()] ?? 0
            ]
            if performer.headshot != nil {
                entry["hasHeadshot"] = true
            }
            if let creditsURL = performer.iafd {
                entry["iafdLink"] = creditsURL
            }
            return entry
        }

        let payload: [String: Any] = ["performers": items]
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    /// The Activity log, same lines the Mac's panel shows.
    private func serveLog(on conn: NWConnection) {
        let entries = DispatchQueue.main.sync { () -> [[String: Any]] in
            let stamp = ISO8601DateFormatter()
            return (viewModel?.logEntries.suffix(120) ?? []).map { entry in
                let level: String
                switch entry.level {
                case .info: level = "info"
                case .warning: level = "warning"
                case .error: level = "error"
                }
                return ["time": stamp.string(from: entry.timestamp),
                        "level": level,
                        "message": entry.message]
            }
        }
        let body = (try? JSONSerialization.data(withJSONObject: ["entries": entries])) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    // MARK: - Routes

    /// The whole library as the Mac already understands it. The phone renders
    /// this; it never parses metadata.md or learns a disc layout.
    private func serveLibrary(on conn: NWConnection) {
        // One hop for both, not one per project: this loop runs 301 times, and
        // a main-queue round trip inside it is 301 of them for a dictionary
        // that never changes during the pass.
        let (projects, issues) = DispatchQueue.main.sync {
            (viewModel?.projects ?? [], viewModel?.metadataIssues ?? [:])
        }
        // Hoisted: this is a lock-guarded read, and there are 300 projects.
        let preferredNames = PerformerStore.shared.preferredLowercased
        // The same list in display spelling, for the scene cards' derived
        // heart. Hoisted for the same reason and read ONCE — the Mac's shelf
        // takes this lock once for the whole list too, not once per row.
        let favouriteCast = PerformerStore.shared.preferredNames
        // Same reason, and it matters more: asking per cast member would be a
        // lock acquisition AND a stat for every name on every project — some
        // 2,000 of each per library load, to answer one question that is the
        // same for the whole pass.
        let withHeadshots = Set(PerformerStore.shared.all
            .filter { $0.headshot != nil }
            .map { $0.name.lowercased() })
        var payload: [[String: Any]] = []
        for project in projects {
            let meta = ProjectMetadataService.read(projectFolder: project.folderURL)
            let mp4s = (try? FileManager.default.contentsOfDirectory(
                at: project.scenesFolder, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]))?
                .filter { ["mp4", "m4v", "mov"].contains($0.pathExtension.lowercased()) } ?? []
            // Every project, the way the Mac's sidebar lists every project.
            // Filtering to "has something playable" made the web library a
            // different library from the one on the Mac, which is exactly the
            // confusion this is supposed to avoid — a disc with no MP4 yet is
            // still a disc you own, and the tile says so.
            // Built in named pieces, not one big literal: a heterogeneous
            // dictionary this wide is what makes swiftc give up with "unable to
            // type-check this expression in reasonable time".
            let cast: [String] = meta?.allPerformers.filter(\.female).map(\.name) ?? []
            let breakdown: [[String: Any]] = (meta?.scenes ?? []).map {
                ["number": $0.number,
                 "performer": $0.femalePerformer,
                 "detail": $0.detail ?? ""]
            }
            // MP4s AND the masters. It used to be MP4s only, because neither
            // AVPlayer nor <video> can open an MKV — but that made half a
            // library a dead tap on a phone, and the fix is not to encode
            // early (a master exists precisely so the encode can wait). The
            // server converts on the way out; `/stream` says which files need
            // it. The iOS viewer decodes this JSON field for field and cannot
            // be updated in the same breath, so `stream` arrives as a SIBLING
            // key and every existing key keeps its meaning.
            let favourites = SceneStore.favourites(project: project.folderURL)
            let playable = mp4s + project.masterScenes.filter { master in
                // A master whose MP4 exists is the same scene twice; the MP4
                // plays natively, so the master would only be a slower copy.
                MP4EncodeService.mp4(for: master, finished: project.scenesFolder) == nil
            }
            let scenes: [[String: Any]] = playable
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
                .map {
                    let bytes = (try? FileManager.default
                        .attributesOfItem(atPath: $0.path)[.size] as? Int) ?? 0
                    return ["name": $0.deletingPathExtension().lastPathComponent,
                            "path": Self.relativePath($0),
                            "bytes": bytes ?? 0,
                            // True when the browser cannot open it directly
                            // and the Mac has to convert as it sends.
                            "stream": $0.pathExtension.lowercased() != "mp4",
                            // The heart the Mac's SceneRowView draws. Keyed by
                            // filename, which is how SceneStore keys it too.
                            //
                            // EXPLICIT only — somebody clicked it.
                            "favourite": favourites.contains($0.lastPathComponent),
                            // The OTHER way a scene is a favourite: credited to
                            // a starred performer. Derived from the filename and
                            // never stored, so it arrives as a SIBLING key and
                            // `favourite` keeps meaning exactly what it did.
                            //
                            // Answered HERE rather than in the page, though the
                            // page has the cast list and could try. The rule is
                            // delimited, not `contains` — "Rin" must not match
                            // Rina or Marina — and `FavoriteScenes.credits` is
                            // that rule, already pinned by its own self-test. A
                            // second copy in JavaScript is a second thing to get
                            // right, and the two would disagree the first time
                            // one of them was fixed.
                            "favouriteVia": FavoriteScenes.creditedFavorite(
                                $0.lastPathComponent, favorites: favouriteCast) ?? ""]
                }

            var entry: [String: Any] = [
                "title": project.title,
                "folder": project.folderURL.lastPathComponent,
                "year": meta?.year ?? 0,
                "studio": meta?.studio ?? "",
                "cast": cast,
                "performers": project.performers,
                "tags": project.tags,
                "collection": project.collection ?? "",
            ]
            // The pill row from ProjectDetailView, identical in meaning: source
            // layout, measured cadence, the header's own claim, and where this
            // title sits in the rip → encode pipeline.
            entry["sourceBadge"] = project.sourceBadge
            entry["sourceTerm"] = project.source.map { $0.kind == .iso ? "iso" : "video_ts" } ?? ""
            entry["fpsClass"] = project.fpsClass ?? ""
            entry["fieldCadence"] = project.fieldCadence ?? ""
            entry["fieldCadenceDetail"] = project.fieldCadenceDetail ?? ""
            entry["scanClass"] = project.scanClass ?? ""
            entry["exported"] = project.isExported
            entry["awaitingExport"] = project.awaitingExport
            entry["masters"] = project.masterScenes.count
            entry["organized"] = project.isOrganized
            // The Mac's two banners. Both are things the app WORKED OUT and
            // could not resolve on its own — a lookup that came back short,
            // or a metadata.md with no scene list — so the phone shows the
            // reason rather than a bare warning triangle you can't act on.
            entry["metadataIssue"] = issues[project.folderURL] ?? ""
            // The same "usable" rule the Mac uses. Counting rows told the
            // phone a project was fine when its six rows credited nobody.
            entry["noBreakdown"] = meta != nil && meta?.hasUsableBreakdown != true
            entry["discSummary"] = project.discSummary ?? ""
            entry["mainTitleVideo"] = project.mainTitleVideo ?? ""
            entry["breakdown"] = breakdown
            entry["cover"] = project.coverFront.map(Self.relativePath) ?? ""
            entry["artwork"] = project.galleryImages.map(Self.relativePath)
            // Epoch seconds: the browser formats dates in the viewer's locale,
            // which a pre-rendered string could not.
            entry["added"] = project.dateAdded?.timeIntervalSince1970 ?? 0
            entry["modified"] = project.dateModified?.timeIntervalSince1970 ?? 0
            entry["scenes"] = scenes
            // Stable handle for control routes. Relative to the library root,
            // so it names a project without leaking this Mac's layout, and it
            // is only ever compared — never turned back into a path.
            entry["key"] = Self.relativePath(project.folderURL)
            // Just the preferred names, from every source that names anyone —
            // the folder name and the credited cast. A full cast list under
            // the title is noise; the handful of people you actually track is
            // the reason you're looking at the tile.
            var seen = Set<String>()
            entry["preferred"] = (project.performers + cast)
                .filter { preferredNames.contains($0.lowercased()) && seen.insert($0.lowercased()).inserted }
            // Which cast members have a face to show. ADDITIVE — `cast` keeps
            // its shape as an array of strings, because the iOS viewer decodes
            // this payload field for field and changing it would break a
            // client that can't be updated in the same breath as the server.
            entry["castPics"] = cast.filter { withHeadshots.contains($0.lowercased()) }
            // The men, after the women — `ProjectDetailView.maleCastNames`, same
            // rule and same reason. They were filtered off the page entirely,
            // which makes "is this the right disc" unanswerable when the man is
            // the name you remember. Another SIBLING key, so `cast` keeps
            // meaning exactly what the iOS viewer already decodes it as.
            var seenMen = Set<String>()
            entry["alsoStarring"] = (meta?.allPerformers ?? [])
                .filter { !$0.female }.map(\.name)
                .filter { seenMen.insert($0.lowercased()).inserted }
            payload.append(entry)
        }
        let body = (try? JSONSerialization.data(withJSONObject: ["projects": payload])) ?? Data()
        send(status: "200 OK", body: body, type: "application/json", on: conn)
    }

    /// Path relative to whichever library root contains it, so nothing in the
    /// payload leaks this Mac's directory layout.
    private static func relativePath(_ url: URL) -> String {
        for root in AppSettings.shared.libraryRoots where url.path.hasPrefix(root.path) {
            return String(url.path.dropFirst(root.path.count).drop(while: { $0 == "/" }))
        }
        return url.lastPathComponent
    }

    /// Resolve a client-supplied relative path back to a real file, refusing
    /// anything that escapes the library roots or isn't the expected kind.
    private static func resolve(_ relative: String, expecting exts: [String]) -> URL? {
        guard !relative.isEmpty, !relative.hasPrefix("/") else { return nil }
        for root in AppSettings.shared.libraryRoots {
            let candidate = root.appendingPathComponent(relative).standardizedFileURL
            // standardized resolves "..", so this catches traversal after the
            // fact rather than trying to spot it in the raw string.
            guard candidate.path.hasPrefix(root.standardizedFileURL.path + "/"),
                  exts.contains(candidate.pathExtension.lowercased()),
                  FileManager.default.fileExists(atPath: candidate.path) else { continue }
            return candidate
        }
        return nil
    }

    /// Serve a file, honouring a Range header so AVPlayer can seek.
    /// A performer's headshot, by NAME.
    ///
    /// Headshots live in Application Support, not in a library root, so
    /// `/cover`'s resolver — which only ever hands back files under a root —
    /// cannot serve them. Rather than open a second, looser file route, this
    /// takes a name and asks PerformerStore for the URL: the client never
    /// supplies a path, so there is nothing to traverse. Same rule the project
    /// routes already follow (resolve by lookup, never build a path from the
    /// request).
    private func serveHeadshot(_ name: String?, request: String, on conn: NWConnection) {
        guard let name, let url = PerformerStore.shared.headshotURL(for: name),
              let data = try? Data(contentsOf: url) else {
            return send(status: "404 Not Found", body: Data("no headshot".utf8),
                        type: "text/plain", on: conn)
        }
        send(status: "200 OK", body: data,
             type: Self.contentType(for: url.pathExtension.lowercased()), on: conn,
             extraHeaders: ["Cache-Control": "max-age=86400"])
    }

    private func serveFile(_ relative: String?, expecting exts: [String],
                           request: String, on conn: NWConnection) {
        guard let relative, let url = Self.resolve(relative, expecting: exts) else {
            return send(status: "404 Not Found", body: Data("not in the library".utf8),
                        type: "text/plain", on: conn)
        }
        let total = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        let type = Self.contentType(for: url.pathExtension.lowercased())

        var start = 0, end = total - 1, partial = false
        if let header = request.range(of: "Range: bytes=", options: .caseInsensitive) {
            let spec = request[header.upperBound...].prefix(while: { $0 != "\r" && $0 != "\n" })
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if let lower = Int(bounds.first ?? "") {
                start = lower
                if bounds.count > 1, let upper = Int(bounds[1]) { end = upper }
                partial = true
            }
        }
        guard total > 0, start <= end, start < total else {
            return send(status: "416 Range Not Satisfiable", body: Data(),
                        type: type, on: conn, extraHeaders: ["Content-Range": "bytes */\(total)"])
        }
        end = min(end, total - 1)
        // Cap a single response so a whole 4 GB file is never read into memory;
        // AVPlayer simply asks for the next range.
        end = min(end, start + 4 * 1024 * 1024 - 1)

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return send(status: "500 Internal Server Error", body: Data(),
                        type: "text/plain", on: conn)
        }
        defer { try? handle.close() }
        try? handle.seek(toOffset: UInt64(start))
        let chunk = (try? handle.read(upToCount: end - start + 1)) ?? Data()

        send(status: partial ? "206 Partial Content" : "200 OK",
             body: chunk, type: type, on: conn,
             extraHeaders: partial
                ? ["Content-Range": "bytes \(start)-\(start + chunk.count - 1)/\(total)",
                   "Accept-Ranges": "bytes"]
                : ["Accept-Ranges": "bytes"])
    }

    private static func contentType(for ext: String) -> String {
        switch ext {
        case "mp4", "m4v": "video/mp4"
        case "mov": "video/quicktime"
        case "png": "image/png"
        case "webp": "image/webp"
        case "gif": "image/gif"
        default: "image/jpeg"
        }
    }

    // MARK: - Web viewer

    /// The whole browser client: one self-contained page, no build step, no
    /// assets, no framework. It calls the same /library, /cover and /video
    /// routes the native app does, so there is one server contract to keep
    /// honest rather than two that drift.
    ///
    /// Raw string (`#"""`) on purpose — the JS is full of `\(` in regexes and
    /// template literals, which Swift would otherwise read as interpolation.
    private static let webPage = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>DVD Library</title>
<style>
  /* The Mac's palette, not a browser default. DVD Stash uses SwiftUI's
     semantic colours, which on this machine resolve light — a white content
     pane, a grey sidebar, hairline separators, system blue for selection. The
     phone showing the same library in reverse video read as a different app.

     Everything below refers to these and nothing else, so the whole theme is
     this one block. (A dark variant would be a second block under
     prefers-color-scheme; deliberately not added — "not dark" was the ask.) */
  :root {
    color-scheme: light;
    --bg:#ffffff;        /* content pane — Finder's white detail area */
    --panel:#f0f0f3;     /* sidebar — the grey one, a shade under the content */
    --card:#fbfbfd;      /* a box on the content pane */
    --sunk:#f5f5f8;      /* a row inside a box */
    --hover:#eeeef2;
    --line:#dcdce1;      /* separatorColor at light */
    --fg:#1d1d1f;        /* labelColor */
    --dim:#6e6e73;       /* secondaryLabelColor */
    --sel:#0a5fd6;       /* selection fill / accent */
    --chip:#eaeaef;      /* quaternary fill — pills, placeholders */
    --img:#e6e6ea;       /* where a picture will be, before it loads */
    --good:#1c7a41; --warn:#8a5a12; --bad:#c0342b;
  }
  * { box-sizing: border-box; }
  html, body { height:100%; }
  body { margin:0; background:var(--bg); color:var(--fg); overflow:hidden;
         -webkit-text-size-adjust:100%;
         font:14px/1.45 -apple-system,BlinkMacSystemFont,"SF Pro Text","Segoe UI",system-ui,sans-serif; }
  button, input, select { font:inherit; color:inherit; }

  /* Two panes on a real screen, one at a time on a phone — the same split the
     Mac window collapses to when it gets narrow. */
  #app { display:grid; grid-template-columns:300px 1fr; height:100%; }
  #sidebar { display:flex; flex-direction:column; min-height:0;
             background:var(--panel); border-right:1px solid var(--line); }
  #detail { min-height:0; overflow:auto; }

  /* Sidebar */
  .sbhead { padding:12px; padding-top:max(12px,env(safe-area-inset-top));
            border-bottom:1px solid var(--line); display:flex; flex-direction:column; gap:8px; }
  .sbtitle { display:flex; align-items:baseline; gap:8px; }
  .sbtitle h1 { font-size:15px; font-weight:600; margin:0; }
  .count { font-size:11px; color:var(--dim); }
  input[type=search] { width:100%; padding:7px 10px; border-radius:7px; font-size:16px;
                       border:1px solid var(--line); background:var(--bg); }
  .sbrow { display:flex; gap:8px; align-items:center; }
  select { flex:1; padding:5px 8px; border-radius:6px; border:1px solid var(--line);
           background:var(--bg); font-size:12px; }
  .toggle { font-size:11px; color:var(--dim); display:flex; align-items:center; gap:4px;
            white-space:nowrap; cursor:pointer; }

  #list { flex:1; overflow:auto; padding:6px; }
  .group { font-size:10px; font-weight:700; letter-spacing:.06em; text-transform:uppercase;
           color:var(--dim); padding:10px 8px 4px; }
  .row { display:flex; gap:9px; align-items:center; padding:6px; border-radius:7px;
         cursor:pointer; }
  .row:hover { background:var(--hover); }
  /* A selected sidebar row on macOS is a filled accent rectangle with white
     text — the label has to flip too, or it stays dark on blue. */
  .row.on { background:var(--sel); color:#fff; }
  .row.on .rsub { color:#d8e4f7; }
  .rthumb { width:34px; height:47px; flex:none; border-radius:4px; object-fit:cover;
            background:var(--img); }
  .rname { font-size:12.5px; line-height:1.3; overflow:hidden; text-overflow:ellipsis;
           display:-webkit-box; -webkit-line-clamp:2; -webkit-box-orient:vertical; }
  .rsub { font-size:10.5px; color:var(--dim); }
  .blur { filter:blur(7px); }

  /* Cast — the Mac's performer row: a face, a name, a heart if preferred.
     Wraps rather than scrolls sideways, for the same reason it does there:
     a horizontal scroller hides everyone past the fold. */
  .cast { display:flex; flex-wrap:wrap; gap:12px; }
  .face { width:76px; background:none; border:0; padding:0; color:inherit;
          display:flex; flex-direction:column; align-items:center; gap:3px;
          cursor:pointer; font:inherit; }
  .face img, .face .noface {
          width:44px; height:44px; border-radius:50%; object-fit:cover;
          background:var(--chip); display:grid; place-items:center; font-size:20px; }
  .face .wrap { position:relative; }
  .face .heart { position:absolute; right:-2px; bottom:-2px; font-size:11px;
                 background:var(--bg); border-radius:50%; padding:1px 2px; }
  .cname { font-size:10.5px; line-height:1.25; text-align:center; word-break:break-word; }
  .face:hover .cname { text-decoration:underline; }
  /* "+N more" and "Also Starring" — <details>, so the fold costs no JS and no
     state that has to survive a re-render. The Mac caps the visible faces at
     two rows for the same reason: everything under the cast is a button, and a
     disc crediting thirty people would push them off the screen. */
  .more { margin-top:8px; }
  .more > summary { font-size:11.5px; color:var(--sel); cursor:pointer; list-style:none;
                    padding:2px 0; }
  .more > summary::-webkit-details-marker { display:none; }
  .more > summary::before { content:"\203A "; display:inline-block; transition:transform .15s; }
  .more[open] > summary::before { transform:rotate(90deg); }
  .more > .cast { margin-top:8px; }

  /* Scene cards. auto-fill so a phone gets one wide column and a desktop
     gets a grid, without either being told a pixel width. */
  .scenegrid { display:grid; gap:10px; margin-top:2px;
               grid-template-columns:repeat(auto-fill, minmax(210px, 1fr)); }
  .scard { position:relative; padding:0; border:1px solid var(--line); border-radius:8px;
           overflow:hidden; background:var(--card); color:inherit; font:inherit;
           text-align:left; cursor:pointer; }
  .scard img { width:100%; aspect-ratio:16/9; object-fit:cover; display:block;
               background:var(--img); }
  .splay { position:absolute; top:calc(50% - 30px); left:50%; transform:translate(-50%,-50%);
           width:38px; height:38px; border-radius:50%; background:#000a; color:#fff;
           display:grid; place-items:center; font-size:14px; }
  .sfav { position:absolute; top:6px; right:8px; color:#ffcc45; font-size:15px;
          text-shadow:0 1px 3px #000; }
  .sinfo { display:block; padding:6px 8px; }
  .sname { display:block; font-size:12.5px; line-height:1.3; overflow:hidden;
           text-overflow:ellipsis; display:-webkit-box; -webkit-line-clamp:2;
           -webkit-box-orient:vertical; }

  /* Scene Plan — the ripper's cards, wide enough to see what's in the frame */
  .plan { display:flex; flex-wrap:wrap; gap:10px; margin-top:8px; }
  .pcard { width:190px; border:1px solid var(--line); border-radius:8px; overflow:hidden;
           background:var(--card); }
  .pcard img, .pnothumb { width:100%; aspect-ratio:16/10; object-fit:cover;
                          display:block; background:var(--img); }
  .pnothumb { display:grid; place-items:center; color:var(--dim); font-size:11px; }
  .pinfo { padding:6px 8px; font-size:12px; }
  .planhead { margin-bottom:2px; }

  /* Files */
  .frow { display:flex; align-items:center; gap:8px; width:100%; background:none;
          border:0; color:inherit; font:inherit; font-size:12.5px; text-align:left;
          padding:4px 6px; border-radius:5px; cursor:default; }
  .frow.act { cursor:pointer; }
  .frow:hover { background:var(--hover); }
  .fchev { width:12px; flex:none; color:var(--dim); font-size:11px; }
  .fname { flex:1; min-width:0; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }

  /* Detail */
  .empty { display:grid; place-items:center; height:100%; color:var(--dim); padding:24px;
           text-align:center; }
  /* A grid, not a flex row, because the three blocks want DIFFERENT orders on
     the two shapes and only one of them may exist in the DOM.
       wide   — poster left, title right, cast under the poster
       narrow — poster, TITLE, then cast
     That narrow order is ProjectDetailView.narrowHeader's: the title comes
     before the cast. Rendering the cast inside the poster column put a box of
     faces between the artwork and the name of the film. */
  .dhead { display:grid; gap:20px; padding:20px; align-items:start;
           padding-top:max(20px,env(safe-area-inset-top));
           grid-template-columns:380px minmax(0,1fr);
           grid-template-areas:"cover meta" "cast meta"; }
  .covercol { grid-area:cover; }   /* 2x — the poster is the point of the page */
  .castcol { grid-area:cast; }
  .cover { width:100%; aspect-ratio:.72; object-fit:cover; border-radius:10px;
           background:var(--img); display:block; box-shadow:0 6px 22px rgba(0,0,0,.16);
           cursor:zoom-in; }
  .dots { display:flex; gap:5px; justify-content:center; padding-top:8px; }
  .dot { width:6px; height:6px; border-radius:50%; background:#c8c8ce; cursor:pointer;
         border:none; padding:0; }
  .dot.on { background:#8e8e93; }
  .dmeta { grid-area:meta; min-width:0; }
  .dmeta h2 { font-size:24px; font-weight:700; margin:0 0 4px; line-height:1.2; }
  .performers { color:var(--dim); font-size:14px; margin-bottom:12px; }
  .performers.preferred { color:var(--fg); font-weight:600; }
  .orgtick { color:var(--good); font-size:.7em; vertical-align:middle; }
  .rowtick { color:var(--good); }
  .pills { display:flex; flex-wrap:wrap; gap:6px; margin-bottom:14px; }
  .pill { font-size:11.5px; padding:3px 9px; border-radius:999px; background:var(--chip);
          color:#3c3c43; border:none; cursor:pointer; }
  .pill:hover { background:#dededf; }
  .pill.green { background:#d8f0e0; color:var(--good); }
  .pill.orange { background:#fbe8cc; color:var(--warn); }
  .pill.plain { cursor:default; }
  /* The Kind, as a pill you can change — the Mac's control, which is the pill
     itself rather than a pill with a menu beside it. `appearance:none` is what
     drops the platform chrome; without it a <select> renders as a grey box in
     a row of round chips and reads as something else entirely. */
  .kindsel { font-size:11.5px; padding:3px 9px; border-radius:999px; background:var(--chip);
             color:#3c3c43; border:none; cursor:pointer; font-family:inherit;
             appearance:none; -webkit-appearance:none; }
  .kindsel:hover { background:#dededf; }
  .kindsel.feature { background:#d9e6fb; color:#1c4fa8; }
  .kindsel.junk { background:var(--sunk); color:var(--dim); }

  /* Images: a FLOW, not a grid, and that is the Mac's decision rather than a
     shortcut. `ImageGridView` was a four-column grid of equal cells and this
     library's contact sheets are 1024 x 6214 — a cell gave one of them a
     quarter of the pane and then cropped it to a letterbox, hogging the width
     AND throwing the picture away. So every thumbnail is the same HEIGHT and
     as wide as its own shape makes it, packed left to right.

     The clamps are the same rule too: never wider than 16:9, so one panorama
     can't take the row, and never narrower than 24px, because a true-to-shape
     sliver of that contact sheet is 15px and too thin to aim at. `contain` is
     what makes the clamp letterbox instead of crop — nothing here is cropped. */
  .imgflow { display:flex; flex-wrap:wrap; gap:8px; align-items:flex-start; }
  /* No background. `contain` inside a clamped box letterboxes by definition —
     a panorama is 160x47 in a 160x90 slot — and a fill paints those bars, so
     the picture reads as a broken image in a grey frame. The Mac's tile has no
     fill for the same reason: the gap is meant to be the page. */
  .imgflow img { height:90px; width:auto; max-width:160px; min-width:24px;
                 object-fit:contain; border-radius:6px;
                 display:block; cursor:pointer; }
  .imgfolder { height:90px; width:110px; border:0; border-radius:6px; cursor:pointer;
               background:var(--sunk); color:var(--fg); font-family:inherit; font-size:11.5px;
               display:flex; flex-direction:column; align-items:center; justify-content:center;
               gap:4px; padding:4px; }
  .imgfolder:hover { background:var(--hover); }
  .imgback { background:none; border:0; padding:0 0 8px; color:var(--sel);
             font-family:inherit; font-size:12.5px; cursor:pointer; }

  .box { margin:0 20px 16px; border:1px solid var(--line); border-radius:10px;
         background:var(--card); }
  /* A box in the header grid rather than in the run below it — the grid's own
     gap does the spacing. */
  .box.inline { margin:0; }
  .boxhead { display:flex; align-items:center; gap:8px; padding:10px 14px;
             border-bottom:1px solid var(--line); font-size:12px; font-weight:600;
             color:var(--dim); text-transform:uppercase; letter-spacing:.05em; }
  .boxbody { padding:12px 14px; }
  .kv { display:flex; gap:10px; font-size:13px; padding:3px 0; }
  .kv b { color:var(--dim); font-weight:500; min-width:92px; flex:none; }
  .scene { display:flex; gap:10px; align-items:center; width:100%; text-align:left;
           padding:9px 10px; margin-bottom:6px; background:var(--sunk);
           border:1px solid var(--line); border-radius:8px; cursor:pointer; }
  .scene:last-child { margin-bottom:0; }
  .scene:hover { background:var(--hover); }
  .play { width:26px; height:26px; flex:none; border-radius:50%; background:var(--chip);
          display:grid; place-items:center; font-size:10px; }
  .snum { font-size:11px; color:var(--dim); min-width:22px; flex:none; }
  .muted { color:var(--dim); font-size:13px; }
  .disc { padding:8px 10px; margin-bottom:6px; background:var(--sunk);
          border:1px solid var(--line); border-radius:8px; font-size:13px; }
  .disc.on { border-color:var(--sel); }
  .title { display:flex; gap:10px; align-items:flex-start; padding:6px 10px 6px 22px;
           font-size:12.5px; color:#3c3c43; }
  .logline { font:12px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace; padding:2px 0;
             border-bottom:1px solid var(--line); word-break:break-word; }
  .logline.warning { color:var(--warn); }
  .logline.error { color:var(--bad); }
  .note { color:var(--dim); font-size:12px; padding:2px 0; }

  /* Sheets. A dialog is a panel, so it takes the panel colours — every one of
     them was black before, on top of having no .head/.body rule at all, which
     is why the Queue and Ripper sheets arrived as unpadded text on a void. */
  dialog { border:1px solid var(--line); padding:0; background:var(--bg); color:var(--fg);
           max-width:96vw; max-height:94vh; border-radius:12px;
           box-shadow:0 18px 50px rgba(0,0,0,.28); }
  dialog::backdrop { background:rgba(0,0,0,.35); }
  dialog .head { display:flex; align-items:center; justify-content:space-between; gap:12px;
                 padding:12px 16px; border-bottom:1px solid var(--line);
                 background:var(--panel); border-radius:12px 12px 0 0; }
  dialog .body { padding:14px 16px; overflow:auto; max-height:76vh; }
  dialog input[type=search] { border:1px solid var(--line); background:var(--bg); }

  /* Stays dark, deliberately: a picture is what you are looking at, and a
     light frame around it is glare. Same reason the Mac's own player puts its
     chrome on the picture. */
  #lightbox { background:#000; color:#f2f2f2; border-color:#000; }
  .x { background:none; border:none; color:inherit; opacity:.6; font-size:22px; line-height:1;
       cursor:pointer; }
  .x:hover { opacity:1; }
  #lightbox img { display:block; max-width:96vw; max-height:94vh; object-fit:contain; }

  /* Scene Details sheet */
  #sceneDetails .head { justify-content: flex-end; }
  .sdplayer { width:100%; max-width:900px; background:#000; margin-bottom:16px; }
  .sdplayer video { width:100%; max-height:60vh; }
  .sdsource { display:flex; gap:8px; margin-bottom:12px; }
  .sdsource button { padding:5px 12px; border-radius:6px; border:1px solid var(--line);
                     background:var(--card); color:var(--fg); cursor:pointer; font-size:13px; }
  .sdsource button.on { background:var(--sel); border-color:var(--sel); color:#fff; }
  .sdsource button:disabled { opacity:.5; cursor:default; }
  /* A heart, not a button with a heart in it — without the reset it inherits
     the UA's push-button chrome and reads as a grey box. */
  .sdheart { background:none; border:0; padding:2px 4px; font-size:24px; line-height:1;
             color:var(--chip); cursor:pointer; flex:none; }
  .sdheart:hover { color:#d8b0bd; }
  .sdheart.on, .sdheart.on:hover { color:#ff1b6d; }
  .sdinfo { display:flex; gap:12px; margin-bottom:12px; align-items:flex-start; }
  .sdmeta { flex:1; }
  .sdname { font-size:16px; font-weight:600; margin-bottom:6px; }
  .sdrow { display:flex; gap:8px; margin-bottom:4px; font-size:13px; }
  .sdrow b { color:var(--dim); min-width:70px; flex:none; }
  .sdproject { color:var(--sel); cursor:pointer; }
  .sdproject:hover { text-decoration:underline; }

  /* Actions + queue */
  .actions { display:flex; flex-wrap:wrap; gap:8px; margin-bottom:14px; }
  /* An AppKit push button: white face, hairline border, a shadow of one pixel. */
  .btn { font-size:13px; padding:7px 14px; border-radius:8px; border:1px solid #c9c9ce;
         background:#fff; color:var(--fg); cursor:pointer;
         box-shadow:0 1px 1px rgba(0,0,0,.04); }
  .btn:hover:not(:disabled) { background:var(--hover); }
  .btn:disabled { opacity:.45; cursor:default; }
  .btn.primary { background:var(--sel); border-color:var(--sel); color:#fff; }
  .btn.primary:hover:not(:disabled) { background:#0a54bd; }
  .btn.danger { background:#fff; border-color:#dfb3b0; color:var(--bad); }
  .btn.danger:hover:not(:disabled) { background:#fdf0ef; }
  /* Dark on purpose — a toast is a notification over the page, not part of it. */
  .toast { position:fixed; left:50%; transform:translateX(-50%); bottom:22px; z-index:60;
           background:#2a2a2c; color:#f5f5f7; border-radius:9px;
           padding:10px 16px; font-size:13px; max-width:88vw;
           box-shadow:0 8px 26px rgba(0,0,0,.3); }
  .qbtn { position:fixed; right:16px; bottom:16px; z-index:40; border-radius:999px;
          padding:10px 16px; font-size:13px; border:1px solid var(--line); background:#fff;
          color:var(--fg); cursor:pointer; box-shadow:0 6px 20px rgba(0,0,0,.16); }
  .qbtn.busy { background:var(--sel); border-color:var(--sel); color:#fff; }
  /* The bell sits above Queue rather than beside it — on a phone two pills
     side by side reach the middle of the screen and cover the poster. */
  .qbtn.bell { bottom:64px; }
  .nrow { display:flex; gap:10px; align-items:baseline; width:100%; text-align:left;
          padding:9px 10px; margin-bottom:6px; background:var(--sunk);
          border:1px solid var(--line); border-radius:8px; color:inherit; font:inherit;
          cursor:pointer; }
  .nrow:hover { background:var(--hover); }
  .nkind { font-size:11px; color:var(--dim); flex:none; }
  .banner { border:1px solid #e6c68d; background:#fdf6e6; border-radius:8px;
            padding:10px 12px; margin-bottom:12px; font-size:13px; }

  /* Scene Ripper chips — the Mac's rectangles with the chapter's frame on top */
  .chips { display:flex; flex-wrap:wrap; gap:8px; margin:12px 0; }
  .chip { width:118px; padding:0 0 5px; border:2px solid var(--line); border-radius:7px;
          background:#fff; color:inherit; font:inherit; cursor:pointer;
          overflow:hidden; text-align:center; }
  .chip img, .chip .nothumb { width:100%; aspect-ratio:4/3; object-fit:cover;
                              display:block; background:var(--img); }
  /* A scene START is the thing you're looking for, so it gets the colour. */
  .chip.on { border-color:var(--sel); background:#e7f0ff; }
  .chip.off { opacity:.4; }
  .cnum { display:inline-block; font-size:11px; color:var(--dim); margin-top:4px; }
  .chip.on .cnum { color:var(--sel); }
  .cdur { display:block; font-size:10px; color:var(--dim); }
  .cname2 { display:block; font-size:10px; padding:0 4px; overflow:hidden;
            text-overflow:ellipsis; white-space:nowrap; color:var(--dim); }
  .ngroup { font-size:12px; color:var(--dim); margin:12px 0 6px; }
  .ngroup:first-child { margin-top:0; }
  .qjob { padding:10px; margin-bottom:8px; background:var(--sunk);
          border:1px solid var(--line); border-radius:8px; }
  .bar { height:4px; border-radius:2px; background:var(--chip); margin-top:6px;
         overflow:hidden; }
  .bar > i { display:block; height:100%; background:var(--sel); }
  .res { display:block; width:100%; text-align:left; padding:10px 12px; margin-bottom:6px;
         background:var(--sunk); border:1px solid var(--line); border-radius:8px;
         color:var(--fg); font:inherit; cursor:pointer; }
  .res:hover { background:var(--hover); }

  /* Poster swipe deck */
  .deck { position:relative; overflow:hidden; border-radius:10px; touch-action:pan-y; }
  .deck .track { display:flex; transition:transform .28s ease; }
  .deck .track img { width:100%; flex:none; aspect-ratio:.72; object-fit:cover;
                     background:var(--img); display:block; }

  /* Performers mode. Deliberately the SAME row shape as the films above it —
     picture, then a name with one small grey fact under it. It was a centred
     column, which in a list of horizontal rows reads as a different control
     rather than the same list showing something else. */
  .performer-row { display:flex; gap:9px; align-items:center; padding:6px; width:100%;
                   background:none; border:0; color:inherit; font:inherit; text-align:left;
                   cursor:pointer; border-radius:7px; }
  .performer-row:hover { background:var(--hover); }
  .performer-face { width:38px; height:38px; flex:none; border-radius:50%;
                    background:var(--chip); object-fit:cover; display:grid;
                    place-items:center; font-size:18px; }
  .performer-name { font-size:12.5px; }
  .performer-films { font-size:10.5px; color:var(--dim); }
  /* The performer's own page, as a TAP. It was on right-click, mirroring the Mac's
     context menu — which on the device this page exists for is no gesture at
     all, so the link was unreachable exactly where it shipped. */
  .performer-iafd { flex:none; margin-left:auto; padding:4px 7px; border-radius:6px;
                    background:none; border:0; color:var(--sel); font:inherit;
                    font-size:13px; cursor:pointer; }
  .performer-iafd:hover { background:var(--chip); }

  /* DVDs / Performers — one segmented control, the way the Mac's picker reads,
     rather than two buttons that happen to sit together. */
  .seg { display:flex; border:1px solid var(--line); border-radius:7px; overflow:hidden;
         flex:1; }
  .seg button { flex:1; padding:5px 8px; font-size:12px; background:var(--bg); border:0;
                border-right:1px solid var(--line); color:var(--fg); cursor:pointer; }
  .seg button:last-child { border-right:0; }
  .seg button.on { background:var(--sel); color:#fff; }
  .dots3 { flex:none; padding:5px 9px; font-size:13px; border-radius:7px;
           border:1px solid var(--line); background:var(--bg); color:var(--fg);
           cursor:pointer; }
  .dots3:hover { background:var(--hover); }

  /* Favourite Scenes grid. */
  .fav-grid { display:grid; gap:12px; grid-template-columns:repeat(auto-fill, minmax(200px, 1fr));
              margin-bottom:16px; }
  .viacredit { color:var(--dim); font-size:10px; }

  .back { display:none; }
  @media (max-width: 820px) {
    #app { grid-template-columns:1fr; }
    #sidebar { border-right:none; }
    body.viewing #sidebar { display:none; }
    body:not(.viewing) #detail { display:none; }
    .back { display:inline-flex; align-items:center; gap:5px; background:none; border:none;
            color:var(--sel); font-size:14px; cursor:pointer; padding:14px 20px 0; }
    .dhead { grid-template-columns:minmax(0,1fr);
             grid-template-areas:"cover" "meta" "cast";
             gap:14px; padding-top:12px; }
    /* The poster SHRINKS — `narrowHeader` on the Mac does exactly this (150 pt
       of artwork, centred, everything else full width under it). At 92% of a
       phone it was 480 pt tall: a whole screen of artwork before the title,
       and what you came to the page for below all of it. */
    .covercol .deck, .covercol .cover { width:min(190px,52%); margin-inline:auto; }
    .dmeta h2 { font-size:21px; }
  }
</style>
</head>
<body>
<div id="app">
  <div id="sidebar">
    <div class="sbhead">
      <div class="sbtitle"><h1>Library</h1><span class="count" id="count"></span></div>
      <input type="search" id="q" placeholder="Title, performer, 60fps, interlaced…" autocomplete="off">
      <div class="sbrow">
        <select id="sort">
          <option value="name">Name</option>
          <option value="added">Date Added</option>
          <option value="modified">Date Modified</option>
        </select>
        <label class="toggle"><input type="checkbox" id="blur"> Blur</label>
      </div>
      <div class="sbrow">
        <div class="seg">
          <button id="dvdsToggle">DVDs</button>
          <button id="performersToggle">Performers</button>
        </div>
        <button class="dots3" id="favoritesBtn" title="Favourite Scenes">&#8943;</button>
      </div>
    </div>
    <div id="list"></div>
  </div>
  <div id="detail"><div class="empty" id="empty">Loading…</div></div>
</div>

<!-- One playback path, not two. The bare player dialog that used to live here
     went dead the moment play() started opening the scene sheet — and a video
     you can only watch, with no name, no cast and no heart, was the lesser
     half of it anyway. Files-browser videos come through the same sheet. -->
<dialog id="sceneDetails">
  <div class="head"><button class="x" id="sdclose">&times;</button></div>
  <div class="body" id="sdbody" style="max-width:min(900px,88vw)"></div>
</dialog>

<dialog id="lightbox"><img id="lbimg" alt=""></dialog>

<button class="qbtn" id="qbtn">Queue</button>
<button class="qbtn bell" id="bbtn" hidden>&#9873; <span id="bcount"></span></button>

<dialog id="queue">
  <div class="head"><strong>Queue</strong><button class="x" id="qclose">&times;</button></div>
  <div class="body" id="qbody" style="min-width:min(460px,88vw)"></div>
</dialog>

<dialog id="bell">
  <div class="head"><strong>Needs Attention</strong><button class="x" id="bclose">&times;</button></div>
  <div class="body" id="bbody" style="min-width:min(460px,88vw)"></div>
</dialog>

<dialog id="ripper">
  <div class="head"><strong id="rtitle">Scene Ripper</strong><button class="x" id="rclose">&times;</button></div>
  <div class="body" id="rbody" style="width:min(900px,92vw)"></div>
</dialog>

<dialog id="finder">
  <div class="head"><strong id="ftitle">Find Metadata</strong><button class="x" id="fclose">&times;</button></div>
  <div class="body" style="min-width:min(460px,88vw)">
    <div style="display:flex; gap:8px; margin-bottom:12px">
      <input type="search" id="fq" placeholder="Title to search" style="flex:1">
      <button class="btn primary" id="fgo">Search</button>
    </div>
    <div id="fres"><p class="muted">The Mac runs the search with its own browser session, then imports whichever you pick.</p></div>
  </div>
</dialog>

<dialog id="favorites">
  <div class="head"><strong>Favourite Scenes</strong><button class="x" id="favclose">&times;</button></div>
  <div class="body" style="min-width:min(720px,88vw)">
    <div id="favbody"></div>
    <div id="favpager" style="display:flex;justify-content:center;gap:12px;margin-top:12px;align-items:center;"></div>
  </div>
</dialog>

<script>
// The token rides in the URL Settings hands out; every request reuses whatever
// opened this page. Nothing is stored on the device except view preferences.
const token = new URLSearchParams(location.search).get('token') || '';
// `key` because not every route is addressed by path: /headshot takes a NAME,
// since headshots live outside the library and are looked up rather than
// located. Defaulting it keeps every existing caller unchanged.
const api = (route, value, key = 'path') =>
  route + '?token=' + encodeURIComponent(token) +
  (value ? '&' + key + '=' + encodeURIComponent(value) : '');

const esc = s => String(s).replace(/[&<>"]/g,
  c => ({ '&':'&amp;', '<':'&lt;', '>':'&gt;', '"':'&quot;' }[c]));
const size = b => b >= 1e9 ? (b / 1e9).toFixed(1) + ' GB' : Math.round(b / 1e6) + ' MB';
const when = t => t ? new Date(t * 1000).toLocaleDateString() : '';

let projects = [], current = null, coverIndex = 0;

// Explicit lookups, not the implicit id-as-global. `blur` silently resolved to
// window.blur() — a native function — so addEventListener threw, killed the
// rest of the top-level script, and the checkbox quietly did nothing. Same trap
// waits on name, top, length, status.
const el = id => document.getElementById(id);
const q = el('q'), sortSel = el('sort'), blurToggle = el('blur'), countEl = el('count');
const listEl = el('list'), detailEl = el('detail'), emptyEl = el('empty');
const lightbox = el('lightbox'), lbimg = el('lbimg');

blurToggle.checked = localStorage.getItem('blur') === '1';
sortSel.value = localStorage.getItem('sort') || 'name';

async function reload() {
  try {
    const r = await fetch(api('/library'));
    if (!r.ok) throw r.status;
    projects = (await r.json()).projects || [];
    renderList();
    // A link straight to a title works: the list has to exist first, so the
    // route is applied here rather than at parse time.
    applyRoute();
    // Conditions are derived from the same projects that just loaded, so the
    // badge can never disagree with the list under it.
    loadNotices();
  } catch (e) {
    emptyEl.textContent = e === 401
      ? 'Bad token: copy the link again from the Mac.'
      : 'Could not reach the library (' + e + ').';
  }
}
reload();

q.addEventListener('input', renderList);
sortSel.addEventListener('change', () => {
  localStorage.setItem('sort', sortSel.value); renderList();
});
blurToggle.addEventListener('change', () => {
  localStorage.setItem('blur', blurToggle.checked ? '1' : '0'); renderList(); renderDetail();
});

// Same matching rules as DVDProject.matches(term:): the class terms compare
// exactly, because a substring search over the blob false-positives — "poison"
// contains "iso", and a disc summary can name both interlaced and progressive.
function matches(p, term) {
  switch (term) {
    case '60fps': case '30fps':          return p.fpsClass === term;
    case 'interlaced': case 'progressive': return p.scanClass === term;
    case 'iso': case 'video_ts':         return p.sourceTerm === term;
    case 'exported':                     return p.exported;
    case 'needs-mp4':                    return p.awaitingExport;
    case 'no-scenes':                    return !p.scenes.length;
  }
  return [p.title, p.studio, p.collection, (p.performers || []).join(' '),
          (p.tags || []).join(' '), (p.cast || []).join(' ')]
    .join(' ').toLowerCase().includes(term);
}

function visible() {
  const term = q.value.trim().toLowerCase();
  const list = term ? projects.filter(p => matches(p, term)) : projects.slice();
  const key = sortSel.value;
  list.sort((a, b) => key === 'name'
    ? a.title.localeCompare(b.title, undefined, { sensitivity: 'base' })
    : (b[key] || 0) - (a[key] || 0));
  return list;
}

function renderList() {
  const list = visible();
  countEl.textContent = list.length + (list.length === 1 ? ' title' : ' titles');
  const frag = document.createDocumentFragment();
  // Collections group under a heading, the way the Mac sidebar groups them —
  // but only when not searching, or the headings fragment the results.
  const grouping = !q.value.trim() && sortSel.value === 'name';
  let lastGroup = null;
  for (const p of list) {
    const group = grouping ? (p.collection || '') : '';
    if (grouping && group !== lastGroup) {
      lastGroup = group;
      if (group) {
        const h = document.createElement('div');
        h.className = 'group';
        h.textContent = group;
        frag.appendChild(h);
      }
    }
    const row = document.createElement('div');
    row.className = 'row' + (current && current.folder === p.folder ? ' on' : '');
    const thumb = p.cover
      ? '<img class="rthumb' + (blurToggle.checked ? ' blur' : '') + '" loading="lazy" alt="" src="'
        + api('/cover', p.cover) + '">'
      : '<div class="rthumb"></div>';
    row.innerHTML = thumb +
      '<div style="min-width:0"><div class="rname">' + esc(p.title) + '</div>' +
      '<div class="rsub">'
        + (p.organized ? '<span class="rowtick" title="Organized">&#10003;</span> ' : '')
        + esc(subtitle(p)) + '</div></div>';
    row.onclick = () => select(p);
    frag.appendChild(row);
  }
  listEl.replaceChildren(frag);
}

// The Mac's row leads with the YEAR — the one fact that separates two discs
// sharing a title, and the reason its row shows that instead of a truncated
// cast list. What follows it is this page's own addition: on a phone the next
// question after "which of these is it" is "is there anything to play".
function subtitle(p) {
  const bits = [];
  if (p.year) bits.push(String(p.year));
  if (p.scenes.length) bits.push(p.scenes.length + (p.scenes.length === 1 ? ' scene' : ' scenes'));
  else if (p.masters) bits.push(p.masters + ' master' + (p.masters === 1 ? '' : 's') + ' · needs MP4');
  else if (!p.year) bits.push(p.sourceBadge || 'no source');
  return bits.join(' · ');
}

// ---- Routes ----
var pushed = 0;
// The page is one document, so without this the browser's Back button leaves
// the library entirely instead of returning to the list — the only "back" a
// phone user reaches for. A title is #<key>, the list is no hash, and the
// in-page back button calls history.back() so both do exactly the same thing.
// It also makes a title linkable: the token stays in the query string, the
// key lives in the fragment.
function select(p, push) {
  current = p;
  coverIndex = 0;
  document.body.classList.add('viewing');
  renderList();
  renderDetail();
  detailEl.scrollTop = 0;
  const hash = '#' + encodeURIComponent(p.key);
  if (push !== false && location.hash !== hash) {
    pushed++;
    history.pushState({ key: p.key }, '', location.pathname + location.search + hash);
  }
}

/// What the in-page back arrow does. history.back() only if WE put the list
/// behind us — open a title link cold and there is no list entry, so going
/// back would leave the library for whatever the phone was showing before.
function backToList() {
  if (pushed > 0) { pushed--; history.back(); } else { goList(); }
}

/// Back to the list. Pushes only when we're on a title, so repeated taps
/// can't stack empty entries you then have to press Back through.
function goList(push) {
  document.body.classList.remove('viewing');
  if (push !== false && location.hash) {
    pushed++;
    history.pushState({}, '', location.pathname + location.search);
  }
}

/// Apply whatever the URL currently says. Never pushes — this IS the
/// response to a navigation.
function applyRoute() {
  const key = location.hash ? decodeURIComponent(location.hash.slice(1)) : '';
  if (!key) { document.body.classList.remove('viewing'); return; }
  const hit = projects.find(p => p.key === key);
  if (hit) select(hit, false);
  else document.body.classList.remove('viewing');
}

/// `pushed` (declared above) counts entries THIS page created — history.length
/// also counts pages the browser visited before the library was opened.
window.addEventListener('popstate', () => { if (pushed > 0) pushed--; applyRoute(); });

// Clicking a pill drives the search box, exactly like the Mac's pills drive
// viewModel.librarySearch.
function filterBy(term) {
  q.value = term;
  goList();
  // Back to films. The result of tapping a performer IS a list of films, so
  // leaving the segment on Performers left the control describing something
  // other than what was under it — and the search box, which filters films,
  // was then typing into a list of faces.
  setMode('dvds');
}

function pill(label, term, tone) {
  if (!term) return '<span class="pill plain">' + esc(label) + '</span>';
  return '<button class="pill' + (tone ? ' ' + tone : '') + '" data-term="' + esc(term) + '">'
    + esc(label) + '</button>';
}

// ---- Starring ----
// Faces, not a comma-joined line: a heart on the preferred ones, and every
// name a filter. It sits UNDER THE POSTER, where the Mac moved it — a cast
// describes the box, not the work, and beside the title it read as a strip of
// faces attached to nothing.
const FACE_LIMIT = 8;   // ProjectDetailView.castRowLimit — two rows of four

function faces(names, pics, pref) {
  return '<div class="cast">' + names.map(n =>
    '<button class="face" data-cast="' + esc(n) + '" title="' + esc(n) + '">'
    + '<span class="wrap">'
    + (pics.has(n)
        ? '<img class="' + (blurToggle.checked ? 'blur' : '') + '" loading="lazy" alt=""'
          + ' src="' + api('/headshot', n, 'name') + '">'
        : '<span class="noface">&#128100;</span>')
    + (pref.has(n.toLowerCase()) ? '<span class="heart">&#10084;&#65039;</span>' : '')
    + '</span>'
    + '<span class="cname">' + esc(n) + '</span></button>').join('') + '</div>';
}

function starringBox(p) {
  const women = p.cast || [], men = p.alsoStarring || [];
  if (!women.length && !men.length) return '';
  const pics = new Set(p.castPics || []);
  const pref = new Set((p.preferred || []).map(n => n.toLowerCase()));
  let body = faces(women.slice(0, FACE_LIMIT), pics, pref);
  if (women.length > FACE_LIMIT) {
    body += '<details class="more"><summary>+' + (women.length - FACE_LIMIT) + ' more</summary>'
          + faces(women.slice(FACE_LIMIT), pics, pref) + '</details>';
  }
  // The men come AFTER the women, because that is how these credits read —
  // not instead of them. Folded, because the name you are checking is usually
  // one of the women.
  if (men.length) {
    body += '<details class="more"><summary>Also Starring (' + men.length + ')</summary>'
          + faces(men, pics, pref) + '</details>';
  }
  return '<div class="box inline"><div class="boxhead">Starring</div>'
       + '<div class="boxbody">' + body + '</div></div>';
}

function renderDetail() {
  const d = detailEl;
  const p = current;
  if (!p) { d.innerHTML = '<div class="empty">Pick a title.</div>'; return; }

  const art = p.artwork && p.artwork.length ? p.artwork : (p.cover ? [p.cover] : []);
  if (coverIndex >= art.length) coverIndex = 0;

  let pills = '';
  if (p.sourceBadge) pills += pill(p.sourceBadge, p.sourceTerm);
  if (p.fpsClass) pills += pill(p.fpsClass, p.fpsClass, p.fpsClass === '60fps' ? 'green' : '');
  if (p.scanClass) pills += pill(p.scanClass === 'interlaced' ? 'Interlaced' : 'Progressive',
                                 p.scanClass, p.scanClass === 'interlaced' ? 'orange' : '');
  if (p.fieldCadence === 'telecine') pills += pill('Film 24p', '');
  if (p.exported) pills += pill('Exported', 'exported', 'green');
  else if (p.awaitingExport) pills += pill('Needs MP4', 'needs-mp4', 'orange');
  if (p.organized) pills += pill('Organized', '');

  let html = '<button class="back" id="back">&#8249; Library</button><div class="dhead">';
  html += '<div class="covercol">';
  // A swipe deck rather than one <img>: every artwork sits side by side and
  // the track slides, so a drag on a phone moves between them the way a photo
  // gallery does. Tapping still opens the lightbox.
  html += art.length
    ? '<div class="deck" id="deck"><div class="track" id="track">'
      + art.map(a => '<img class="' + (blurToggle.checked ? 'blur' : '') + '" loading="lazy" alt="" src="'
                     + api('/cover', a) + '">').join('')
      + '</div></div>'
    : '<div class="cover"></div>';
  if (art.length > 1) {
    html += '<div class="dots">' + art.map((_, i) =>
      '<button class="dot' + (i === coverIndex ? ' on' : '') + '" data-i="' + i + '"></button>'
    ).join('') + '</div>';
  }
  html += '</div>';
  // Its own grid cell, not a child of the poster column: the two layouts want
  // it in different places relative to the title, and the grid decides which.
  html += '<div class="castcol">' + starringBox(p) + '</div>';
  html += '<div class="dmeta"><h2>' + esc(p.title)
        + (p.organized ? ' <span class="orgtick" title="Folder is organized">&#10003;</span>' : '')
        + '</h2>';
  // Preferred names only. The full cast is in Metadata; this line is for the
  // people being tracked, so it stays short enough to actually read.
  const who = (p.preferred || []).join(', ');
  const rel = [p.year || null, p.studio || null].filter(Boolean).join(' · ');
  if (who) html += '<div class="performers preferred">' + esc(who) + '</div>';
  if (rel) html += '<div class="performers">' + esc(rel) + '</div>';
  html += '<div class="pills">' + pills + '</div>';
  // The Mac's own steps, same names and same work — this page only names the
  // step. But its identity column shows them as a 2x2 of small tiles beside a
  // poster, and a phone stacks them: nine full-width buttons, a whole screen
  // of admin between you and the scenes you opened the title to watch.
  //
  // So the Mac's HIERARCHY is what gets mirrored, not its pixel layout. One
  // prominent action, exactly as there, and the rest folded — with the count
  // on the summary so nothing has silently gone missing.
  const more = [
        '<button class="btn" data-step="tidy">Tidy</button>',
        '<button class="btn" data-step="scan">Scan Disc</button>',
        '<button class="btn" data-step="scrape-all">Scrape All</button>',
        '<button class="btn" id="doFind">Find Metadata'
          + (p.noBreakdown ? ' &#9888;' : '') + '</button>',
        '<button class="btn" data-step="scenes">Detect Scenes</button>',
        '<button class="btn" data-step="rip-all">Rip All Titles</button>',
        '<button class="btn" data-step="rip-title">Rip Main Title</button>',
        '<button class="btn" id="doRipper">Scene Ripper&hellip;</button>',
        p.masters ? '<button class="btn" data-step="encode">Encode ' + p.masters
                    + ' to MP4</button>' : '',
        '<button class="btn" id="doRename">Rename&hellip;</button>',
  ].filter(Boolean);
  html += '<div class="actions">'
        + '<button class="btn primary" data-step="full">Organize</button></div>'
        // Left open when the metadata is the thing that needs doing — the
        // banner above says so, and the button that fixes it would be hidden.
        + '<details class="more"' + (p.noBreakdown || p.metadataIssue ? ' open' : '') + '>'
        + '<summary>Manage (' + more.length + ')</summary>'
        + '<div class="actions">' + more.join('') + '</div></details>';
  html += '</div></div>';   // .dmeta, then .dhead

  // Boxes are built as named pieces and emitted in the MAC'S order — Cast,
  // Source, Scenes, Scene Plan, then the reference material. Same page, same
  // sequence, so a thing you looked at on the Mac is in the same place here.
  // (Named pieces for the swiftc reason too: one expression this wide is what
  // makes it give up with "unable to type-check in reasonable time".)

  // Two banners the Mac shows above everything: things the app worked out and
  // could NOT resolve on its own. A bare warning triangle on a button says
  // something is wrong; this says what, which is the difference between a
  // nag and an instruction.
  let banners = '';
  if (p.metadataIssue) {
    banners += '<div class="banner"><b>Metadata needs you</b>'
             + '<div class="rsub">' + esc(p.metadataIssue) + '</div></div>';
  } else if (p.noBreakdown) {
    banners += '<div class="banner"><b>No scene breakdown</b>'
             + '<div class="rsub">Rip names come from it. Run Find Metadata.</div></div>';
  }

  const sourceBox = '<div class="box"><div class="boxhead">Source</div>'
        + '<div class="boxbody" id="srcbody"><span class="muted">Loading discs…</span></div></div>';

  // Scenes — cards with a frame, like the Mac's SceneRowView. A list of filenames
  // tells you what a scene is CALLED, the thing you least need when you're
  // deciding which one to watch.
  let scenesBox = '<div class="box"><div class="boxhead">Scenes</div><div class="boxbody">';
  if (p.scenes.length) {
    scenesBox += '<div class="scenegrid">' + p.scenes.map((s, i) =>
      // data-path as well as the index: the scene sheet's heart has to find
      // the card behind it to repaint the star, and it knows the path.
      '<button class="scard" data-scene="' + i + '" data-path="' + esc(s.path) + '">'
      + '<img loading="lazy" alt="" class="' + (blurToggle.checked ? 'blur' : '') + '"'
      + ' src="' + api('/scene-thumb', s.path) + '">'
      + '<span class="splay">&#9654;</span>'
      // Both ways a scene is a favourite, drawn identically — that is the Mac's
      // rule, not an oversight: a disc where every scene stars somebody you
      // starred should look like it. Which way it got here is in the tooltip,
      // because only the explicit one can be un-hearted.
      + (s.favourite || s.favouriteVia
         ? '<span class="sfav" title="' + esc(s.favourite ? 'A favourite'
              : 'Stars ' + s.favouriteVia) + '">&#9733;</span>' : '')
      + '<span class="sinfo"><span class="sname">' + esc(s.name) + '</span>'
      + '<span class="rsub">' + size(s.bytes) + '</span></span></button>').join('')
      + '</div>';
  } else if (p.masters) {
    scenesBox += '<div class="muted">' + p.masters + ' lossless master'
      + (p.masters === 1 ? '' : 's') + ' ripped, none encoded to MP4 yet.</div>'
      + '<div class="note">Masters are MKV, which neither this browser nor the iOS app can play.</div>';
  } else {
    scenesBox += '<div class="muted">Nothing ripped yet.</div>';
  }
  scenesBox += '</div></div>';

  // What the Scene Ripper decided, which is what a rip will actually cut.
  // Hidden entirely until loadPlan finds a plan — most discs have none.
  const planBox = '<div class="box" id="planbox" hidden><div class="boxhead">Scene Plan</div>'
        + '<div class="boxbody" id="planbody"></div></div>';

  // Screens/, Pics/, Photos/ — whichever the Mac says holds pictures. Hidden
  // until loadImages finds one, for the same reason as the plan: most projects
  // have none, and an empty box is a section that reads as broken.
  const imagesBox = '<div class="box" id="imgbox" hidden><div class="boxhead" id="imghead">Images</div>'
        + '<div class="boxbody" id="imgbody"></div></div>';

  let breakdownBox = '';
  if (p.breakdown && p.breakdown.length) {
    breakdownBox = '<div class="box"><div class="boxhead">Scene Breakdown</div><div class="boxbody">'
      + p.breakdown.map(s =>
          '<div class="kv"><b>Scene ' + s.number + '</b><span>'
          + esc(s.detail || s.performer) + '</span></div>').join('')
      + '</div></div>';
  }

  // What the header claims and the summary line Scan Disc wrote into
  // metadata.md.
  let metaBox = '';
  if (p.mainTitleVideo || p.discSummary || p.added) {
    metaBox = '<div class="box"><div class="boxhead">Metadata</div><div class="boxbody">'
      + (p.mainTitleVideo ? '<div class="kv"><b>Main title</b><span>' + esc(p.mainTitleVideo) + '</span></div>' : '')
      + (p.fieldCadenceDetail ? '<div class="kv"><b>Measured</b><span>' + esc(p.fieldCadenceDetail) + '</span></div>' : '')
      + (p.discSummary ? '<div class="kv"><b>Disc</b><span>' + esc(p.discSummary) + '</span></div>' : '')
      + (p.added ? '<div class="kv"><b>Added</b><span>' + when(p.added) + '</span></div>' : '')
      + '</div></div>';
  }

  // Files last, as on the Mac. Collapsed until asked for: the listing is an
  // SMB read, and most visits to a title are not about its file layout.
  const filesBox = '<div class="box"><div class="boxhead">Files</div>'
        + '<div class="boxbody"><div id="filetree"></div>'
        + '<button class="btn" id="doFiles">Browse folder</button></div></div>';

  // The MAC'S order, which changed when its detail pane did: Scenes directly
  // under the pills, then what the ripper decided, then the reference material,
  // with Source second-to-last and Files last. Source used to lead — it is a
  // thing you look up occasionally, and it was sitting where the scenes are.
  // Cast is not in this list any more; it is under the poster.
  html += banners + scenesBox + planBox + imagesBox + breakdownBox + sourceBox + metaBox + filesBox;

  d.innerHTML = html;

  const back = document.getElementById('back');
  if (back) back.onclick = backToList;
  // A face filters the library by that performer, exactly as their name pill
  // does on the Mac — the reason you clicked them is to see what else they're in.
  d.querySelectorAll('.face[data-cast]').forEach(b => {
    b.onclick = () => filterBy(b.dataset.cast);
  });
  d.querySelectorAll('.pill[data-term]').forEach(b => {
    b.onclick = () => filterBy(b.dataset.term);
  });
  d.querySelectorAll('.dot').forEach(b => {
    b.onclick = () => { coverIndex = +b.dataset.i; if (window.syncDots) window.syncDots(); };
  });
  wireDeck(art);
  const LABEL = { full: 'Organize', tidy: 'Tidy', scan: 'Scan Disc', scenes: 'Detect Scenes',
                  'rip-all': 'Rip All Titles', 'rip-title': 'Rip Main Title', encode: 'Encode',
                  'scrape-all': 'Scrape All' };
  d.querySelectorAll('[data-step]').forEach(b => {
    b.onclick = () => runStep(b.dataset.step, LABEL[b.dataset.step] || b.dataset.step);
  });
  const fnd = document.getElementById('doFind');
  if (fnd) fnd.onclick = openFinder;
  const ren = document.getElementById('doRename');
  if (ren) ren.onclick = async () => {
    const name = prompt('Rename folder. This drives title, metadata and organize:', p.title);
    if (!name || name === p.title) return;
    try { await post('/step', { key: p.key, step: 'rename', name }); toast('Renamed'); await reload(); }
    catch (e) { toast('Rename failed: ' + e.message, 5000); }
  };
  const fls = document.getElementById('doFiles');
  if (fls) fls.onclick = () => { fls.remove(); renderTree(p); };
  const rip = document.getElementById('doRipper');
  if (rip) rip.onclick = () => openRipper(p);
  loadTitles(p);
  loadPlan(p);
  loadImages(p, '');
  d.querySelectorAll('.scard').forEach((b, i) => {
    const scene = p.scenes[+b.dataset.scene];
    b.dataset.path = scene.path;
    b.onclick = () => play(scene);
  });
}

// ---- Source: discs and their titles ----
// Fetched per project rather than shipped with /library: a scan is lazy, most
// projects have never been read, and 300 chapter lists would be most of a
// megabyte nobody asked for.
const hhmm = s => {
  s = Math.round(s || 0);
  const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), x = s % 60;
  return (h ? h + ':' + String(m).padStart(2, '0') : m) + ':' + String(x).padStart(2, '0');
};

// ---- Images ----
// Screens/, Pics/, Photos/ — the Mac decides which folders those are, this
// draws what it is handed. A flow of same-height thumbnails, never a grid of
// equal cells: see the .imgflow comment for the contact sheet that settled it.

// Split out from the fetch so it can be run against fixtures. A renderer that
// only exists inside an async handler is a renderer nothing can check.
function renderImages(folders, sub) {
  if (!folders || !folders.length) return null;
  const inside = !!sub;
  return folders.map((f, fi) => {
    // Which folder and which picture within it, as two integers. NOT the paths
    // themselves: `esc` does not escape an apostrophe, and this library has
    // filenames with one in — a JSON array of paths in an attribute breaks out
    // of it on the first "Rollin N' Thunder". Indices can't.
    const pics = (f.entries || []).filter(e => !e.dir);
    const tiles = (f.entries || []).map(e => e.dir
      ? '<button class="imgfolder" data-sub="' + esc(e.sub) + '">'
        + '<span style="font-size:18px">&#128193;</span><span>' + esc(e.name) + '</span></button>'
      : '<img loading="lazy" class="imgpic' + (blurToggle.checked ? ' blur' : '')
        + '" alt="' + esc(e.name) + '" title="' + esc(e.name) + '"'
        + ' data-f="' + fi + '" data-i="' + pics.indexOf(e) + '"'
        + ' src="' + api('/cover', e.path) + '">').join('');
    return (inside ? '<button class="imgback" data-sub="">&#8249; Back</button>' : '')
      + (folders.length > 1 || inside ? '<div class="rsub">' + esc(f.name) + '</div>' : '')
      + '<div class="imgflow">' + (tiles || '<span class="muted">Empty</span>') + '</div>';
  }).join('<div style="height:12px"></div>');
}

async function loadImages(p, sub) {
  const box = el('imgbody');
  if (!box) return;
  let d;
  try {
    const r = await fetch(api('/images') + '&key=' + encodeURIComponent(p.key)
                          + (sub ? '&sub=' + encodeURIComponent(sub) : ''));
    if (!r.ok) throw new Error(await r.text());
    d = await r.json();
  } catch (e) { return; }              // no pictures is the common case, not an error
  if (current && current.key !== p.key) return;    // moved on while we waited
  const html = renderImages(d.folders, sub);
  if (!html) return;
  el('imgbox').hidden = false;
  box.innerHTML = html;
  box.querySelectorAll('.imgfolder, .imgback').forEach(b => {
    b.onclick = () => loadImages(p, b.dataset.sub);
  });
  box.querySelectorAll('.imgpic').forEach(img => {
    img.onclick = () => {
      const pics = (d.folders[+img.dataset.f].entries || []).filter(e => !e.dir);
      openLightbox(pics.map(e => e.path), +img.dataset.i);
    };
  });
}

// What a title IS, and the control that changes it — one thing, as on the Mac.
//
// The options are the Mac's list, handed over in the payload. The page does not
// know what a Bonus Scene is or which kinds get ripped; it shows eleven strings
// and posts back whichever one was picked.
function kindPicker(t, kinds) {
  const opts = (kinds || []).map(k =>
    '<option value="' + esc(k.value) + '"' + (k.value === t.kind ? ' selected' : '') + '>'
    + esc(k.label) + '</option>').join('');
  // No options means an old Mac answering a new page. Fall back to the label
  // rather than rendering an empty menu that silently sets nothing.
  if (!opts) return '<span class="pill plain">' + esc(t.kindLabel || t.kind || '') + '</span>';
  return '<select class="kindsel ' + esc(t.kind) + '" data-title="' + t.index
    + '" data-was="' + esc(t.kind) + '" title="What this title is. Changing it changes'
    + ' what its outputs are called, and Ignore hides it.">' + opts + '</select>';
}

async function loadTitles(p) {
  const box = el('srcbody');
  if (!box) return;
  try {
    const r = await fetch(api('/titles') + '&key=' + encodeURIComponent(p.key));
    if (!r.ok) throw new Error(await r.text());
    const d = await r.json();
    if (current && current.key !== p.key) return;   // user moved on while we waited
    if (d.scanning) { box.innerHTML = '<span class="muted">Scanning the disc…</span>'; return; }
    if (!d.discs.length) { box.innerHTML = '<span class="muted">No disc in this folder.</span>'; return; }
    box.innerHTML = d.discs.map((disc, i) => {
      const head = '<div class="disc' + (disc.active ? ' on' : '') + '" data-disc="' + i + '">'
        + '<b>' + esc(disc.name) + '</b> <span class="rsub">' + esc(disc.badge)
        + (disc.scanned ? ' · ' + disc.titles.length + ' title' + (disc.titles.length === 1 ? '' : 's')
                        : ' · not scanned') + '</span></div>';
      const rows = disc.titles.map(t =>
        '<div class="title"' + (t.kind === 'junk' ? ' style="opacity:.55"' : '') + '>'
        + '<span class="snum">' + t.index + (t.index === disc.main ? '★' : '') + '</span>'
        + '<span style="flex:1">' + hhmm(t.duration) + ' · ' + t.chapters + ' chapters'
        // What this title IS, in the Mac's one list — and, as on the Mac, the
        // pill is also the control that changes it. The options come from the
        // Mac too (d.kinds), so adding a kind there adds it here.
        + ' ' + kindPicker(t, d.kinds)
        + (t.roleReason ? '<div class="rsub">' + esc(t.roleReason) + '</div>' : '')
        + (t.chapterNames.length ? '<div class="rsub">' + esc(t.chapterNames.slice(0, 4).join(', ')) + '</div>' : '')
        + '</span></div>').join('');
      return head + (disc.scanned ? rows : '');
    }).join('');
    if (d.error) box.innerHTML += '<div class="note" style="color:var(--warn)">' + esc(d.error) + '</div>';
    box.querySelectorAll('.kindsel').forEach(sel => {
      sel.onchange = async () => {
        const was = sel.dataset.was;
        try {
          await post('/title-kind', { key: p.key, title: sel.dataset.title, kind: sel.value });
          sel.dataset.was = sel.value;
          // Reload rather than repaint one row: Junk changes what a rip will
          // even cover, so the whole disc's answer can move.
          loadTitles(p);
        } catch (e) {
          sel.value = was;          // the Mac refused it; don't show it as done
          toast('Could not set the kind: ' + e.message, 5000);
        }
      };
    });
  } catch (e) {
    box.innerHTML = '<span class="muted">Could not read the disc list.</span>';
  }
}

// ---- Scene Ripper ----
// The Mac's chapter picker, with the same model: a chapter is either a scene
// START or it continues the one before it. Tapping a chip toggles that, the
// Mac saves it to rip-choices.json, and the scene rows below are recomputed
// from the Mac's answer — this page never works a boundary out for itself.
let ripState = { key: null, title: null };

async function openRipper(p, title) {
  ripState.key = p.key;
  ripState.title = title === undefined ? null : title;
  el('rtitle').textContent = 'Scene Ripper: ' + p.title;
  el('rbody').innerHTML = '<span class="muted">Reading chapters…</span>';
  el('ripper').showModal();
  await drawRipper();
}

async function drawRipper() {
  const b = el('rbody');
  let d;
  try {
    const r = await fetch(api('/chapters') + '&key=' + encodeURIComponent(ripState.key)
                          + (ripState.title == null ? '' : '&title=' + ripState.title));
    if (!r.ok) throw new Error(await r.text());
    d = await r.json();
  } catch (e) {
    b.innerHTML = '<span class="muted">Could not read the chapters.</span>';
    return;
  }
  if (!d.scanned) {
    b.innerHTML = '<span class="muted">Scan the disc first. The ripper needs its chapters.</span>';
    return;
  }
  if (!d.chapters.length) { b.innerHTML = '<span class="muted">No chapters on this title.</span>'; return; }
  ripState.title = d.title;

  let h = '<div class="actions">';
  if ((d.titles || []).length > 1) {
    h += '<select id="rtitlesel">' + d.titles.map(t =>
      '<option value="' + t.index + '"' + (t.index === d.title ? ' selected' : '') + '>Title '
      + t.index + ' · ' + hhmm(t.duration) + ' · ' + t.chapters + ' ch</option>').join('') + '</select>';
  }
  h += '<button class="btn" id="rauto">Auto-Detect Scenes</button>'
     + '<button class="btn primary" id="rgo">Rip ' + d.groups.length + ' scene'
     + (d.groups.length === 1 ? '' : 's') + '</button></div>';
  if (!d.thumbsReady) {
    h += '<div class="note">Some chapter frames aren\'t decoded yet. Run Detect Scenes on the '
       + 'Mac to fill them in. Chapters without a frame still work, they just show blank.</div>';
  }

  // Chips. A scene start is marked, and everything after it up to the next
  // start belongs to that scene — the same reading as the Mac's tinted rows.
  h += '<div class="chips">' + d.chapters.map(c =>
    '<button class="chip' + (c.start ? ' on' : '') + (c.ignored ? ' off' : '')
    + '" data-ch="' + c.index + '">'
    + (c.hasThumb
        ? '<img loading="lazy" alt="" class="' + (blurToggle.checked ? 'blur' : '') + '" src="'
          + api('/thumb') + '&key=' + encodeURIComponent(ripState.key)
          + '&title=' + d.title + '&chapter=' + c.index + '">'
        : '<span class="nothumb"></span>')
    + '<span class="cnum">' + c.index + '</span>'
    + '<span class="cdur">' + hhmm(c.duration) + '</span>'
    + (c.name ? '<span class="cname2">' + esc(c.name) + '</span>' : '')
    + '</button>').join('') + '</div>';

  h += d.groups.length
    ? '<div class="ngroup">Scenes</div>' + d.groups.map(g =>
        '<div class="kv"><b>' + esc(g.label) + '</b><span>ch ' + g.from
        + (g.to > g.from ? '&ndash;' + g.to : '') + ' · ' + hhmm(g.duration)
        + (g.performer ? ' · ' + esc(g.performer) : '') + '</span></div>').join('')
    : '<div class="note">No scenes marked. Tap a chapter to start one, or Auto-Detect.</div>';
  b.innerHTML = h;

  b.querySelectorAll('.chip[data-ch]').forEach(x => {
    x.onclick = async () => {
      try {
        await post('/boundary', { key: ripState.key, title: ripState.title, chapter: x.dataset.ch });
        await drawRipper();
      } catch (e) { toast('Could not set that boundary: ' + e.message, 5000); }
    };
  });
  // Only rendered on a multi-title disc, so it may genuinely not be there.
  const sel = el('rtitlesel');
  if (sel) sel.onchange = () => { ripState.title = +sel.value; drawRipper(); };
  el('rauto').onclick = async () => {
    try { await post('/auto-scenes', { key: ripState.key, title: ripState.title }); await drawRipper(); }
    catch (e) { toast(e.message, 5000); }
  };
  el('rgo').onclick = async () => {
    try {
      await post('/rip-scenes', { key: ripState.key, title: ripState.title });
      el('ripper').close();
      toast('Rip queued');
      pollQueue();
    } catch (e) { toast('Could not queue: ' + e.message, 5000); }
  };
}

el('rclose').onclick = () => { el('ripper').close(); reload(); };

// ---- Scene Plan ----
async function loadPlan(p) {
  const box = el('planbody'), wrap = el('planbox');
  if (!box || !wrap) return;
  try {
    const r = await fetch(api('/plan') + '&key=' + encodeURIComponent(p.key));
    if (!r.ok) return;
    const d = await r.json();
    if (current && current.key !== p.key) return;
    if (!d.scenes || !d.scenes.length) return;      // nothing marked up — stay hidden
    wrap.hidden = false;
    box.innerHTML = '<div class="planhead rsub">Title ' + d.title + ' · '
      + d.scenes.length + ' scene' + (d.scenes.length === 1 ? '' : 's')
      + (d.ignored && d.ignored.length ? ' · ' + d.ignored.length + ' chapter(s) ignored' : '')
      + '</div><div class="plan">'
      + d.scenes.map(s =>
          '<div class="pcard">'
          + (s.hasThumb
              ? '<img loading="lazy" alt="" class="' + (blurToggle.checked ? 'blur' : '') + '" src="'
                + api('/thumb') + '&key=' + encodeURIComponent(p.key)
                + '&title=' + d.title + '&chapter=' + s.poster + '">'
              : '<div class="pnothumb">no frame</div>')
          + '<div class="pinfo"><b>' + esc(s.label) + '</b>'
          + '<div class="rsub">ch ' + s.from + (s.to > s.from ? '&ndash;' + s.to : '')
          + ' · ' + hhmm(s.duration) + '</div>'
          + (s.performer ? '<div class="rsub">' + esc(s.performer) + '</div>' : '')
          + '</div></div>').join('')
      + '</div>';
  } catch (e) { /* no plan is the normal case, not an error worth showing */ }
}

// ---- Files: one folder at a time ----
// Which folders are open, and what each of them holds. Keyed by the project so
// walking away and coming back doesn't re-read the share.
let treeOpen = new Set(), treeCache = new Map(), treeKey = null;

const IMG = ['jpg', 'jpeg', 'png', 'webp', 'gif'];
const VID = ['mp4', 'm4v', 'mov'];

async function readDir(key, sub) {
  const id = sub || '';
  if (treeCache.has(id)) return treeCache.get(id);
  const r = await fetch(api('/files') + '&key=' + encodeURIComponent(key)
                        + '&sub=' + encodeURIComponent(sub || ''));
  if (!r.ok) throw new Error(await r.text());
  const d = await r.json();
  treeCache.set(id, d.entries || []);
  return d.entries || [];
}

async function renderTree(p) {
  const box = el('filetree');
  if (!box) return;
  if (treeKey !== p.key) { treeKey = p.key; treeOpen = new Set(); treeCache = new Map(); }
  // Depth-first over the OPEN folders only — closed ones were never read.
  async function rows(sub, depth) {
    let out = [];
    for (const e of await readDir(p.key, sub)) {
      const pad = 'style="padding-left:' + (depth * 14) + 'px"';
      if (e.dir) {
        const open = treeOpen.has(e.sub);
        out.push('<button class="frow" ' + pad + ' data-dir="' + esc(e.sub) + '">'
          + '<span class="fchev">' + (open ? '&#9662;' : '&#9656;') + '</span>'
          + '<span class="fname">' + esc(e.name) + '</span></button>');
        if (open) out = out.concat(await rows(e.sub, depth + 1));
      } else {
        const kind = VID.includes(e.ext) ? 'vid' : IMG.includes(e.ext) ? 'img' : '';
        out.push('<button class="frow' + (kind ? ' act' : '') + '" ' + pad
          + ' data-' + (kind || 'none') + '="' + esc(e.path) + '" data-name="' + esc(e.name) + '">'
          + '<span class="fchev">' + (kind === 'vid' ? '&#9654;' : kind === 'img' ? '&#9635;' : '&#183;') + '</span>'
          + '<span class="fname">' + esc(e.name) + '</span>'
          + '<span class="rsub">' + (e.bytes ? size(e.bytes) : '') + '</span></button>');
      }
    }
    return out;
  }
  box.innerHTML = '<span class="muted">Reading…</span>';
  try {
    const html = (await rows('', 0)).join('');
    if (current && current.key !== p.key) return;
    box.innerHTML = html || '<span class="muted">Empty folder.</span>';
    box.querySelectorAll('.frow[data-dir]').forEach(b => {
      b.onclick = () => {
        const s = b.dataset.dir;
        treeOpen.has(s) ? treeOpen.delete(s) : treeOpen.add(s);
        renderTree(p);
      };
    });
    // An MP4 in any folder plays, and any image opens in the lightbox — the
    // Mac's browser does both, and a file you can't open is a dead row.
    box.querySelectorAll('.frow[data-vid]').forEach(b => {
      b.onclick = () => play({ path: b.dataset.vid, name: b.dataset.name });
    });
    box.querySelectorAll('.frow[data-img]').forEach(b => {
      b.onclick = () => openLightbox([b.dataset.img], 0);
    });
  } catch (e) {
    box.innerHTML = '<span class="muted">Could not read this folder.</span>';
  }
}

// ---- Activity log ----
async function showLog() {
  const b = el('qbody');
  el('queue').showModal();
  b.innerHTML = '<p class="muted">Loading…</p>';
  try {
    const r = await fetch(api('/log'));
    const d = await r.json();
    b.innerHTML = '<div style="margin-bottom:10px"><button class="btn" id="backQueue">← Queue</button></div>'
      + d.entries.slice().reverse().map(e =>
        '<div class="logline ' + e.level + '">' + esc(e.message) + '</div>').join('');
    el('backQueue').onclick = renderQueue;
  } catch (e) { b.innerHTML = '<p class="muted">Log unavailable.</p>'; }
}

// ---------------------------------------------------------------------------
// Remote control. This page decides NOTHING about the work — it names one of
// the Mac's own steps and the Mac runs it exactly as its own button does, then
// reports back through /queue. No layout rules, no naming, no chapter logic
// here, so the two surfaces can't drift into doing the same job differently.
// Mutations are POST so a drive-by page can't fire them with an <img>.
async function post(route, params) {
  const qs = new URLSearchParams({ token, ...params });
  const r = await fetch(route + '?' + qs, { method: 'POST' });
  let body = {};
  try { body = await r.json(); } catch (e) { body = { error: await r.text() }; }
  if (!r.ok) throw new Error(body.error || ('HTTP ' + r.status));
  return body;
}

let toastTimer = null;
function toast(msg, ms = 3200) {
  let el = document.querySelector('.toast');
  if (!el) { el = document.createElement('div'); el.className = 'toast'; document.body.appendChild(el); }
  el.textContent = msg;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => el.remove(), ms);
}

async function runStep(step, label) {
  if (!current) return;
  try {
    await post('/step', { key: current.key, step });
    toast(label + ' started on the Mac');
    pollQueue();
  } catch (e) { toast(label + ' failed: ' + e.message, 5000); }
}

// ---- Queue: what the Mac is doing, and stopping it ----
let queueState = { jobs: [], gathered: 0, steps: {} };
let pollTimer = null;

async function pollQueue() {
  try {
    const r = await fetch(api('/queue'));
    if (!r.ok) return;
    queueState = await r.json();
  } catch (e) { return; }
  const busy = queueState.jobs.length || queueState.gathered
               || Object.keys(queueState.steps || {}).length;
  const qbtn = el('qbtn');
  qbtn.className = 'qbtn' + (busy ? ' busy' : '');
  qbtn.textContent = busy
    ? 'Queue · ' + (queueState.jobs.length || Object.keys(queueState.steps || {}).length)
    : 'Queue';
  if (el('queue').open) renderQueue();
  // Poll faster while something is happening; idle polling every 15s is
  // enough to notice work someone started at the Mac.
  clearTimeout(pollTimer);
  pollTimer = setTimeout(pollQueue, busy ? 2000 : 15000);
}

function renderQueue() {
  const b = el('qbody');
  let h = '';
  const steps = Object.entries(queueState.steps || {});
  if (steps.length) {
    h += steps.map(([key, v]) =>
      '<div class="qjob"><div>' + esc(key.split('/').pop()) + ': ' + esc(v.step) + '</div>'
      + '<div class="bar"><i style="width:' + Math.round((v.progress || 0) * 100) + '%"></i></div></div>'
    ).join('');
  }
  if (queueState.jobs.length) {
    h += queueState.jobs.map(j =>
      '<div class="qjob"><div style="display:flex;gap:8px;align-items:center">'
      + '<span style="flex:1">' + esc(j.name) + '</span>'
      + '<button class="btn danger" data-cancel="' + j.id + '">'
      + (j.running ? 'Stop' : 'Remove') + '</button></div>'
      + '<div class="rsub">' + esc(j.message || '') + '</div>'
      + (j.running ? '<div class="bar"><i style="width:' + Math.round(j.progress * 100) + '%"></i></div>' : '')
      + '</div>').join('');
  }
  if (queueState.gathered) h += '<p class="muted">' + queueState.gathered + ' rip(s) gathered, not started.</p>';
  if (!h) h = '<p class="muted">Idle. Nothing is ripping or encoding.</p>';

  // The backlog is a standing answer about the library, not queued work, so it
  // gets its own block and its own button — folding it into Clear Queue would
  // make Clear mean two different things.
  if (queueState.backlog) {
    h += '<div class="qjob" style="margin-top:12px">'
       + '<div><b>' + queueState.backlog + '</b> waiting on an encode'
       + ' <span class="rsub">(' + queueState.backlogMasters + ' master'
       + (queueState.backlogMasters === 1 ? '' : 's') + ')</span></div>'
       + '<div class="rsub">' + esc((queueState.backlogNames || []).join(', ')) + '</div>'
       + '<div style="margin-top:8px">'
       + '<button class="btn" id="qencode">Encode All</button> '
       + '<button class="btn danger" id="qdismiss">Dismiss All</button></div>'
       + '<div class="note">Dismiss only stops them being counted. No files are deleted — '
       + 'the masters stay where they are.</div></div>';
  }

  h += '<div style="margin-top:12px"><button class="btn" id="qlog">Activity Log</button> '
     + '<button class="btn danger" id="qclear">Clear Queue</button>'
     + '<span class="note" style="margin-left:10px">Anything already running keeps going.</span></div>';
  b.innerHTML = h;
  b.querySelectorAll('[data-cancel]').forEach(btn => {
    btn.onclick = async () => {
      try { await post('/job-cancel', { id: btn.dataset.cancel }); toast('Job stopped'); pollQueue(); }
      catch (e) { toast('Could not stop: ' + e.message, 5000); }
    };
  });
  if (el('qdismiss')) el('qdismiss').onclick = async () => {
    if (!confirm('Stop counting ' + queueState.backlog + ' project(s) as waiting on an encode?\n\n'
                 + 'Nothing is deleted — the MKV masters stay exactly where they are.')) return;
    try {
      const r = await post('/backlog-dismiss', {});
      toast('Dismissed ' + r.dismissed + ' — no files removed');
      pollQueue(); reload();
    } catch (e) { toast('Could not dismiss: ' + e.message, 5000); }
  };
  if (el('qencode')) el('qencode').onclick = async () => {
    try { await post('/step', { key: (projects[0]||{}).key || '', step: 'encode-all' });
          toast('Encoding the backlog on the Mac'); pollQueue(); }
    catch (e) { toast('Could not start: ' + e.message, 5000); }
  };
  el('qlog').onclick = showLog;
  el('qclear').onclick = async () => {
    try { await post('/queue-clear', {}); toast('Queue cleared'); pollQueue(); }
    catch (e) { toast('Could not clear: ' + e.message, 5000); }
  };
}

el('qbtn').onclick = () => { renderQueue(); el('queue').showModal(); };
el('qclose').onclick = () => el('queue').close();

// ---- The bell: what is still true, library-wide ----
// Only NEEDS ATTENTION, not the Mac's Recent half — Recent is a log of what
// this Mac saw in one session, which on a phone that wasn't there reads as
// somebody else's history. Conditions belong to the library, so they mean the
// same thing on both screens. Not dismissible here either: a row leaves when
// the thing is fixed, and a dismissible condition is a lie the panel tells you
// the second time you look at it.
let notices = [];
async function loadNotices() {
  try {
    const r = await fetch(api('/notices'));
    if (!r.ok) return;
    notices = (await r.json()).notices || [];
  } catch (e) { return; }
  const btn = el('bbtn');
  btn.hidden = notices.length === 0;
  el('bcount').textContent = notices.length;
}

function renderNotices() {
  const b = el('bbody');
  if (!notices.length) { b.innerHTML = '<span class="muted">Nothing outstanding.</span>'; return; }
  // Grouped by kind, in the order NoticeBuilder already sorted them — most
  // actionable first. The page does not re-rank; the Mac decided.
  let html = '', last = null;
  for (const n of notices) {
    if (n.kind !== last) {
      last = n.kind;
      const count = notices.filter(x => x.kind === n.kind).length;
      html += '<div class="ngroup"><b>' + esc(n.title) + '</b> · ' + count
            + ' · ' + esc(n.advice) + '</div>';
    }
    html += '<button class="nrow" data-key="' + esc(n.key) + '">'
          + '<span style="flex:1">' + esc(n.project) + '</span>'
          + '<span class="nkind">&#8250;</span></button>';
  }
  b.innerHTML = html;
  b.querySelectorAll('.nrow[data-key]').forEach(x => {
    x.onclick = () => {
      const hit = projects.find(p => p.key === x.dataset.key);
      el('bell').close();
      if (hit) select(hit);
      else toast('That project is no longer in the library');
    };
  });
}

el('bbtn').onclick = () => { renderNotices(); el('bell').showModal(); };
el('bclose').onclick = () => el('bell').close();

// ---- Metadata: the MAC searches, the phone picks ----
// Mirroring the real site into the phone isn't possible — those pages refuse
// to be framed, and the challenge would have to be solved here too. So the Mac
// searches with the browser session that already works and sends back
// candidates; picking one tells the Mac to import it.
el('fclose').onclick = () => el('finder').close();
el('fgo').onclick = runSearch;
el('fq').addEventListener('keydown', e => { if (e.key === 'Enter') runSearch(); });

function openFinder() {
  if (!current) return;
  el('ftitle').textContent = 'Find Metadata — ' + current.title;
  el('fq').value = current.title;
  el('fres').innerHTML = '<p class="muted">Search runs on the Mac.</p>';
  el('finder').showModal();
}

async function runSearch() {
  const box = el('fres');
  box.innerHTML = '<p class="muted">Searching on the Mac…</p>';
  try {
    const r = await post('/metadata-search', { key: current.key, q: el('fq').value });
    if (!r.results.length) { box.innerHTML = '<p class="muted">No matches — try a shorter title.</p>'; return; }
    box.innerHTML = r.results.map((x, i) =>
      '<button class="res" data-i="' + i + '">' + esc(x.title)
      + (x.year ? ' <span class="rsub">(' + x.year + ')</span>' : '') + '</button>').join('');
    box.querySelectorAll('.res').forEach(btn => {
      btn.onclick = async () => {
        const pick = r.results[+btn.dataset.i];
        box.innerHTML = '<p class="muted">Importing ' + esc(pick.title) + ' on the Mac…</p>';
        try {
          await post('/metadata-import', { key: current.key, url: pick.url });
          toast('Metadata imported');
          el('finder').close();
          await reload();
          const again = projects.find(p => p.key === current.key);
          if (again) { current = again; renderDetail(); renderList(); }
        } catch (e) { box.innerHTML = '<p class="muted">Import failed: ' + esc(e.message) + '</p>'; }
      };
    });
  } catch (e) { box.innerHTML = '<p class="muted">Search failed: ' + esc(e.message) + '</p>'; }
}

pollQueue();

// ---- Performers and Favourite Scenes modes ----
let mode = 'dvds';  // 'dvds' or 'performers'
let performers = [];

async function loadPerformers() {
  try {
    const r = await fetch(api('/performers'));
    if (!r.ok) return;
    const d = await r.json();
    performers = d.performers || [];
    renderPerformers();
  } catch (e) { }
}

function renderPerformers() {
  const frag = document.createDocumentFragment();
  for (const p of performers) {
    // A div, not a button, because the person-page link is a button INSIDE it and
    // nesting buttons is invalid — the browser un-nests them and the row
    // stops working.
    const row = document.createElement('div');
    row.className = 'performer-row';
    row.innerHTML = (p.hasHeadshot
        ? '<img class="performer-face' + (blurToggle.checked ? ' blur' : '')
          + '" loading="lazy" alt="" src="' + api('/headshot', p.name, 'name') + '">'
        : '<span class="performer-face">&#128100;</span>')
      + '<div style="min-width:0"><div class="performer-name">' + esc(p.name) + '</div>'
      + '<div class="performer-films">' + p.films
      + (p.films === 1 ? ' film' : ' films') + '</div></div>'
      + (p.iafdLink ? '<button class="performer-iafd" title="View person page">&#8599;</button>' : '');
    row.onclick = () => filterBy(p.name);
    const link = row.querySelector('.performer-iafd');
    if (link) {
      link.onclick = (e) => {
        e.stopPropagation();          // or it filters the library as well
        window.open(p.iafdLink, '_blank', 'noopener');
      };
    }
    frag.appendChild(row);
  }
  listEl.replaceChildren(frag);
  const count = performers.length;
  countEl.textContent = count + (count === 1 ? ' performer' : ' performers');
}

function setMode(newMode) {
  mode = newMode;
  localStorage.setItem('mode', mode);
  el('dvdsToggle').classList.toggle('on', mode === 'dvds');
  el('performersToggle').classList.toggle('on', mode === 'performers');
  if (mode === 'performers') loadPerformers(); else renderList();
}

el('dvdsToggle').onclick = () => setMode('dvds');
el('performersToggle').onclick = () => setMode('performers');
el('favclose').onclick = () => el('favorites').close();

// Whichever mode was left open. setMode does the paint and the load, so this
// is one call rather than a second copy of its body that can drift from it —
// which is how the old one ended up setting a class the CSS no longer used.
setMode(localStorage.getItem('mode') || 'dvds');

// ---- Favourite Scenes ----
let favoritesData = null;
let favoritesPage = 0;

async function loadFavorites(page = 0) {
  try {
    // '&page=', not '?page=' — api() opens the query string with the token,
    // so a second '?' made the value "0?token=…" and every page but the
    // first came back empty. Same shape every other caller here uses.
    const r = await fetch(api('/favorites') + '&page=' + page);
    if (!r.ok) return;
    favoritesData = await r.json();
    favoritesPage = page || 0;
    renderFavorites();
  } catch (e) { }
}

function renderFavorites() {
  const body = el('favbody');
  const pager = el('favpager');

  if (!favoritesData) {
    body.innerHTML = '<p class="muted">Loading…</p>';
    return;
  }

  if (!favoritesData.items.length) {
    body.innerHTML = '<p class="muted">Heart a scene, or star a performer — every scene they are in lands here.</p>';
    pager.innerHTML = '';
    return;
  }

  // Render grid
  let html = '<div class="fav-grid">';
  for (const item of favoritesData.items) {
    // Why it is here. A hearted scene shows the star; one that qualifies
    // because a favourite performer is credited says whose credit did it —
    // that is derived on the Mac and never written, so the page has no other
    // way to explain the row.
    const via = item.via
      ? ' <span class="viacredit">via ' + esc(item.via) + '</span>' : '';
    html += '<button class="scard" data-path="' + esc(item.path) + '">'
      + '<img loading="lazy" alt="" class="' + (blurToggle.checked ? 'blur' : '') + '"'
      + ' src="' + api('/scene-thumb', item.path) + '">'
      + '<span class="splay">&#9654;</span>'
      + (item.starred ? '<span class="sfav">&#9733;</span>' : '')
      + '<span class="sinfo"><span class="sname">' + esc(item.name) + '</span>'
      + '<span class="rsub">' + esc(item.project) + via + '</span></span></button>';
  }
  html += '</div>';
  body.innerHTML = html;

  // Wire up scene cards
  body.querySelectorAll('.scard').forEach(card => {
    card.onclick = () => play({ path: card.dataset.path, name: card.querySelector('.sname').textContent });
  });

  // Render pager
  pager.innerHTML = '';
  if (favoritesData.pageCount > 1) {
    if (favoritesPage > 0) {
      const prev = document.createElement('button');
      prev.className = 'btn';
      prev.textContent = '< Previous';
      prev.onclick = () => loadFavorites(favoritesPage - 1);
      pager.appendChild(prev);
    }
    const info = document.createElement('span');
    info.className = 'toggle';
    info.style.fontSize = '12px';
    info.textContent = 'Page ' + (favoritesPage + 1) + ' of ' + favoritesData.pageCount + ' (' + favoritesData.total + ')';
    pager.appendChild(info);
    if (favoritesPage < favoritesData.pageCount - 1) {
      const next = document.createElement('button');
      next.className = 'btn';
      next.textContent = 'Next >';
      next.onclick = () => loadFavorites(favoritesPage + 1);
      pager.appendChild(next);
    }
  }
}

el('favoritesBtn').onclick = () => {
  loadFavorites(0);
  el('favorites').showModal();
};

// Scene Details sheet: player + metadata + favorites.
// The same scene exists in three copies (disc/master/MP4), and switching between
// them is how you check that the cut you made is the cut you meant — so they are
// all offered whenever they exist, rather than the newest one silently replacing
// the others.
async function play(scene) {
  const sd = el('sceneDetails');
  const sdb = el('sdbody');
  sdb.innerHTML = '<p class="muted">Loading…</p>';
  sd.showModal();
  try {
    const r = await fetch(api('/scene-details', scene.path));
    if (!r.ok) throw new Error(await r.text());
    const data = await r.json();
    renderSceneDetails(data, scene.path);
  } catch (e) {
    sdb.innerHTML = '<p class="muted">Could not load scene details: ' + esc(e.message) + '</p>';
  }
}

function renderSceneDetails(d, path) {
  const sdb = el('sdbody');
  let html = '';

  // Player with source selector
  const hasMP4 = d.hasMP4, hasMaster = d.hasMaster;
  const sources = (hasMP4 ? ['mp4'] : []).concat(hasMaster ? ['master'] : []);
  const defaultSource = hasMP4 ? 'mp4' : 'master';

  html += '<div class="sdplayer">';
  html += '<video id="sdvid" controls playsinline style="width:100%; display:block; background:#000;"></video>';
  html += '</div>';

  if (sources.length > 1) {
    html += '<div class="sdsource">';
    sources.forEach(s => {
      const label = s === 'mp4' ? 'MP4' : 'Master';
      html += '<button class="sdsrc-' + s + (s === defaultSource ? ' on' : '') + '">'
            + label + '</button>';
    });
    html += '</div>';
  }

  // Info row: name + heart
  html += '<div class="sdinfo"><div class="sdmeta">'
       + '<div class="sdname">' + esc(d.name) + '</div>'
       + (d.breakdown ? '<div class="sdrow"><b>Scene ' + d.breakdown.number
         + '</b><span>' + esc(d.breakdown.performer || '') + '</span></div>' : '')
       + '<div class="sdrow"><b>Size</b><span>' + size(d.bytes) + '</span></div>'
       + '<div class="sdrow"><b>Project</b><span class="sdproject" data-key="' + esc(d.projectKey) + '">'
       + esc(d.project) + '</span></div>'
       + '</div>'
       + '<button class="sdheart' + (d.favourite ? ' on' : '') + '" data-path="' + esc(path)
       + '" data-key="' + esc(d.projectKey) + '" title="' + (d.favourite ? 'Remove from' : 'Add to')
       + ' favorites">&#9829;</button></div>';

  sdb.innerHTML = html;

  // Wire up video source. A master is MKV, which no browser opens, so it goes
  // through /stream and the Mac remuxes or transcodes on the way out.
  const sdvid = el('sdvid');
  const loadSource = (source) => {
    const videoPath = source === 'mp4' ? d.mp4Path : d.masterPath;
    // Neither copy playable is a real state — a .mov scene is not an MP4 and
    // has no matching MKV, so both are absent and this used to throw on
    // undefined.endsWith and take the rest of the sheet with it.
    if (!videoPath) return;
    sdvid.src = api(source === 'mp4' ? '/video' : '/stream', videoPath);
    sdvid.play().catch(() => {});
  };
  if (sources.length) loadSource(defaultSource);
  else sdb.querySelector('.sdplayer').innerHTML =
    '<div class="note" style="padding:14px">Nothing here this browser can play.</div>';

  // Wire up source buttons
  sources.forEach(s => {
    const btn = sdb.querySelector('.sdsrc-' + s);
    if (btn) btn.onclick = () => {
      sdb.querySelectorAll('.sdsource button').forEach(b => b.classList.remove('on'));
      btn.classList.add('on');
      loadSource(s);
    };
  });

  // Wire up heart
  const heart = el('sdbody').querySelector('.sdheart');
  if (heart) {
    heart.onclick = async () => {
      const on = !heart.classList.contains('on');
      try {
        await post('/scene-favorite', { key: heart.dataset.key, path, on: String(on) });
        heart.classList.toggle('on');
        heart.title = on ? 'Remove from favorites' : 'Add to favorites';
        // Repaint the card behind the sheet, and the model under it — close
        // the sheet without this and the star you just set is gone, because
        // the next renderDetail redraws from `current.scenes`.
        //
        // Compared, not selected: `esc` escapes HTML entities, not CSS, so a
        // filename with a quote in it would build a broken attribute selector
        // that silently matches nothing.
        if (current) {
          const hit = (current.scenes || []).find(s => s.path === path);
          if (hit) hit.favourite = on;
        }
        detailEl.querySelectorAll('.scard').forEach(card => {
          if (card.dataset.path !== path) return;
          const star = card.querySelector('.sfav');
          if (on && !star) {
            const add = document.createElement('span');
            add.className = 'sfav';
            add.textContent = '★';
            card.appendChild(add);
          } else if (!on && star) {
            star.remove();
          }
        });
      } catch (e) {
        toast('Could not save favorite: ' + e.message, 5000);
      }
    };
  }

  // Wire up project link
  const proj = el('sdbody').querySelector('.sdproject');
  if (proj) {
    proj.onclick = () => {
      el('sceneDetails').close();
      const hit = projects.find(p => p.key === proj.dataset.key);
      if (hit) select(hit);
    };
  }
}

el('sdclose').onclick = () => el('sceneDetails').close();
el('sceneDetails').addEventListener('close', () => {
  const v = el('sdvid');
  if (v) { v.pause(); v.removeAttribute('src'); v.load(); }
});

// Old player still used for Files browser video playback
// Closing the sheet must actually stop the video. Without this the element is
// merely hidden and the audio plays on — and on /stream that also leaves an
// ffmpeg running on the Mac for a film nobody is watching.
el('sceneDetails').addEventListener('close', () => {
  const v = el('sdvid');
  if (!v) return;
  v.pause(); v.removeAttribute('src'); v.load();
});

// Swipe deck for the poster. Drag horizontally to move between artwork; a
// drag that turns out to be mostly vertical is released back to the page so
// the detail pane still scrolls normally under your thumb. A tap (no real
// movement) opens the lightbox.
function wireDeck(art) {
  const deck = el('deck'), track = el('track');
  if (!deck || !track) return;
  const place = (animate) => {
    track.style.transition = animate ? 'transform .28s ease' : 'none';
    track.style.transform = 'translateX(' + (-coverIndex * 100) + '%)';
  };
  place(false);

  let x0 = null, y0 = null, dx = 0, horizontal = null;
  const width = () => deck.clientWidth || 1;

  deck.addEventListener('touchstart', e => {
    x0 = e.touches[0].clientX; y0 = e.touches[0].clientY; dx = 0; horizontal = null;
  }, { passive: true });

  deck.addEventListener('touchmove', e => {
    if (x0 === null) return;
    dx = e.touches[0].clientX - x0;
    const dy = e.touches[0].clientY - y0;
    if (horizontal === null && (Math.abs(dx) > 8 || Math.abs(dy) > 8)) {
      horizontal = Math.abs(dx) > Math.abs(dy);
    }
    if (!horizontal) return;
    e.preventDefault();
    track.style.transition = 'none';
    track.style.transform = 'translateX(' + (-coverIndex * 100 + (dx / width()) * 100) + '%)';
  }, { passive: false });

  const finish = () => {
    if (x0 === null) return;
    if (horizontal && Math.abs(dx) > width() * 0.18) {
      coverIndex = Math.min(art.length - 1, Math.max(0, coverIndex + (dx < 0 ? 1 : -1)));
      syncDots();
    } else if (horizontal === null || Math.abs(dx) < 6) {
      openLightbox(art);           // a tap, not a drag
    }
    place(true);
    x0 = null; horizontal = null; dx = 0;
  };
  deck.addEventListener('touchend', finish);
  deck.addEventListener('touchcancel', finish);
  deck.addEventListener('click', () => { if (x0 === null) openLightbox(art); });

  // Dots stay in sync without a full re-render, so the deck keeps its position.
  window.syncDots = () => {
    document.querySelectorAll('.dot').forEach((d, i) =>
      d.classList.toggle('on', i === coverIndex));
    place(true);
  };
}

// Lightbox with arrow-key paging, same as the Mac's cover lightbox.
let lbArt = [], lbIndex = 0;
// `index` because the Files browser opens ONE image, which is never at
// coverIndex — that's the poster deck's position, and reusing it here opened
// a blank lightbox as soon as you'd paged the covers.
function openLightbox(art, index) {
  lbArt = art; lbIndex = index === undefined ? coverIndex : index;
  lbimg.src = api('/cover', art[lbIndex]);
  lightbox.showModal();
}
lightbox.onclick = () => lightbox.close();
document.addEventListener('keydown', e => {
  if (!lightbox.open || lbArt.length < 2) return;
  if (e.key === 'ArrowRight') lbIndex = (lbIndex + 1) % lbArt.length;
  else if (e.key === 'ArrowLeft') lbIndex = (lbIndex - 1 + lbArt.length) % lbArt.length;
  else return;
  lbimg.src = api('/cover', lbArt[lbIndex]);
});
</script>
</body>
</html>
"""#

    /// Stream a file a phone cannot otherwise play, remuxed or transcoded live.
    ///
    /// Browsers play MP4/H.264 and nothing else that matters here. The masters
    /// are MKV, so on a phone half the library was a dead tap — and the answer
    /// is not to encode them early (that is the whole point of a master) but to
    /// convert on the way out.
    ///
    /// Two costs, and the cheaper one is picked per file:
    ///
    ///   REMUX (`-c copy`) when the video is already H.264 — the container is
    ///   the only problem, and this is nearly free.
    ///
    ///   TRANSCODE otherwise. DVD masters are MPEG-2, so this is the usual
    ///   case: one core, veryfast, and it keeps up with playback comfortably.
    ///
    /// No Content-Length and no seeking: the length is unknown until it ends.
    /// `frag_keyframe+empty_moov` is what makes an MP4 playable as it arrives
    /// rather than only once the index is written at the end — without it a
    /// phone buffers the entire film before showing a frame, if it plays at all.
    private func serveTranscode(_ relative: String?, on conn: NWConnection) {
        guard let relative,
              let url = Self.resolve(relative, expecting: ["mkv", "mp4", "m4v", "mov", "avi", "mpg"])
        else {
            return send(status: "404 Not Found", body: Data("not in the library".utf8),
                        type: "text/plain", on: conn)
        }
        guard let ffmpeg = FFmpegService.findInPath("ffmpeg")?.path else {
            return send(status: "503 Service Unavailable",
                        body: Data("ffmpeg not installed on the Mac".utf8),
                        type: "text/plain", on: conn)
        }

        let copyVideo = Self.isH264(url)
        var args = ["-hide_banner", "-loglevel", "error", "-i", url.path]
        if copyVideo {
            args += ["-c:v", "copy"]
        } else {
            args += ["-c:v", "libx264", "-preset", "veryfast", "-crf", "23",
                     // Phones decode High profile fine; baseline costs quality
                     // for compatibility nothing in this decade needs.
                     "-profile:v", "high", "-level", "4.0",
                     // Interlaced DVD material looks like combing on a phone,
                     // and yadif is cheap next to the encode itself.
                     "-vf", "yadif"]
        }
        // First video and first audio, nothing else. A DVD master carries
        // subtitle and data streams that MP4 cannot hold — the probe of a live
        // stream showed a `bin_data` track riding along, and a phone that
        // can't parse it may refuse the whole file. `?` on the audio so a
        // silent title still streams instead of failing outright.
        // ...and no chapters. Measured, not guessed: the MKV's chapter track
        // is what came out of the stream as a `bin_data` stream, and a phone
        // that cannot parse it may refuse the file entirely. Nothing on the
        // web page navigates a scene by chapter, so it costs nothing to drop.
        args += ["-map", "0:v:0", "-map", "0:a:0?", "-sn", "-dn", "-map_chapters", "-1",
                 "-c:a", "aac", "-b:a", "160k", "-ac", "2",
                 "-movflags", "frag_keyframe+empty_moov+default_base_moof",
                 "-f", "mp4", "pipe:1"]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        // stderr to /dev/null on purpose: nobody reads it, and a pipe nobody
        // drains fills its 64 KB buffer and deadlocks the encoder — which is
        // exactly how the cadence probe hung for an hour.
        process.standardError = FileHandle.nullDevice

        do { try process.run() } catch {
            return send(status: "500 Internal Server Error", body: Data("\(error)".utf8),
                        type: "text/plain", on: conn)
        }

        let head = "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })

        let reader = pipe.fileHandleForReading
        func pump() {
            let chunk = reader.readData(ofLength: 256 * 1024)
            guard !chunk.isEmpty else {
                process.terminate()
                conn.cancel()
                return
            }
            // Chained on completion, not a loop: this is how back-pressure
            // reaches ffmpeg. Read-as-fast-as-possible would buffer a whole
            // film in RAM for a phone that paused after ten seconds.
            conn.send(content: chunk, completion: .contentProcessed { error in
                guard error == nil else {
                    process.terminate()
                    conn.cancel()
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async { pump() }
            })
        }
        DispatchQueue.global(qos: .userInitiated).async { pump() }
    }

    /// Is the video already H.264? Then the container is the only problem and
    /// the stream is a remux rather than an encode.
    private static func isH264(_ url: URL) -> Bool {
        guard let ffprobe = FFmpegService.findInPath("ffprobe")?.path else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffprobe)
        process.arguments = ["-v", "error", "-select_streams", "v:0",
                             "-show_entries", "stream=codec_name",
                             "-of", "default=nw=1:nk=1", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "h264"
    }

    private func send(status: String, body: Data, type: String, on conn: NWConnection,
                      extraHeaders: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\n"
            + "Content-Length: \(body.count)\r\n"
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        head += "Connection: close\r\n\r\n"
        var response = Data(head.utf8)
        response.append(body)
        conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
    }
}
