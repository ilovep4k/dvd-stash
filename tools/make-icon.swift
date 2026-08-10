import SwiftUI
import AppKit

// Renders the app icon from HeartDiscView — the SAME SwiftUI view the app
// draws as its cover placeholder — into a .iconset folder for iconutil.
// Compiled and run by build-clt.sh, so the Dock mark can never drift from
// the in-app art: there is exactly one drawing of the heart disc.
//
//   swiftc HeartDiscView.swift make-icon.swift -o make-icon
//   ./make-icon <output.iconset>

@main
struct MakeIcon {
    @MainActor
    static func main() {
        guard CommandLine.arguments.count > 1 else {
            FileHandle.standardError.write(Data("usage: make-icon <out.iconset>\n".utf8))
            exit(2)
        }
        let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        // The iconset grid macOS expects: base points × 1x/2x.
        let entries: [(name: String, pixels: Int)] = [
            ("icon_16x16", 16), ("icon_16x16@2x", 32),
            ("icon_32x32", 32), ("icon_32x32@2x", 64),
            ("icon_128x128", 128), ("icon_128x128@2x", 256),
            ("icon_256x256", 256), ("icon_256x256@2x", 512),
            ("icon_512x512", 512), ("icon_512x512@2x", 1024),
        ]
        for entry in entries {
            let side = CGFloat(entry.pixels)
            // ~10% breathing room, matching how macOS icons sit in the grid.
            let renderer = ImageRenderer(content:
                HeartDiscView()
                    .frame(width: side * 0.82, height: side * 0.82)
                    .frame(width: side, height: side))
            renderer.scale = 1
            guard let cg = renderer.cgImage else {
                FileHandle.standardError.write(Data("render failed at \(entry.pixels)px\n".utf8))
                exit(1)
            }
            let rep = NSBitmapImageRep(cgImage: cg)
            guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
            do {
                try png.write(to: outDir.appendingPathComponent("\(entry.name).png"))
            } catch {
                FileHandle.standardError.write(Data("write failed: \(error)\n".utf8))
                exit(1)
            }
        }
    }
}
