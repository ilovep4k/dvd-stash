import SwiftUI

// MarkerTimelineView: Visual timeline with draggable scene markers.
//
// Displays a horizontal bar representing the full video duration. Markers appear as
// vertical lines with colored handles. The red playhead shows current position.
//
// Interactions:
// - Click the timeline bar to seek the video to that position
// - Drag marker handles left/right to reposition scene boundaries
// - Colored segments between markers show the extent of each scene

struct MarkerTimelineView: View {
    let session: SceneMarkerSession
    let onSeek: (Double) -> Void

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width

            ZStack(alignment: .leading) {
                // Background track
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.secondary.opacity(0.2))
                    .frame(height: 8)
                    .frame(maxWidth: .infinity)
                    .offset(y: -15)

                // Colored segments between markers
                ForEach(Array(session.segments.enumerated()), id: \.element.marker.id) { _, segment in
                    let startX = xPosition(for: segment.start, in: width)
                    let endX = xPosition(for: segment.end, in: width)
                    let segWidth = max(0, endX - startX)

                    Rectangle()
                        .fill(segmentColor(for: segment.marker.type).opacity(0.3))
                        .frame(width: segWidth, height: 8)
                        .offset(x: startX + segWidth / 2 - width / 2, y: -15)
                }

                // Playhead — red vertical line showing current position
                Rectangle()
                    .fill(Color.red)
                    .frame(width: 2, height: 40)
                    .offset(x: xPosition(for: session.currentTime, in: width) - width / 2, y: -10)

                // Markers
                ForEach(session.sortedMarkers) { marker in
                    let x = xPosition(for: marker.timestamp, in: width)

                    VStack(spacing: 1) {
                        // Drag handle
                        Image(systemName: "arrowtriangle.down.fill")
                            .font(.system(size: 10))
                            .foregroundColor(markerColor(for: marker.type))

                        // Vertical line
                        Rectangle()
                            .fill(markerColor(for: marker.type))
                            .frame(width: 2, height: 20)

                        // Label (performer name or marker label)
                        Text(marker.performer ?? marker.label)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: 70)
                    }
                    .offset(x: x - width / 2)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                let newTime = timePosition(for: value.location.x + x - 35, in: width)
                                marker.timestamp = max(0, min(session.duration, newTime))
                            }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { location in
                let time = timePosition(for: location.x, in: width)
                onSeek(time)
            }
        }
    }

    private func xPosition(for time: Double, in width: CGFloat) -> CGFloat {
        guard session.duration > 0 else { return 0 }
        return CGFloat(time / session.duration) * width
    }

    private func timePosition(for x: CGFloat, in width: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return max(0, min(session.duration, Double(x / width) * session.duration))
    }

    private func markerColor(for type: MarkerType) -> Color {
        switch type {
        case .intro: .blue
        case .scene: .green
        case .outro: .orange
        }
    }

    private func segmentColor(for type: MarkerType) -> Color {
        markerColor(for: type)
    }
}
