// contactsheet — standalone AppKit tool: 4x4 timestamped contact sheet for a video.
//
// Why standalone (not only in the app): the installed ffmpeg lacks drawtext, so
// text must be drawn by AppKit. Compiling this once to build/contactsheet lets
// BOTH the batch script and the app pipeline reuse one composition — and it runs
// headless (off-screen NSBitmapImageRep), so it needs no window/GUI.
//
// Usage: contactsheet <video> [output.png]
//   default output: <video-dir>/<video-stem> - contact.png

import AppKit
import AVFoundation

// MARK: - Tool discovery (bundle-independent; mirrors FFmpegService search order)

func findTool(_ name: String) -> String {
    for p in ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)"]
    where FileManager.default.isExecutableFile(atPath: p) { return p }
    return name
}
let ffmpeg = findTool("ffmpeg")
let ffprobe = findTool("ffprobe")

@discardableResult
func run(_ launch: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: launch)
    p.arguments = args
    // nice: catalog runs alongside encodes; never contend for foreground.
    p.qualityOfService = .utility
    let out = Pipe(); p.standardOutput = out
    p.standardError = Pipe()
    try? p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
}

// MARK: - Args

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write("usage: contactsheet <video> [output.png]\n".data(using: .utf8)!)
    exit(2)
}
let video = URL(fileURLWithPath: args[1])
let output = args.count >= 3
    ? URL(fileURLWithPath: args[2])
    : video.deletingPathExtension().appendingPathExtension("").deletingLastPathComponent()
        .appendingPathComponent(video.deletingPathExtension().lastPathComponent + " - contact.png")

// MARK: - Probe

let durStr = run(ffprobe, ["-v", "error", "-show_entries", "format=duration",
                           "-of", "csv=p=0", video.path]).trimmingCharacters(in: .whitespacesAndNewlines)
guard let duration = Double(durStr), duration > 0 else {
    FileHandle.standardError.write("contactsheet: cannot read duration of \(video.lastPathComponent)\n".data(using: .utf8)!)
    exit(1)
}
let fileBytes = (try? FileManager.default.attributesOfItem(atPath: video.path)[.size] as? Int64) ?? 0

func humanSize(_ bytes: Int64) -> String {
    let f = ByteCountFormatter(); f.countStyle = .file
    return f.string(fromByteCount: bytes)
}
func hhmmss(_ s: Double) -> String {
    let t = Int(s.rounded()); return String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
}
// Parse `key=value` lines from ffprobe default output into a dict.
func probeFields(_ streamArg: [String]) -> [String: String] {
    let out = run(ffprobe, ["-v", "error"] + streamArg + ["-of", "default=noprint_wrappers=1", video.path])
    var d: [String: String] = [:]
    for line in out.split(separator: "\n") {
        let kv = line.split(separator: "=", maxSplits: 1)
        if kv.count == 2 { d[String(kv[0])] = String(kv[1]).trimmingCharacters(in: .whitespaces) }
    }
    return d
}
func mbps(_ raw: String?) -> String? {
    guard let raw, let bits = Double(raw), bits > 0 else { return nil }
    return bits >= 1_000_000 ? String(format: "%.1f Mb/s", bits / 1_000_000)
                             : String(format: "%.0f kb/s", bits / 1000)
}
func fpsStr(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let parts = raw.split(separator: "/")
    if parts.count == 2, let n = Double(parts[0]), let d = Double(parts[1]), d > 0 {
        return String(format: "%.2f fps", n / d)
    }
    return nil
}

let v = probeFields(["-select_streams", "v:0", "-show_entries",
                     "stream=codec_name,profile,width,height,r_frame_rate,bit_rate,display_aspect_ratio,pix_fmt"])
let a = probeFields(["-select_streams", "a:0", "-show_entries",
                     "stream=codec_name,channels,sample_rate,bit_rate"])
let fmt = probeFields(["-show_entries", "format=format_name,bit_rate"])

let resLine = "\(v["width"] ?? "?")x\(v["height"] ?? "?")"

// Video codec line: "H.264 High • 714x480 (119:90) • 59.94 fps • 2.8 Mb/s • yuv420p"
func codecDisplay(_ name: String?) -> String {
    switch name {
    case "h264": return "H.264"; case "hevc": return "H.265"; case "mpeg2video": return "MPEG-2"
    case "mpeg4": return "MPEG-4"; case "av1": return "AV1"; case "vp9": return "VP9"
    default: return name?.uppercased() ?? "?"
    }
}
var videoParts: [String] = [codecDisplay(v["codec_name"])]
if let p = v["profile"] { videoParts[0] += " \(p)" }
var res = resLine
if let dar = v["display_aspect_ratio"], dar != "N/A" { res += " (\(dar))" }
videoParts.append(res)
if let f = fpsStr(v["r_frame_rate"]) { videoParts.append(f) }
if let b = mbps(v["bit_rate"]) ?? mbps(fmt["bit_rate"]) { videoParts.append(b) }
if let pf = v["pix_fmt"] { videoParts.append(pf) }
let videoLine = videoParts.joined(separator: "  •  ")

