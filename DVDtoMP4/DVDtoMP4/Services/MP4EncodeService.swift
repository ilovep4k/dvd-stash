import Foundation

// Which lossless masters still owe the library an MP4.
//
// This is pure layout arithmetic — no process, no network. The encode itself is
// HandBrakeService's job, driven from ConversionViewModel.runMP4Encode.
//
// Masters live in Source/MKV/ and finished MP4s in Scenes/, so "is this one
// done?" cannot be answered by looking for a sibling file: the two are in
// different folders. Everything here exists to answer it by name instead.
enum MP4EncodeService {

    /// Masters that still need an MP4, oldest name first.
    static func pending(in masters: URL, finished: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: masters, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "mkv" }
            .filter { mp4(for: $0, finished: finished) == nil }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// The MP4 for a master: in the finished folder by name, or beside it in the
    /// legacy layout where both shared a folder.
    static func mp4(for master: URL, finished: URL) -> URL? {
        let name = master.deletingPathExtension().lastPathComponent + ".mp4"
        for candidate in [finished.appendingPathComponent(name),
                          master.deletingLastPathComponent().appendingPathComponent(name)]
        where ProjectSnapshot.exists(candidate) {
            return candidate
        }
        return nil
    }

    /// Where this master's MP4 should be written.
    static func destination(for master: URL, finished: URL) -> URL {
        finished.appendingPathComponent(
            master.deletingPathExtension().lastPathComponent + ".mp4")
    }
}
