import Foundation

// Logs are written locally and archived to the library when they go quiet.
//
// Two requirements that pull in opposite directions:
//
//   A log line must never wait on a NAS. It is emitted from the middle of a
//   rip, from a view body, from an error path — the one place a blocking SMB
//   round trip is least excusable. So the writes are local.
//
//   Nothing that costs work should live only on this Mac. A log is the record
//   of what the app did to somebody's library, and it belongs with the library.
//
// The seam is silence. After a minute with no new line, the session is over
// for now, and moving the file costs nothing anyone is waiting for.
//
// The live file is COPIED, not moved. Its FileHandle is open, and a move to
// another volume is a copy plus a delete — the handle would go on writing into
// an unlinked inode and every later line would vanish. Finished logs from
// earlier sessions have no handle and are moved outright.
enum LogArchive {

    enum Action: Equatable {
        case move    // a finished session: nothing holds it open
        case copy    // the live session: still being written to
        case skip    // already archived at this length
    }

    /// What to do with one local log file.
    ///
    /// Pure, because this is the whole decision and it is the part that is
    /// worth being sure about: getting `live` wrong truncates the log you are
    /// currently trying to read.
    static func action(for file: URL, live: URL?, localSize: Int, remoteSize: Int?) -> Action {
        let isLive = live.map { $0.lastPathComponent == file.lastPathComponent } ?? false
        if !isLive { return .move }
        // The live file gets re-copied only when it has actually grown, so an
        // idle app stops touching the network entirely.
        return remoteSize == localSize ? .skip : .copy
    }

    struct Result {
        var moved = 0
        var copied = 0
        var failed: [String] = []

        var didSomething: Bool { moved > 0 || copied > 0 || !failed.isEmpty }
    }

    /// Archive every `.log` in `localDir` to `destination`.
    ///
    /// Blocking, and deliberately not called from the main thread.
    @discardableResult
    static func sync(localDir: URL, live: URL?, to destination: URL) -> Result {
        let fm = FileManager.default
        var result = Result()
        let files = ((try? fm.contentsOfDirectory(at: localDir, includingPropertiesForKeys: [.fileSizeKey],
                                                  options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension == "log" }
        guard !files.isEmpty else { return result }
        try? fm.createDirectory(at: destination, withIntermediateDirectories: true)

        for file in files {
            let target = destination.appendingPathComponent(file.lastPathComponent)
            let localSize = size(of: file, fm: fm) ?? 0
            let remoteSize = size(of: target, fm: fm)

            switch action(for: file, live: live, localSize: localSize, remoteSize: remoteSize) {
            case .skip:
                continue
            case .copy:
                if copy(file, to: target, expecting: localSize, fm: fm) { result.copied += 1 }
                else { result.failed.append(file.lastPathComponent) }
            case .move:
                // Copy, verify the length, and only then drop the local one.
                // A half-written file on a NAS that dropped mid-write must not
                // be the only copy left.
                if copy(file, to: target, expecting: localSize, fm: fm) {
                    try? fm.removeItem(at: file)
                    result.moved += 1
                } else {
                    result.failed.append(file.lastPathComponent)
                }
            }
        }
        return result
    }

    private static func size(of url: URL, fm: FileManager) -> Int? {
        (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
    }

    private static func copy(_ file: URL, to target: URL, expecting: Int, fm: FileManager) -> Bool {
        guard let data = try? Data(contentsOf: file) else { return false }
        do { try data.write(to: target, options: .atomic) } catch { return false }
        return (size(of: target, fm: fm) ?? -1) == data.count && data.count >= expecting
    }
}

#if DEBUG
extension LogArchive {
    static func selfTest() {
        let dir = URL(fileURLWithPath: "/logs", isDirectory: true)
        let live = dir.appendingPathComponent("session_now.log")
        let old = dir.appendingPathComponent("session_yesterday.log")

        // A finished session moves regardless of what is already there — an
        // interrupted archive must be able to finish.
        assert(action(for: old, live: live, localSize: 10, remoteSize: nil) == .move)
        assert(action(for: old, live: live, localSize: 10, remoteSize: 10) == .move)
        // No live file at all (the log was closed) means everything is finished.
        assert(action(for: live, live: nil, localSize: 10, remoteSize: nil) == .move)

        // The live one is copied, never moved: its FileHandle is open and a
        // cross-volume move would leave every later line writing to nothing.
        assert(action(for: live, live: live, localSize: 10, remoteSize: nil) == .copy)
        assert(action(for: live, live: live, localSize: 20, remoteSize: 10) == .copy,
               "a grown live log copies again")
        // ...and skipped when it has not grown, so an idle app is silent on
        // the network rather than re-uploading the same bytes every minute.
        assert(action(for: live, live: live, localSize: 10, remoteSize: 10) == .skip)

        // Identity is by NAME, not by URL: the live handle's URL is built by
        // appendingPathComponent and the listing's comes from
        // contentsOfDirectory, which do not compare equal.
        let listed = URL(fileURLWithPath: "/logs/session_now.log")
        assert(action(for: listed, live: live, localSize: 10, remoteSize: 10) == .skip,
               "the same file reached two ways is still the same file")
    }
}
#endif
