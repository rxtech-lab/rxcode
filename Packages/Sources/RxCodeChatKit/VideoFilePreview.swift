import AVKit
import Combine
import SwiftUI

/// File-backed playback for a verified runtime download or a cached attachment.
public struct VideoFilePreview: View {
    private let url: URL
    @State private var player: AVPlayer?
    @State private var failed = false

    public init(url: URL) { self.url = url }

    #if os(macOS)
    private var onCreate: ((AVPlayerView) -> Void)?

    public init(url: URL, onCreate: @escaping (AVPlayerView) -> Void) {
        self.url = url
        self.onCreate = onCreate
    }
    #endif

    public var body: some View {
        Group {
            if failed {
                ContentUnavailableView("Video Unavailable", systemImage: "film",
                    description: Text("This file is damaged or uses an unsupported video format."))
            } else if let player {
                #if os(macOS)
                ChatVideoPlayer(player: player, onCreate: onCreate)
                #else
                ChatVideoPlayer(player: player)
                    .accessibilityIdentifier("video-file-player")
                #endif
            } else {
                ProgressView("Opening video…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            stop()
            failed = false
            guard url.isFileURL else { failed = true; return }
            let asset = AVURLAsset(url: url)
            do {
                guard try await asset.load(.isPlayable),
                      try await !asset.loadTracks(withMediaType: .video).isEmpty else {
                    throw URLError(.cannotDecodeContentData)
                }
                try Task.checkCancellation()
                let item = AVPlayerItem(asset: asset)
                player = AVPlayer(playerItem: item)
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onReceive(player?.currentItem?.publisher(for: \.status).eraseToAnyPublisher()
                   ?? Empty<AVPlayerItem.Status, Never>().eraseToAnyPublisher()) { status in
            if status == .failed { failed = true; stop() }
        }
        .onDisappear { stop() }
    }

    private func stop() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}
