import Foundation

/// Where the picture actually stops.
///
/// DVD masters in this library carry black margins on all four edges — some
/// from letterboxing, some from the analogue overscan the transfer never
/// trimmed. Guessing at them by eye and typing four numbers is the slow way
/// round; ffmpeg's `cropdetect` filter has measured them on every frame it
/// sees and prints the answer.
///
/// The catch it exists to work around: cropdetect on the FIRST frames of a
/// scene reports the fade-in, which is entirely black, and "the whole frame is
/// a margin" is a technically correct answer that would crop the film to
/// nothing. So the probe starts a little way in and takes the most COMMON
/// verdict across several seconds rather than the last one printed.
enum CropDetector {

    /// Sample this far into the file, in seconds — past any fade-in.
    static let seekSeconds = 30.0
    /// How much video to look at. Long enough to outvote a dark shot.
    static let sampleSeconds = 12.0

    struct Result {
        let crop: SceneCrop
        let width: Int
        let height: Int
    }

    /// Measure the black margins of a video file.
    static func detect(_ file: URL, ffmpeg: FFmpegService) async throws -> Result? {
        let output = try await ffmpeg.runCropDetect(file, seek: seekSeconds,
                                                    duration: sampleSeconds)
        return parse(output)
    }

    /// Read `crop=W:H:X:Y` lines out of ffmpeg's stderr and return the most
    /// frequent one as edge insets.
    ///
    /// Most frequent, not last: cropdetect updates its running answer as the
    /// picture changes, so the final line is whatever the closing shot
    /// happened to be. The mode is the margin the scene actually has.
    static func parse(_ ffmpegOutput: String) -> Result? {
        let pattern = #"crop=(\d+):(\d+):(-?\d+):(-?\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(ffmpegOutput.startIndex..., in: ffmpegOutput)

        var tally: [String: Int] = [:]
        var boxes: [String: (w: Int, h: Int, x: Int, y: Int)] = [:]
        regex.enumerateMatches(in: ffmpegOutput, range: range) { match, _, _ in
            guard let match else { return }
            func value(_ i: Int) -> Int {
                Range(match.range(at: i), in: ffmpegOutput)
                    .flatMap { Int(ffmpegOutput[$0]) } ?? -1
            }
            let (w, h, x, y) = (value(1), value(2), value(3), value(4))
            // cropdetect prints -1 offsets when it has nothing to say yet, and
            // a zero-area box on a frame that is entirely black.
            guard w > 0, h > 0, x >= 0, y >= 0 else { return }
            let key = "\(w):\(h):\(x):\(y)"
            tally[key, default: 0] += 1
            boxes[key] = (w, h, x, y)
        }
        guard let winner = tally.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key,
              let box = boxes[winner] else { return nil }

        // The full frame is the widest box any sample saw: cropdetect reports
        // the KEPT rectangle, never the source size, so it has to be inferred
        // from the extremes rather than assumed to be 720x480.
        let width = boxes.values.map { $0.w + 2 * $0.x }.max() ?? box.w
        let height = boxes.values.map { $0.h + 2 * $0.y }.max() ?? box.h
        let crop = SceneCrop(top: box.y,
                             bottom: max(0, height - box.h - box.y),
                             left: box.x,
                             right: max(0, width - box.w - box.x))
        guard crop.fits(width: width, height: height) else { return nil }
        return Result(crop: crop, width: width, height: height)
    }
}

#if DEBUG
extension CropDetector {
    static func selfTest() {
        // Real shape of ffmpeg -vf cropdetect stderr.
        let output = """
        [Parsed_cropdetect_0 @ 0x1] x1:0 x2:719 y1:0 y2:479 w:720 h:480 x:0 y:0 crop=720:480:0:0
        [Parsed_cropdetect_0 @ 0x1] x1:8 x2:711 y1:6 y2:473 w:704 h:464 x:8 y:8 crop=704:464:8:8
        [Parsed_cropdetect_0 @ 0x1] x1:8 x2:711 y1:6 y2:473 w:704 h:464 x:8 y:8 crop=704:464:8:8
        [Parsed_cropdetect_0 @ 0x1] x1:8 x2:711 y1:6 y2:473 w:704 h:464 x:8 y:8 crop=704:464:8:8
        """
        let result = parse(output)
        assert(result != nil)
        // The MODE wins, not the last line and not the first full-frame one.
        assert(result!.crop == SceneCrop(top: 8, bottom: 8, left: 8, right: 8), "\(result!.crop)")
        assert(result!.width == 720 && result!.height == 480)

        // A wholly black stretch (fade-in) reports nothing usable and must not
        // be mistaken for "crop everything".
        assert(parse("[cropdetect] crop=0:0:-1:-1") == nil)
        assert(parse("no crop lines at all") == nil)

        // Even-number rounding is what HandBrake will accept.
        assert(SceneCrop(top: 7, bottom: 9, left: 3, right: 5).evened
               == SceneCrop(top: 6, bottom: 8, left: 2, right: 4))
        assert(SceneCrop().handBrakeArgument == nil, "no crop means no argument")
        assert(SceneCrop(top: 8, bottom: 8, left: 8, right: 8).handBrakeArgument == "8:8:8:8")
        // ffmpeg wants the kept rectangle, not the insets.
        assert(SceneCrop(top: 8, bottom: 8, left: 8, right: 8)
            .ffmpegFilter(width: 720, height: 480) == "crop=704:464:8:8")
        // A crop that would leave nothing is refused rather than emitted.
        assert(SceneCrop(top: 300, bottom: 300, left: 0, right: 0)
            .ffmpegFilter(width: 720, height: 480) == nil)
        assert(!SceneCrop(top: 300, bottom: 300, left: 0, right: 0)
            .fits(width: 720, height: 480))
    }
}
#endif
