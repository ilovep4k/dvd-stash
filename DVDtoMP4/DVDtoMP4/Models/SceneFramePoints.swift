import Foundation

/// Where to sample a scene so you can see what is in it.
///
/// A chip is a chapter, so a scene made of one long chapter shows exactly one
/// frame — of its first second, which on a faded-in scene is black. Nine
/// minutes of film represented by one black rectangle is the problem.
///
/// So a scene gets a floor of eight frames. The chapter starts are the
/// markers, because those are the points that MEAN something — they are where
/// a boundary can go and what a right-click acts on — and the gaps between
/// them are filled proportionally to their length. A scene that already has
/// eight or more chapters is left alone: eight is a floor for sparse scenes,
/// never a cap on rich ones, because capping would leave chapters with no chip
/// and therefore no way to categorise them.
enum SceneFramePoints {

    static let target = 8

    struct Point: Equatable, Hashable {
        let chapter: Int
        /// Seconds past that chapter's start.
        let offset: Int
        /// True for the chapter's own first frame — the interactive chip.
        /// False for filler, which is a picture and nothing else.
        let isChapterStart: Bool
    }

    static func points(chapters: [HandBrakeChapter], range: ClosedRange<Int>,
                       target: Int = target) -> [Point] {
        let inScene = chapters.filter { range.contains($0.index) }
            .sorted { $0.index < $1.index }
        guard !inScene.isEmpty else { return [] }

        let starts = inScene.map(\.index).map { Point(chapter: $0, offset: 0, isChapterStart: true) }
        // Enough chapters already: every one keeps its own chip.
        guard inScene.count < target else { return starts }

        // Scene-relative start of each chapter, and where the scene ends.
        var offsets: [Double] = []
        var running = 0.0
        for chapter in inScene {
            offsets.append(running)
            running += chapter.duration
        }
        let sceneEnd = running
        guard sceneEnd > 0 else { return starts }

        // Gaps between markers, last one running to the end of the scene.
        let edges = offsets + [sceneEnd]
        var gaps = zip(edges, edges.dropFirst()).map { ($0, $1, $1 - $0) }
        gaps = gaps.filter { $0.2 > 0 }
        guard !gaps.isEmpty else { return starts }

        // Share the spare slots out by length, so a long chapter gets more
        // frames than a short one instead of every chapter getting the same.
        var extra = target - inScene.count
        let totalGap = gaps.reduce(0) { $0 + $1.2 }
        var allocation = gaps.map { Int((Double(extra) * $0.2 / totalGap).rounded(.down)) }
        // Largest-remainder: hand what rounding dropped to the longest gaps.
        var leftover = extra - allocation.reduce(0, +)
        for index in gaps.indices.sorted(by: { gaps[$0].2 > gaps[$1].2 }) where leftover > 0 {
            allocation[index] += 1
            leftover -= 1
        }
        extra = allocation.reduce(0, +)

        var filler: [Point] = []
        for (index, gap) in gaps.enumerated() {
            let count = allocation[index]
            guard count > 0 else { continue }
            for step in 1...count {
                let position = gap.0 + gap.2 * Double(step) / Double(count + 1)
                if let point = locate(position, in: inScene, offsets: offsets) {
                    filler.append(point)
                }
            }
        }
        return (starts + filler).sorted {
            absolute($0, in: inScene, offsets: offsets) < absolute($1, in: inScene, offsets: offsets)
        }
    }

    /// A scene-relative time back to (chapter, seconds into it).
    private static func locate(_ time: Double, in chapters: [HandBrakeChapter],
                               offsets: [Double]) -> Point? {
        guard let index = offsets.lastIndex(where: { $0 <= time }) else { return nil }
        return Point(chapter: chapters[index].index,
                     offset: max(0, Int(time - offsets[index])),
                     isChapterStart: false)
    }

    private static func absolute(_ point: Point, in chapters: [HandBrakeChapter],
                                 offsets: [Double]) -> Double {
        guard let index = chapters.firstIndex(where: { $0.index == point.chapter }) else { return 0 }
        return offsets[index] + Double(point.offset)
    }
}

#if DEBUG
extension SceneFramePoints {
    static func selfTest() {
        func chapters(_ durations: [Double], from first: Int = 1) -> [HandBrakeChapter] {
            durations.enumerated().map {
                HandBrakeChapter(index: first + $0.offset, startTime: 0,
                                 duration: $0.element, name: nil)
            }
        }

        // The case in the screenshot: one chapter of 9:39, one chip, one black
        // frame. Now eight frames across it.
        let single = points(chapters: chapters([579]), range: 1...1)
        assert(single.count == 8, "\(single.count)")
        assert(single.filter(\.isChapterStart).count == 1, "only the chapter is interactive")
        assert(single.first == Point(chapter: 1, offset: 0, isChapterStart: true))
        assert(single.allSatisfy { $0.chapter == 1 })
        // Spread across the chapter, in order, and never past its end.
        let offsets = single.map(\.offset)
        assert(offsets == offsets.sorted())
        assert(Set(offsets).count == 8, "no duplicate frames")
        assert(offsets.last! < 579)

        // Two chapters: both keep their chips, the rest fills proportionally —
        // the long chapter gets more frames than the short one.
        let pair = points(chapters: chapters([100, 500]), range: 1...2)
        assert(pair.count == 8)
        assert(pair.filter(\.isChapterStart).count == 2)
        assert(pair.filter { $0.chapter == 2 }.count > pair.filter { $0.chapter == 1 }.count)
        // Both chapter starts are present, at offset 0.
        assert(pair.contains(Point(chapter: 1, offset: 0, isChapterStart: true)))
        assert(pair.contains(Point(chapter: 2, offset: 0, isChapterStart: true)))

        // Eight or more chapters: left exactly as it was, one chip each, so
        // every chapter stays right-clickable.
        let many = points(chapters: chapters(Array(repeating: 60, count: 12)), range: 1...12)
        assert(many.count == 12)
        assert(many.allSatisfy(\.isChapterStart))

        // Exactly at the floor, also untouched.
        assert(points(chapters: chapters(Array(repeating: 60, count: 8)), range: 1...8).count == 8)

        // A scene in the middle of a title keeps its real chapter numbers.
        let middle = points(chapters: chapters([300, 300], from: 5), range: 5...6)
        assert(Set(middle.map(\.chapter)) == [5, 6])

        // Degenerate input asks for nothing rather than dividing by zero.
        assert(points(chapters: chapters([0]), range: 1...1).count == 1)
        assert(points(chapters: [], range: 1...1).isEmpty)
    }
}
#endif
