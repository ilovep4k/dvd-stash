#!/usr/bin/env swift
import Foundation
import AppKit

// Re-encode oversized library artwork at medium quality, in place.
//
// The same decision `ImageOptimizer` makes inside the app, run over artwork
// that predates it. Kept as a tool rather than a button because it is a
// ONE-WAY DOOR: these are 6400x4300 flatbed scans of cover sleeves, and the
// 600 DPI detail does not come back. A thing that irreversible should be
// something you type, with a dry run you read first.
//
// Usage:
//   swift tools/optimize-artwork.swift <library-root>            # dry run
//   swift tools/optimize-artwork.swift <library-root> --apply    # do it
//   swift tools/optimize-artwork.swift <root> --apply --project "Tides Ahoy 6"
//
// Guarantees, in the order they matter:
//   - Dry run is the DEFAULT. Nothing is written without --apply.
//   - Never grows a file. An already-compressed JPEG re-encoded usually comes
//     out bigger; those are left exactly as they are.
//   - Verifies the re-encode decodes back at the SAME pixel dimensions before
//     it replaces anything. A truncated or misdecoded result is dropped.
//   - Atomic replace, so an interrupted run cannot leave half a cover.
//   - Never touches .part files (someone's in-flight download), .recycle,
//     @eaDir, or anything under the size floor.

let quality: CGFloat = 0.6          // matches ImageOptimizer.quality
let minSaving = 0.15                // matches ImageOptimizer.minSaving
let sizeFloor: Int64 = 2_000_000    // below this there is nothing worth taking

let args = CommandLine.arguments
guard args.count > 1 else {
    print("usage: optimize-artwork.swift <library-root> [--apply] [--project NAME]")
    exit(2)
}
let root = URL(fileURLWithPath: args[1])
let apply = args.contains("--apply")
let onlyProject: String? = args.firstIndex(of: "--project").flatMap {
    $0 + 1 < args.count ? args[$0 + 1] : nil
}

struct Candidate {
    let url: URL, project: String, before: Int64, after: Int64
    var saved: Int64 { before - after }
}

func mb(_ bytes: Int64) -> String { String(format: "%.1f MB", Double(bytes) / 1_000_000) }

/// Re-encode and verify. Returns the bytes, or nil to leave the file alone.
func reencoded(_ url: URL, before: Int64) -> Data? {
    guard let data = try? Data(contentsOf: url),
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    let rep = NSBitmapImageRep(cgImage: image)
    guard let out = rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
    else { return nil }

    let after = Int64(out.count)
    guard after < before, Double(before - after) / Double(before) >= minSaving else { return nil }

    // Decode what we are about to write. Same pixels, or it does not go in.
    guard let check = CGImageSourceCreateWithData(out as CFData, nil),
          let round = CGImageSourceCreateImageAtIndex(check, 0, nil),
          round.width == image.width, round.height == image.height else {
        FileHandle.standardError.write(
            Data("  ! \(url.lastPathComponent): re-encode failed verification, skipped\n".utf8))
        return nil
    }
    return out
}

let fm = FileManager.default
var candidates: [Candidate] = []

let projects = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                             options: [.skipsHiddenFiles])) ?? [])
    .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }

for project in projects {
    let name = project.lastPathComponent
    if let onlyProject, name != onlyProject { continue }
    guard let walker = fm.enumerator(at: project, includingPropertiesForKeys: [.fileSizeKey],
                                     options: [.skipsHiddenFiles]) else { continue }
    for case let file as URL in walker {
        let last = file.lastPathComponent
        // Someone's in-flight transfer, the bin, and Synology's index.
        if file.pathComponents.contains(where: { $0 == ".recycle" || $0 == "@eaDir" }) { continue }
        if last.hasSuffix(".part") { continue }
        guard ["jpg", "jpeg"].contains(file.pathExtension.lowercased()) else { continue }
        guard let before = (try? file.resourceValues(forKeys: [.fileSizeKey]))
            .flatMap({ $0.fileSize }).map(Int64.init), before >= sizeFloor else { continue }
        guard let out = reencoded(file, before: before) else { continue }
        candidates.append(Candidate(url: file, project: name,
                                    before: before, after: Int64(out.count)))
    }
}

guard !candidates.isEmpty else {
    print("Nothing to do — no JPEG over \(mb(sizeFloor)) has \(Int(minSaving * 100))% to give.")
    exit(0)
}

var byProject: [String: [Candidate]] = [:]
for c in candidates { byProject[c.project, default: []].append(c) }

print(apply ? "APPLYING — this is irreversible\n" : "DRY RUN — nothing will be written\n")
var totalBefore: Int64 = 0, totalAfter: Int64 = 0, written = 0, failed = 0

for name in byProject.keys.sorted() {
    let items = byProject[name]!
    let b = items.reduce(Int64(0)) { $0 + $1.before }
    let a = items.reduce(Int64(0)) { $0 + $1.after }
    totalBefore += b; totalAfter += a
    print("\(name) — \(items.count) file(s), \(mb(b)) → \(mb(a)) (\((b - a) * 100 / b)% off)")
    for c in items {
        print("    \(c.url.lastPathComponent): \(mb(c.before)) → \(mb(c.after))")
        guard apply else { continue }
        // Re-encode again at write time rather than holding 227 images in
        // memory through the whole preview.
        guard let out = reencoded(c.url, before: c.before),
              (try? out.write(to: c.url, options: .atomic)) != nil else {
            print("      ! failed, left as it was"); failed += 1; continue
        }
        written += 1
    }
}

print("\n\(candidates.count) file(s): \(mb(totalBefore)) → \(mb(totalAfter)), "
      + "\(mb(totalBefore - totalAfter)) recovered")
if apply {
    print("written: \(written), failed: \(failed)")
} else {
    print("Re-run with --apply to write. Nothing has been changed.")
}
