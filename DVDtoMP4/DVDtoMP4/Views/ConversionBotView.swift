import SwiftUI

struct ConversionBotView: View {
    let state: BotState
    let statusText: String?

    @State private var frame = 0
    @State private var timer: Timer?

    var body: some View {
        VStack(spacing: 4) {
            Text(state.frames[frame % state.frames.count])
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(state.color)
                .frame(height: 80)
                .contentTransition(.numericText())

            if let statusText {
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
        .onAppear { startTimer() }
        .onDisappear { stopTimer() }
        .onChange(of: state) {
            frame = 0
            stopTimer()
            startTimer()
        }
    }

    private func startTimer() {
        guard state.frames.count > 1 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: state.animationSpeed, repeats: true) { _ in
            withAnimation(.easeInOut(duration: 0.2)) {
                frame += 1
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
