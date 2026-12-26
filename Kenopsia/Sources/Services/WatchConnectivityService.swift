import Foundation
import WatchConnectivity
import Combine
import UIKit

// MARK: - WatchConnectivityService
/// Phone side of the Watch app: pushes the player's state, runs the Watch's commands and
/// answers its questions about the library.
@MainActor
final class WatchConnectivityService: NSObject {
    static let shared = WatchConnectivityService()

    private var cancellables = Set<AnyCancellable>()
    private var lastSent: Snapshot?
    private var lastSentAt = Date.distantPast
    private var thumbnail: (key: String, data: Data)?

    /// Everything the Watch shows except the position, which it counts on by itself.
    private struct Snapshot: Equatable {
        var status, title, artist, album: String
        var duration: Double
        var isFavourite, isShuffled: Bool
        var repeatMode: String
        var error: String
        var upNext: [Track.ID]
        var hasArtwork: Bool
        var position: Double

        /// Changed, or the position jumped (someone skipped within the song).
        func differs(from old: Snapshot, after seconds: Double) -> Bool {
            var a = self, b = old
            let expected = old.position + (old.status == "playing" ? seconds : 0)
            a.position = 0; b.position = 0
            return a != b || abs(position - expected) > 2
        }
    }

    // MARK: - Activation

    /// Called as the app starts, not when its first screen appears: the Watch can wake the
    /// app in the background, where no screen ever appears.
    func activate() {
        guard WCSession.isSupported(), cancellables.isEmpty else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
        observeState()
    }

    // MARK: - State

    private func observeState() {
        let playback = PlaybackService.shared
        Publishers.MergeMany(
            playback.$state.map { _ in }.eraseToAnyPublisher(),
            playback.$playbackError.map { _ in }.eraseToAnyPublisher(),
            playback.queue.objectWillChange.map { _ in }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: ArtworkCache.artworkDidUpdate).map { _ in }.eraseToAnyPublisher()
        )
        .throttle(for: .milliseconds(300), scheduler: RunLoop.main, latest: true)
        .sink { [weak self] in self?.pushIfChanged() }
        .store(in: &cancellables)
    }

    private func pushIfChanged(force: Bool = false) {
        guard WCSession.default.activationState == .activated,
              WCSession.default.isWatchAppInstalled else { return }
        let snapshot = makeSnapshot()
        if !force, let lastSent, !snapshot.differs(from: lastSent, after: Date().timeIntervalSince(lastSentAt)) { return }
        lastSent = snapshot
        lastSentAt = Date()
        let payload = payload(for: snapshot)
        // A message arrives at once while the Watch app is open. The context is what it
        // finds the next time it opens.
        if WCSession.default.isReachable {
            WCSession.default.sendMessage(payload, replyHandler: nil) { _ in }
        }
        try? WCSession.default.updateApplicationContext(payload)
    }

    private func makeSnapshot() -> Snapshot {
        let playback = PlaybackService.shared
        let state = playback.state, queue = playback.queue
        let current = queue.currentTrack
        // After a restart the queue is back but nothing has played yet.
        let title = state.nowPlayingTitle.isEmpty ? current?.title ?? "" : state.nowPlayingTitle
        return Snapshot(
            status: state.status.rawValue,
            title: title,
            artist: state.nowPlayingTitle.isEmpty ? current?.artist ?? "" : state.nowPlayingArtist,
            album: state.nowPlayingTitle.isEmpty ? current?.album ?? "" : state.nowPlayingAlbum,
            duration: state.durationSeconds,
            isFavourite: current?.isFavourited ?? false,
            isShuffled: queue.shuffleMode == .on,
            repeatMode: queue.repeatMode.rawValue,
            error: playback.playbackError ?? "",
            upNext: queue.upcomingIndices.prefix(WatchLink.pageSize).map { queue.tracks[$0].id },
            hasArtwork: artwork(for: current) != nil,
            position: state.positionSeconds
        )
    }

    private func payload(for snapshot: Snapshot) -> [String: Any] {
        var payload: [String: Any] = [
            "sentAt": Date().timeIntervalSince1970,
            "status": snapshot.status,
            "position": snapshot.position,
            "duration": snapshot.duration,
            "title": snapshot.title,
            "artist": snapshot.artist,
            "album": snapshot.album,
            "favourite": snapshot.isFavourite,
            "shuffle": snapshot.isShuffled,
            "repeat": snapshot.repeatMode,
            "error": snapshot.error,
            // Tells the Watch when to read Up Next again.
            "queueVersion": snapshot.upNext.map(\.uuidString).joined().hashValue
        ]
        // Always included: the context replaces the one before it.
        payload["artwork"] = artwork(for: PlaybackService.shared.queue.currentTrack)
        return payload
    }

    /// A small cover, enough to fill the Watch's screen softly (about 10 KB).
    private func artwork(for track: Track?) -> Data? {
        guard let track else { return nil }
        let key = PlaybackService.shared.state.nowPlayingArtworkCacheKey ?? track.artworkCacheKey
            ?? ArtworkFetchService.generateCacheKey(artist: track.artist, album: track.album)
        if thumbnail?.key == key { return thumbnail?.data }
        guard let image = ArtworkCache.shared.gridImage(forKey: key) else { return nil }
        let size = CGSize(width: 200, height: 200)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let data = small.jpegData(compressionQuality: 0.6) else { return nil }
        thumbnail = (key, data)
        return data
    }

    // MARK: - Commands

    private func handle(_ message: [String: Any]) -> [String: Any] {
        let playback = PlaybackService.shared
        switch (message["command"] as? String).flatMap(WatchLink.Command.init(rawValue:)) {
        case .togglePlayPause: playback.togglePlayPause()
        case .next:            playback.next()
        case .previous:        playback.previous()
        case .toggleFavourite: playback.toggleFavourite()
        case .toggleShuffle:   playback.queue.toggleShuffle()
        case .cycleRepeat:
            playback.queue.repeatMode = switch playback.queue.repeatMode {
            case .off: .all
            case .all: .one
            case .one: .off
            }
        case .jump:
            if let index = message["index"] as? Int, playback.queue.tracks.indices.contains(index) {
                playback.skipTo(index: index)
            }
        case .play:
            guard let data = message["request"] as? Data,
                  let request = try? JSONDecoder().decode(WatchPlayRequest.self, from: data),
                  let (songs, start) = WatchLibrary().queue(for: request) else { return ["failed": true] }
            // Already in random order, so Up Next reads the way it will play.
            playback.queue.shuffleMode = .off
            playback.replace(with: songs, startAt: start)
        case .browse:
            guard let data = message["list"] as? Data,
                  let list = try? JSONDecoder().decode(WatchList.self, from: data),
                  let page = try? JSONEncoder().encode(
                    WatchLibrary().page(of: list, from: message["offset"] as? Int ?? 0)) else { return ["failed": true] }
            return ["page": page]
        case .state, nil: break
        }
        return payload(for: makeSnapshot())
    }
}

// MARK: - WCSessionDelegate
extension WatchConnectivityService: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in _ = self.handle(message) }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        Task { @MainActor in replyHandler(self.handle(message)) }
    }

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor in self.pushIfChanged(force: true) }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.pushIfChanged(force: true) }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        WCSession.default.activate()
    }
}
