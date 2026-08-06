import SwiftUI
import UniformTypeIdentifiers

struct DropZoneView: View {
    @Environment(ConversionViewModel.self) private var viewModel
    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "opticaldisc")
                .font(.system(size: 64))
                .foregroundColor(isTargeted ? .accentColor : .secondary)
                .symbolEffect(.bounce, value: isTargeted)

            Text("Drop ISO files, VIDEO_TS folders, or video files here")
                .font(.title2)
                .foregroundStyle(.secondary)

            Text("MKV, MP4, AVI — video files will be scene-detected and split")
                .font(.caption)
                .foregroundStyle(.tertiary)

            Text("or")
                .font(.caption)
                .foregroundStyle(.tertiary)

            Button("Browse...") {
                viewModel.showOpenPanel()
            }
            .buttonStyle(.bordered)
            .help("Open a file picker to select ISO files or VIDEO_TS folders")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .help("Drag and drop ISO files, VIDEO_TS folders, or video files (MKV, MP4, AVI) to start")
        .background {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(
                    isTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                    style: StrokeStyle(lineWidth: 2, dash: [8, 4])
                )
                .padding(20)
        }
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            viewModel.handleDrop(providers: providers)
            return true
        }
    }


}
