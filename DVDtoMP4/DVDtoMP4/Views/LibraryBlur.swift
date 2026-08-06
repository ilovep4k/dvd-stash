import SwiftUI

/// The one rule for hiding library artwork.
///
/// The eye in the toolbar is a privacy control, and a privacy control with
/// holes in it is worse than none — you believe the screen is safe when it
/// isn't. It had holes: of seventeen places this app draws an image, ELEVEN
/// ignored the setting entirely. The chapter chips in the Scene Ripper, the
/// slide-show candidates, the scene stills, the Images grid, the file preview
/// and the Scene Details header all stayed perfectly legible with the eye shut.
///
/// So there is one modifier and every image showing library content applies
/// it. `.libraryBlur(width:)` rather than a bare `.blur(radius:)` because the
/// radius has to SCALE: 10 points hides a 100 pt thumbnail and leaves a 600 pt
/// still readable, which is the same hole in a smaller form.
///
/// Adding a new image? Call this. That is the whole convention, and the reason
/// it is a named modifier in a file of its own rather than an inline blur —
/// this file is greppable and an inline `.blur` next to an `Image` is not.
extension View {
    /// - Parameter width: the image's rendered width in points. The blur is a
    ///   proportion of it, with a floor so tiny thumbnails still go opaque.
    func libraryBlur(width: CGFloat) -> some View {
        modifier(LibraryBlur(width: width))
    }
}

private struct LibraryBlur: ViewModifier {
    let width: CGFloat
    /// The same UserDefaults key the toolbar eye writes, so one toggle redraws
    /// every image in the app without a notification of its own.
    @AppStorage("blurCovers") private var blurCovers = false

    func body(content: Content) -> some View {
        content.blur(radius: blurCovers ? max(5, width * 0.16) : 0)
    }
}
