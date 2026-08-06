import SwiftUI
import AVKit
import AVFoundation

// VideoFilePlayerView: AVPlayer wrapper that handles MKV and other non-Apple formats
// by remuxing to a temp MP4 via ffmpeg stream copy (no re-encoding, fast).
//
// Why remux instead of VLCKit:
// VLCKit's OpenGL renderer crashes on macOS 14+ (GL_INVALID_OPERATION in vout_helper.c)
// because Apple deprecated OpenGL. AVPlayer is rock-solid but can't play MKV containers.
// The workaround: ffmpeg remuxes MKV→MP4 (stream copy, ~10 seconds for a 4GB file),
// temp file is deleted when the editor closes.
//
// The temp file goes to NSTemporaryDirectory which macOS cleans periodically.
// Only one temp file exists at a time (per editor session).

struct VideoFilePlayerView: NSViewRepresentable {
    let url: URL
    let onTimeUpdate: (Double) -> Void
    let onDurationReady: (Double) -> Void

    @Binding var seekTo: Double?
    @Binding var isPlaying: Bool

    func makeNSView(context: Context) -> AVPlayerView {
        let playerView = AVPlayerView()
        playerView.controlsStyle = .inline
        playerView.showsFullScreenToggleButton = false
        return playerView
    }

    func updateNSView(_ playerView: AVPlayerView, context: Context) {
        let coordinator = context.coordinator

        // Start loading if not already started
        if !coordinator.isLoading && playerView.player == nil {
            coordinator.loadVideo(url: url, into: playerView)
        }

        guard let player = playerView.player else { return }

        // Handle seek
        if let seekTime = seekTo {
            let cmTime = CMTime(seconds: seekTime, preferredTimescale: 600)
            player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
            DispatchQueue.main.async { self.seekTo = nil }
        }

        // Sync play/pause
        if isPlaying && player.rate == 0 {
            player.play()
        } else if !isPlaying && player.rate != 0 {
            player.pause()
        }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: Coordinator) {
        coordinator.cleanup()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onTimeUpdate: onTimeUpdate, onDurationReady: onDurationReady)
    }

    class Coordinator {
        let onTimeUpdate: (Double) -> Void
        let onDurationReady: (Double) -> Void
        var isLoading = false
        private var timeObserver: Any?
        private var tempFileURL: URL?

        init(onTimeUpdate: @escaping (Double) -> Void, onDurationReady: @escaping (Double) -> Void) {
            self.onTimeUpdate = onTimeUpdate
            self.onDurationReady = onDurationReady
        }

        /// Formats that AVPlayer handles natively — no remux needed
        private static let nativeExtensions: Set<String> = ["mp4", "m4v", "mov"]

        func loadVideo(url: URL, into playerView: AVPlayerView) {
            isLoading = true
            let ext = url.pathExtension.lowercased()

            if Self.nativeExtensions.contains(ext) {
                // AVPlayer can handle this directly
                DispatchQueue.main.async {
                    self.attachPlayer(url: url, to: playerView)
                }
            } else {
                // Remux to temp MP4 via ffmpeg (stream copy — fast, no quality loss)
                Task {
                    let tempURL = await self.remux(source: url)
                    await MainActor.run {
                        self.attachPlayer(url: tempURL ?? url, to: playerView)
                    }
                }
            }
        }

        private func attachPlayer(url: URL, to playerView: AVPlayerView) {
            let player = AVPlayer(url: url)
            playerView.player = player

            // Track playback time at 10Hz
            let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
            timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
                self?.onTimeUpdate(time.seconds)
            }

            // Get duration
            Task {
                if let duration = try? await player.currentItem?.asset.load(.duration) {
                    await MainActor.run { [self] in
                        self.onDurationReady(duration.seconds)
                    }
                }
            }
        }

        /// Remux a non-MP4 file to a temp MP4 using ffmpeg stream copy.
        /// Fast (~10s for a 4GB file) because no re-encoding happens.
        private func remux(source: URL) async -> URL? {
            let tempFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("dvd2mp4_\(UUID().uuidString).mp4")

            let ffmpeg: FFmpegService
            do {
                ffmpeg = try FFmpegService()
            } catch {
                ffmpeg = FFmpegService(ffmpegPath: "/opt/homebrew/bin/ffmpeg", ffprobePath: "/opt/homebrew/bin/ffprobe")
            }

            do {
                try await ffmpeg.runFFmpegWithProgress(
                    arguments: ["-i", source.path, "-c", "copy", "-y", tempFile.path]
                ) { _ in }
                self.tempFileURL = tempFile
                return tempFile
            } catch {
                return nil
            }
        }

        func cleanup() {
            if let observer = timeObserver {
                // Can't easily remove without player ref, but observer is invalidated
                // when player is deallocated
                timeObserver = nil
            }
            // Delete temp remuxed file
            if let tempURL = tempFileURL {
                try? FileManager.default.removeItem(at: tempURL)
                tempFileURL = nil
            }
        }

        deinit {
            cleanup()
        }
    }
}
