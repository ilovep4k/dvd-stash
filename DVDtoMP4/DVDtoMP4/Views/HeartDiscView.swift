import SwiftUI

// The house placeholder art: a silver DVD shaped like a heart — angular
// silver sheen with a faint rainbow diffraction band (the "data side"),
// concentric grooves, a diagonal light reflection, and the classic center
// hole with a clamp ring. Drawn as vectors so it scales from sidebar thumbs
// to the detail header.
struct HeartDiscView: View {
    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            ZStack {
                // Disc body: silver with a subtle diffraction rainbow.
                HeartShape()
                    .fill(
                        AngularGradient(
                            colors: [
                                Color(white: 0.82), Color(white: 0.68),
                                Color(red: 0.78, green: 0.72, blue: 0.86),
                                Color(white: 0.88),
                                Color(red: 0.70, green: 0.80, blue: 0.84),
                                Color(white: 0.62), Color(white: 0.82),
                            ],
                            center: .center
                        )
                    )

                // Concentric data grooves, clipped to the heart.
                ZStack {
                    ForEach(1..<7) { ring in
                        Circle()
                            .stroke(.white.opacity(0.18), lineWidth: max(0.5, size * 0.004))
                            .frame(width: size * 0.16 * CGFloat(ring),
                                   height: size * 0.16 * CGFloat(ring))
                    }
                }
                .clipShape(HeartShape())

                // Diagonal light reflection.
                LinearGradient(
                    colors: [.white.opacity(0.55), .white.opacity(0.0)],
                    startPoint: .topLeading, endPoint: .center
                )
                .clipShape(HeartShape())

                HeartShape()
                    .stroke(Color(white: 0.55).opacity(0.8), lineWidth: max(2, size * 0.024))

                // Center hole + clamp ring.
                Circle()
                    .fill(.background)
                    .frame(width: size * 0.16, height: size * 0.16)
                    .overlay(
                        Circle().stroke(Color(white: 0.6), lineWidth: max(0.5, size * 0.008))
                    )
                    .overlay(
                        Circle()
                            .stroke(Color(white: 0.75), lineWidth: max(0.5, size * 0.02))
                            .padding(size * 0.02)
                    )
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// Upside-down heart: the point at the TOP, the two round lobes at the
/// BOTTOM — per the house style.
struct HeartShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var path = Path()
        // Classic heart, then mirrored vertically about the rect's center.
        path.move(to: CGPoint(x: rect.midX, y: rect.minY + h * 0.98))
        path.addCurve(
            to: CGPoint(x: rect.minX, y: rect.minY + h * 0.30),
            control1: CGPoint(x: rect.midX - w * 0.38, y: rect.minY + h * 0.72),
            control2: CGPoint(x: rect.minX, y: rect.minY + h * 0.56)
        )
        path.addArc(
            center: CGPoint(x: rect.minX + w * 0.25, y: rect.minY + h * 0.30),
            radius: w * 0.25,
            startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false
        )
        path.addArc(
            center: CGPoint(x: rect.minX + w * 0.75, y: rect.minY + h * 0.30),
            radius: w * 0.25,
            startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false
        )
        path.addCurve(
            to: CGPoint(x: rect.midX, y: rect.minY + h * 0.98),
            control1: CGPoint(x: rect.maxX, y: rect.minY + h * 0.56),
            control2: CGPoint(x: rect.midX + w * 0.38, y: rect.minY + h * 0.72)
        )
        path.closeSubpath()
        let flip = CGAffineTransform(translationX: 0, y: 2 * rect.midY)
            .scaledBy(x: 1, y: -1)
        return path.applying(flip)
    }
}

#Preview {
    HeartDiscView()
        .frame(width: 200, height: 200)
        .padding()
}
