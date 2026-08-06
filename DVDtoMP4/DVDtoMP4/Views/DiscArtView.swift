import SwiftUI

/// A DVD as a disc: the cover art (when there is any) masked into a disc with
/// a centre hole, otherwise a plain disc glyph. Used by the Source section's
/// disc row, which drops open into the disc's title list.
struct DiscArtView: View {
    let cover: URL?
    var size: CGFloat = 46

    var body: some View {
        ZStack {
            if let cover, let image = CoverThumbs.thumbnail(for: cover, maxPixel: 128) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .libraryBlur(width: size)
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                Circle()
                    .fill(.quaternary)
                    .frame(width: size, height: size)
                    .overlay(Image(systemName: "opticaldisc")
                        .font(.system(size: size * 0.5))
                        .foregroundStyle(.secondary))
            }
            // The hub — what makes it read as a disc rather than an avatar.
            Circle()
                .fill(.background)
                .frame(width: size * 0.3, height: size * 0.3)
            Circle()
                .stroke(.quaternary, lineWidth: 1)
                .frame(width: size, height: size)
        }
        .frame(width: size, height: size)
    }
}

/// A disc, spinning, for the one operation in this app that is genuinely slow:
/// reading the DVD.
///
/// A plain disc rotating looks perfectly still — it is symmetric — so the part
/// that actually spins is the sheen: one bright arc swept round the rim. Same
/// geometry as `DiscArtView` (rim, hub, ring) so the two read as the same
/// object at rest and in motion.
struct SpinningDisc: View {
    var size: CGFloat = 34

    @State private var spin = false

    var body: some View {
        ZStack {
            Circle().fill(.quaternary)
            Circle()
                .strokeBorder(
                    AngularGradient(colors: [.clear, .accentColor.opacity(0.95), .clear],
                                    center: .center),
                    lineWidth: max(2, size * 0.14))
            Circle()
                .fill(.background)
                .frame(width: size * 0.3, height: size * 0.3)
            Circle().stroke(.quaternary, lineWidth: 1)
        }
        .frame(width: size, height: size)
        .rotationEffect(.degrees(spin ? 360 : 0))
        .animation(.linear(duration: 1.4).repeatForever(autoreverses: false), value: spin)
        .onAppear { spin = true }
    }
}

/// "Loading DVD" — the disc plus what it is doing.
///
/// A hairline `ProgressView` next to grey rectangles says "something is
/// happening"; it does not say "this is a DVD, and it is being read off a
/// disc, which is why it is not instant". The disc is the whole point.
struct LoadingDiscView: View {
    var label: String = "Loading DVD"
    var detail: String?
    var size: CGFloat = 30

    var body: some View {
        HStack(spacing: 9) {
            SpinningDisc(size: size)
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.callout.weight(.medium))
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// The disc, with a play button that fades in under the pointer.
///
/// This is the ONLY way into the disc's own menus. Everything else in the
/// Source section opens a title, and a title starts at the video — the menus,
/// the extras they lead to and the chapter names they show are all skipped.
/// Playing "the disc" and playing "a title off the disc" are different things,
/// so they get different controls.
struct DiscArtPlayButton: View {
    let cover: URL?
    var size: CGFloat = 54
    let play: () -> Void

    @State private var hovering = false

    var body: some View {
        DiscArtView(cover: cover, size: size)
            .overlay {
                if hovering {
                    Circle()
                        .fill(.black.opacity(0.55))
                        .overlay(Image(systemName: "play.fill")
                            .font(.system(size: size * 0.38))
                            .foregroundStyle(.white))
                }
            }
            .contentShape(Circle())
            .onHover { hovering = $0 }
            .onTapGesture(perform: play)
            .help("Play DVD")
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}