// Audio line (optional): "AAC 2ch 48.0 kHz 192 kb/s"
var audioLine: String? = nil
if let ac = a["codec_name"] {
    var ap = [codecDisplay(ac) == "?" ? ac.uppercased() : ac.uppercased()]
    if let ch = a["channels"] { ap.append("\(ch)ch") }
    if let sr = Double(a["sample_rate"] ?? "") { ap.append(String(format: "%.1f kHz", sr / 1000)) }
    if let ab = mbps(a["bit_rate"]) { ap.append(ab) }
    audioLine = ap.joined(separator: " ")
}

// MARK: - Extract 16 frames (fast input-seek, one per cell)

let cols = 4, rows = 4, count = cols * rows
let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("cs-\(ProcessInfo.processInfo.processIdentifier)-\(video.lastPathComponent.hashValue)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

var stamps: [Double] = []
var cellImages: [NSImage?] = []
for i in 0..<count {
    // Sample at cell centers so the first frame isn't a black leader and the
    // last isn't the credits tail.
    let ts = duration * (Double(i) + 0.5) / Double(count)
    stamps.append(ts)
    let cell = tmp.appendingPathComponent(String(format: "cell_%02d.png", i))
    run(ffmpeg, ["-hide_banner", "-y", "-ss", String(ts), "-i", video.path,
                 "-frames:v", "1", "-vf", "scale=480:-1", "-q:v", "3", cell.path])
    cellImages.append(NSImage(contentsOf: cell))
}

// MARK: - Compose (header band + grid + per-cell timestamp)

let cellW: CGFloat = 480
let cellH: CGFloat = {
    for img in cellImages where img != nil {
        let s = img!.size; if s.width > 0 { return (cellW * s.height / s.width).rounded() }
    }
    return 360
}()
let pad: CGFloat = 6
let headerH: CGFloat = audioLine == nil ? 108 : 132
let gridW = CGFloat(cols) * cellW + CGFloat(cols + 1) * pad
let gridH = CGFloat(rows) * cellH + CGFloat(rows + 1) * pad
let sheetW = gridW
let sheetH = headerH + gridH

guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(sheetW), pixelsHigh: Int(sheetH),
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
    FileHandle.standardError.write("contactsheet: could not allocate canvas\n".data(using: .utf8)!)
    exit(1)
}
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Background
NSColor(white: 0.08, alpha: 1).setFill()
NSRect(x: 0, y: 0, width: sheetW, height: sheetH).fill()

// AppKit is y-up (origin bottom-left). Header sits at the TOP.
func draw(_ text: String, at p: NSPoint, size: CGFloat, color: NSColor, bold: Bool = false) {
    let attrs: [NSAttributedString.Key: Any] = [
        .font: bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size),
        .foregroundColor: color,
    ]
    (text as NSString).draw(at: p, withAttributes: attrs)
}

// Header text — title, then codec line(s), then size/duration. Drawn top-down.
let headerY = sheetH - headerH
var lineY = sheetH - 38
draw(video.deletingPathExtension().lastPathComponent, at: NSPoint(x: 16, y: lineY),
     size: 26, color: .white, bold: true)
lineY -= 30
draw(videoLine, at: NSPoint(x: 16, y: lineY), size: 17, color: NSColor(white: 0.82, alpha: 1))
if let audioLine {
    lineY -= 24
    draw("Audio: \(audioLine)", at: NSPoint(x: 16, y: lineY), size: 16, color: NSColor(white: 0.7, alpha: 1))
}
lineY -= 24
let container = (fmt["format_name"]?.split(separator: ",").first).map(String.init) ?? "?"
draw("\(humanSize(fileBytes))    •    \(hhmmss(duration))    •    \(container)",
     at: NSPoint(x: 16, y: lineY), size: 16, color: NSColor(white: 0.6, alpha: 1))
_ = headerY

// Grid — row 0 at top
for i in 0..<count {
    let r = i / cols, c = i % cols
    let x = pad + CGFloat(c) * (cellW + pad)
    let yTop = headerY - pad - CGFloat(r) * (cellH + pad)   // top edge of this cell
    let cellRect = NSRect(x: x, y: yTop - cellH, width: cellW, height: cellH)
    if let img = cellImages[i] {
        img.draw(in: cellRect, from: .zero, operation: .copy, fraction: 1.0)
    } else {
        NSColor(white: 0.15, alpha: 1).setFill(); cellRect.fill()
    }
    // Timestamp, bottom-right of the cell, with a shadow plate for legibility.
    let stamp = hhmmss(stamps[i])
    let tsAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.boldSystemFont(ofSize: 20),
        .foregroundColor: NSColor.white,
    ]
    let tsSize = (stamp as NSString).size(withAttributes: tsAttrs)
    let tsOrigin = NSPoint(x: cellRect.maxX - tsSize.width - 8, y: cellRect.minY + 6)
    NSColor(white: 0, alpha: 0.55).setFill()
    NSRect(x: tsOrigin.x - 4, y: tsOrigin.y - 2, width: tsSize.width + 8, height: tsSize.height + 4).fill()
    (stamp as NSString).draw(at: tsOrigin, withAttributes: tsAttrs)
}

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    FileHandle.standardError.write("contactsheet: PNG encode failed\n".data(using: .utf8)!)
    exit(1)
}
do {
    try png.write(to: output)
    print(output.path)
} catch {
    FileHandle.standardError.write("contactsheet: write failed: \(error.localizedDescription)\n".data(using: .utf8)!)
    exit(1)
}
