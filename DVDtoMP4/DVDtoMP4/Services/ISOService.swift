import Foundation

enum ISOError: LocalizedError {
    case mountFailed(String)
    case unmountFailed(String)
    case notAnISO
    case videoTSNotFound

    var errorDescription: String? {
        switch self {
        case .mountFailed(let detail):
            "Failed to mount ISO: \(detail)"
        case .unmountFailed(let detail):
            "Failed to unmount: \(detail)"
        case .notAnISO:
            "File is not a valid ISO image"
        case .videoTSNotFound:
            "VIDEO_TS directory not found on disc"
        }
    }
}

actor ISOService {

    /// Mount an ISO image and return the mount point URL.
    func mount(iso: URL) async throws -> URL {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["attach", "-nobrowse", "-plist", iso.path]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errStr = String(data: stderrData, encoding: .utf8) ?? "unknown error"
            throw ISOError.mountFailed(errStr)
        }

        // Parse plist output to find mount point
        guard let plist = try? PropertyListSerialization.propertyList(from: stdoutData, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else {
            throw ISOError.mountFailed("Could not parse hdiutil output")
        }

        // Find the entity with a mount-point
        for entity in entities {
            if let mountPoint = entity["mount-point"] as? String {
                return URL(fileURLWithPath: mountPoint)
            }
        }

        throw ISOError.mountFailed("No mount point found in hdiutil output")
    }

    /// Unmount a previously mounted ISO.
    func unmount(mountPoint: URL) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["detach", mountPoint.path, "-force"]

        let stderrPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe

        try process.run()
        process.waitUntilExit()

        if process.terminationStatus != 0 {
            let errStr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw ISOError.unmountFailed(errStr)
        }
    }

    /// Locate the VIDEO_TS directory within a mount point or folder.
    func findVideoTS(in directory: URL) -> URL? {
        let videoTS = directory.appendingPathComponent("VIDEO_TS")
        if FileManager.default.fileExists(atPath: videoTS.path) {
            return videoTS
        }

        // Check one level deep (some ISOs have the VIDEO_TS inside a subfolder)
        if let contents = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in contents {
                var isDir: ObjCBool = false
                let sub = item.appendingPathComponent("VIDEO_TS")
                if FileManager.default.fileExists(atPath: sub.path, isDirectory: &isDir), isDir.boolValue {
                    return sub
                }
            }
        }

        return nil
    }
}
