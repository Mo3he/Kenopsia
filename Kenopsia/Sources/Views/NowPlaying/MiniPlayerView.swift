import SwiftUI

// MARK: - MiniPlayerView
/// Compact now-playing bar that sits above the tab bar.
struct MiniPlayerView: View {
    /// Room to leave under content so the player doesn't cover it.
    static let clearance: CGFloat = 84

    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.kAccent) var accent

    var body: some View {
        if player.state.status != .stopped {
            HStack(spacing: 14) {
                MiniArtworkView(
                    cacheKey: player.queue.currentTrack?.artworkCacheKey
                        ?? player.state.nowPlayingArtworkCacheKey
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if player.state.status == .playing {
                            Circle()
                                .fill(accent)
                                .frame(width: 5, height: 5)
                        }
                        Text(player.playbackError != nil ? "CAN'T PLAY"
                             : player.state.status == .buffering ? "LOADING"
                             : player.state.status == .paused ? "PAUSED" : "NOW PLAYING")
                            .font(.system(size: 8, weight: .bold))
                            .tracking(1.5)
                            .foregroundStyle(accent)
                    }
                    Text(player.queue.currentTrack?.title ?? "")
                        .font(.system(.subheadline, design: .default).bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let problem = player.playbackError {
                        Text(problem)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    } else {
                        Text((player.queue.currentTrack?.artist ?? "").uppercased())
                            .font(.system(size: 9, weight: .medium))
                            .tracking(0.8)
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 8) {
                    Button { player.togglePlayPause() } label: {
                        Group {
                            if player.state.status == .buffering {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: player.state.status == .playing ? "pause.fill" : "play.fill")
                                    .font(.system(size: 19, weight: .medium))
                            }
                        }
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel(player.state.status == .playing ? "Pause"
                                        : player.state.status == .buffering ? "Loading" : "Play")
                    Button { player.next() } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                            .frame(width: 32, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Next")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    // The text is always white, so the bar has to be dark in light mode too.
                    .fill(Color(white: 0.11))
            }
            .overlay(alignment: .bottom) {
                MiniProgressBar(duration: player.state.durationSeconds)
                .frame(height: 2)
                .padding(.horizontal, 14)
                .padding(.bottom, 7)
            }
            .padding(.horizontal, 10)
            .shadow(color: .black.opacity(0.3), radius: 16, y: 4)
            .onTapGesture { player.showingNowPlaying = true }
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .animation(.spring, value: player.state.status)
        }
    }
}

// MARK: - MiniProgressBar
private struct MiniProgressBar: View {
    @EnvironmentObject var clock: PlaybackClock
    @Environment(\.kAccent) var accent
    let duration: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 2)
                RoundedRectangle(cornerRadius: 1)
                    .fill(accent)
                    .frame(width: max(0, geo.size.width * CGFloat(clock.progress(of: duration))), height: 2)
            }
        }
    }
}

// MARK: - MiniArtworkView
struct MiniArtworkView: View {
    let cacheKey: String?
    @State private var artworkImage: UIImage?

    var body: some View {
        Group {
            if let img = artworkImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.primary.opacity(0.08)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: 14))
                            .foregroundStyle(.primary.opacity(0.35))
                    }
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .onAppear { loadArtwork() }
        .onChange(of: cacheKey) { _, _ in loadArtwork() }
        .onReceive(NotificationCenter.default.publisher(for: ArtworkCache.artworkDidUpdate)) { notification in
            guard let updatedKey = notification.userInfo?["key"] as? String,
                  updatedKey == cacheKey else { return }
            loadArtwork()
        }
    }

    private func loadArtwork() {
        guard let key = cacheKey else { artworkImage = nil; return }
        artworkImage = ArtworkCache.shared.thumbnailImage(forKey: key)
        if artworkImage == nil { ArtworkFetchService.fetchMissingCover(forKey: key) }
    }
}

