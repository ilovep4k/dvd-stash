import AppKit
import Foundation
import SwiftUI
import WebKit

@MainActor
final class MarketplaceLookupController: NSObject, WKNavigationDelegate {
    private let folder: URL
    private let title: String
    private let onStatus: (String, String) -> Void
    private let onCompletion: (Result<String, Error>) -> Void
    private let webView: WKWebView
    private let lookupStatus = MarketplaceLookupStatus()
    private var window: NSWindow?
    private var loadingProduct = false
    private var confirmationVisible = false

    init(
        folder: URL,
        onStatus: @escaping (String, String) -> Void,
        onCompletion: @escaping (Result<String, Error>) -> Void
    ) {
        self.folder = folder
        title = folder.lastPathComponent.components(separatedBy: " - ").first ?? folder.lastPathComponent
        self.onStatus = onStatus
        self.onCompletion = onCompletion

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 520), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
    }

    func show() {
        loadSearch()
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard confirmationVisible else { return }
        confirmationVisible = false
        window?.orderOut(nil)
        report("Confirmation received", "Continuing the Marketplace lookup in the background.")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task {
            await inspectLoadedPage()
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report("Website failed to load", error.localizedDescription)
        MarketplaceLookupLogger.write("Marketplace provisional navigation failed for \(folder.path): \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report("Website failed to load", error.localizedDescription)
        MarketplaceLookupLogger.write("Marketplace navigation failed for \(folder.path): \(error.localizedDescription)")
    }

    private func loadSearch() {
        loadingProduct = false
        report("Searching Adult DVD Marketplace…", "Using an isolated in-app browsing session with no persistent history.")
        let encodedTitle = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? title
        let url = URL(string: "https://www.adultdvdmarketplace.com/xcart/adult_dvd/advanced_search.php?title=\(encodedTitle)")!
        webView.load(URLRequest(url: url))
    }

    private func inspectLoadedPage() async {
        do {
            let ageGate = try await evaluate("document.body.innerText.includes('requires you to read the following statements')") as? Bool ?? false
            if ageGate {
                try await prepareConfirmationPage()
                presentConfirmationWindow()
                return
            }

            if !loadingProduct {
                let productURL = try await evaluate(exactProductScript()) as? String ?? ""
                guard let url = URL(string: productURL), !productURL.isEmpty else {
                    throw MarketplaceLookupError.noExactMatch
                }
                loadingProduct = true
                report("Loading exact product match…", title)
                webView.load(URLRequest(url: url))
                return
            }

            let html = try await evaluate("document.documentElement.outerHTML") as? String ?? ""
            guard !html.isEmpty else {
                throw MarketplaceLookupError.emptyProductPage
            }
            report("Importing Marketplace metadata…", "Saving catalog fields and public cover art without overwriting existing files.")
            let folder = folder
            let output = try await Task.detached(priority: .userInitiated) {
                try MarketplaceImporter.importHTML(html, into: folder)
            }.value
            MarketplaceLookupLogger.write("Imported Marketplace metadata for \(folder.path): \(output)")
            finish(.success(output))
        } catch {
            MarketplaceLookupLogger.write("Marketplace lookup failed for \(folder.path): \(error.localizedDescription)")
            report("Marketplace lookup needs attention", error.localizedDescription)
        }
    }

    private func report(_ title: String, _ detail: String) {
        lookupStatus.title = title
        lookupStatus.detail = detail
        onStatus(title, detail)
    }

    private func prepareConfirmationPage() async throws {
        let script = """
        (() => {
          const style = document.createElement('style');
          style.textContent = 'img, video, picture { visibility: hidden !important; } * { background-image: none !important; }';
          document.head.appendChild(style);
          const normalize = value => (value || '').trim().toLowerCase();
          const enter = [...document.querySelectorAll('a, button, input[type="button"], input[type="submit"]')]
            .find(item => normalize(item.innerText || item.value || item.textContent) === 'enter');
          if (enter) {
            enter.scrollIntoView({ block: 'center' });
            enter.style.outline = '4px solid #0a84ff';
            enter.style.outlineOffset = '4px';
            enter.focus();
          }
          return Boolean(enter);
        })()
        """
        _ = try await evaluate(script)
    }

    private func presentConfirmationWindow() {
        if window == nil {
            let lookupView = MarketplaceLookupView(webView: webView, title: title, status: lookupStatus)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 620),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Marketplace Confirmation"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: lookupView)
            window.center()
            self.window = window
        }
        confirmationVisible = true
        report("Confirmation needed", "Click the highlighted ENTER control once. The window will then hide while lookup continues in the background.")
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func evaluate(_ script: String) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result as Any)
                }
            }
        }
    }

    private func exactProductScript() -> String {
        """
        (() => {
          const wanted = \(String(reflecting: title));
          const normalize = value => value.toLowerCase().replace(/[^a-z0-9]/g, '');
          const link = [...document.querySelectorAll('a[href*="dvd_view_"]')]
            .find(item => normalize(item.textContent) === normalize(wanted));
          return link ? new URL(link.getAttribute('href'), document.baseURI).href : '';
        })()
        """
    }

    private func finish(_ result: Result<String, Error>) {
        window?.close()
        window = nil
        onCompletion(result)
    }
}

