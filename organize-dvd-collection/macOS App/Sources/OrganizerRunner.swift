import Foundation

enum OrganizerRunner {
    static func run(folder: URL) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let logger = try RunLogger.make()
            logger.write("Starting organization for: \(folder.path)")
            let accessed = folder.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    folder.stopAccessingSecurityScopedResource()
                }
            }

            guard accessed else {
                logger.write("Folder access was denied by macOS.")
                throw OrganizerRunnerError.folderAccessDenied(logger.url)
            }

            guard let scriptURL = Bundle.main.url(forResource: "organize-dvd", withExtension: "zsh") else {
                logger.write("The bundled organizer script was not found.")
                throw OrganizerRunnerError.scriptMissing(logger.url)
            }

            let requiredResources = ["metadata-scraper.py", "fetch-marketplace-page.applescript"]
            for resource in requiredResources {
                let resourceURL = Bundle.main.resourceURL?.appendingPathComponent(resource)
                guard resourceURL?.isFileURL == true, FileManager.default.fileExists(atPath: resourceURL!.path) else {
                    logger.write("The bundled resource is missing: \(resource)")
                    throw OrganizerRunnerError.resourceMissing(resource, logger.url)
                }
            }

            let process = Process()
            let standardOutput = Pipe()
            let standardError = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = [scriptURL.path, folder.path]
            process.standardOutput = standardOutput
            process.standardError = standardError
            process.environment = ProcessInfo.processInfo.environment.merging([
                "DVD_ORGANIZER_APP_MODE": "1",
                "DVD_ORGANIZER_PRESERVE_SIDECARS": "1",
                "DVD_ORGANIZER_SKIP_LIVE_LOOKUP": "1"
            ], uniquingKeysWith: { _, appValue in appValue })

            logger.write("Running bundled organizer script.")
            try process.run()
            process.waitUntilExit()

            let output = String(data: standardOutput.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let error = String(data: standardError.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if !output.isEmpty {
                logger.write("Standard output:\n\(output)")
            }
            if !error.isEmpty {
                logger.write("Standard error:\n\(error)")
            }
            logger.write("Organizer exited with status \(process.terminationStatus).")

            guard process.terminationStatus == 0 else {
                throw OrganizerRunnerError.executionFailed(error.isEmpty ? output : error, logger.url)
            }
            return output.isEmpty ? "The selected folder did not need changes." : output
        }.value
    }

    static func latestLogURL() -> URL? {
        RunLogger.latestLogURL()
    }
}

enum OrganizerRunnerError: LocalizedError {
    case folderAccessDenied(URL)
    case scriptMissing(URL)
    case resourceMissing(String, URL)
    case executionFailed(String, URL)

    var logURL: URL {
        switch self {
        case let .folderAccessDenied(logURL), let .scriptMissing(logURL), let .resourceMissing(_, logURL), let .executionFailed(_, logURL):
            return logURL
        }
    }

    var errorDescription: String? {
        switch self {
        case .folderAccessDenied:
            return "macOS did not grant access to this folder. Drop or choose it again."
        case .scriptMissing:
            return "The organizer script is missing from the app bundle."
        case let .resourceMissing(resource, _):
            return "The app is missing \(resource). Rebuild the app and try again."
        case let .executionFailed(message, _):
            return message.isEmpty ? "The organizer stopped unexpectedly." : message
        }
    }
}

private final class RunLogger: @unchecked Sendable {
    let url: URL
    private let handle: FileHandle
    private let lock = NSLock()

    private init(url: URL, handle: FileHandle) {
        self.url = url
        self.handle = handle
    }

    deinit {
        try? handle.close()
    }

    static func make() throws -> RunLogger {
        let directory = try logDirectory()
        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = directory.appendingPathComponent("DVD Organizer \(timestamp).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return RunLogger(url: url, handle: try FileHandle(forWritingTo: url))
    }

    static func latestLogURL() -> URL? {
        guard let directory = try? logDirectory() else { return nil }
        return try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.pathExtension == "log" }
            .sorted {
                let left = try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                let right = try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                return (left ?? .distantPast) > (right ?? .distantPast)
            }
            .first
    }

    func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        try? handle.write(contentsOf: Data(line.utf8))
    }

    private static func logDirectory() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = base.appendingPathComponent("DVD Organizer/Logs", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