private struct MarketplaceLookupView: View {
    let webView: WKWebView
    let title: String
    @ObservedObject var status: MarketplaceLookupStatus

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Private Marketplace Lookup: \(title)")
                        .font(.headline)
                    Text(status.title)
                        .font(.subheadline.weight(.semibold))
                    Text(status.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
            }
            .padding()
            Divider()
            MarketplaceWebView(webView: webView)
        }
    }
}

private final class MarketplaceLookupStatus: ObservableObject {
    @Published var title = "Preparing lookup…"
    @Published var detail = "Opening Adult DVD Marketplace."
}

private struct MarketplaceWebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView {
        webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

private enum MarketplaceLookupError: LocalizedError {
    case noExactMatch
    case emptyProductPage

    var errorDescription: String? {
        switch self {
        case .noExactMatch:
            return "No exact Adult DVD Marketplace product match was found."
        case .emptyProductPage:
            return "The matching Marketplace product page did not return usable HTML."
        }
    }
}

private enum MarketplaceImporter {
    static func importHTML(_ html: String, into folder: URL) throws -> String {
        let accessed = folder.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                folder.stopAccessingSecurityScopedResource()
            }
        }

        guard accessed else {
            throw OrganizerRunnerError.folderAccessDenied(MarketplaceLookupLogger.makeLogURL())
        }
        guard let scraper = Bundle.main.url(forResource: "metadata-scraper", withExtension: "py") else {
            throw OrganizerRunnerError.resourceMissing("metadata-scraper.py", MarketplaceLookupLogger.makeLogURL())
        }

        let pageURL = FileManager.default.temporaryDirectory.appendingPathComponent("dvd-marketplace-\(UUID().uuidString).html")
        defer {
            try? FileManager.default.removeItem(at: pageURL)
        }
        try html.write(to: pageURL, atomically: true, encoding: .utf8)

        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [scraper.path, folder.path, "--marketplace-html", pageURL.path, "--download-artwork"]
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()

        let output = String(data: outputPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let error = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard process.terminationStatus == 0 else {
            throw OrganizerRunnerError.executionFailed(error.isEmpty ? output : error, MarketplaceLookupLogger.makeLogURL())
        }
        return output.isEmpty ? "Marketplace page processed without creating metadata." : output
    }
}

private enum MarketplaceLookupLogger {
    static func makeLogURL() -> URL {
        let directory = try! FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("DVD Organizer/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        return directory.appendingPathComponent("DVD Organizer Marketplace \(timestamp).log")
    }

    static func write(_ message: String) {
        let url = makeLogURL()
        let timestamp = ISO8601DateFormatter().string(from: Date())
        try? "[\(timestamp)] \(message)\n".write(to: url, atomically: true, encoding: .utf8)
    }
}
