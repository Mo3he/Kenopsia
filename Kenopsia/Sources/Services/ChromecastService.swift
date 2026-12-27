#if canImport(GoogleCast)
import Foundation
import Combine
#if canImport(GoogleCast)
import GoogleCast
#endif

// MARK: - ChromecastService
/// Manages the Google Cast session lifecycle and remote media control.
/// All GCK API calls must happen on the main thread per SDK requirements;
/// this class is @MainActor to enforce that automatically.
///
/// When GoogleCast.xcframework is absent the class compiles as a no-op stub
/// so the rest of the project builds unchanged. Drop the framework into
/// Frameworks/ and run `xcodegen generate` to activate the real implementation.
@MainActor
final class ChromecastService: NSObject, ObservableObject, CastSpeaker {

    // MARK: - Singleton
    static let shared = ChromecastService()

    // MARK: - Published state
    @Published private(set) var isCasting: Bool = false
    @Published private(set) var connectedDeviceName: String? = nil
    @Published private(set) var castPositionSeconds: Double = 0
    @Published private(set) var castDurationSeconds: Double = 0
    @Published var castDeviceVolume: Float = 0.5

    // MARK: - Private
#if canImport(GoogleCast)
    private var remoteClient: GCKRemoteMediaClient? {
        GCKCastContext.sharedInstance().sessionManager.currentCastSession?.remoteMediaClient
    }
#endif
    private var positionTimer: Timer?

    // MARK: - One-time setup
    /// Call once early in app launch before anything touches GCKCastContext.
    static func setup() {
#if canImport(GoogleCast)
        let criteria = GCKDiscoveryCriteria(applicationID: kGCKDefaultMediaReceiverApplicationID)
        let options = GCKCastOptions(discoveryCriteria: criteria)
        options.suspendSessionsWhenBackgrounded = false
        // Without this, "Stop Casting" only disconnects the phone and the speaker plays on.
        options.stopReceiverApplicationWhenEndingSession = true
        // Off by default: the buttons would change the silent phone instead of the speaker.
        options.physicalVolumeButtonsWillControlDeviceVolume = true
        // Google collects usage data from the app unless this is set.
        options.disableAnalyticsLogging = true
        GCKCastContext.setSharedInstanceWith(options)
        GCKCastContext.sharedInstance().useDefaultExpandedMediaControls = false
#endif
    }

    // MARK: - Init
    override private init() {
        super.init()
#if canImport(GoogleCast)
        GCKCastContext.sharedInstance().sessionManager.add(self)
#endif
    }

    // MARK: - Songs
    var isCastingPublisher: AnyPublisher<Bool, Never> { $isCasting.eraseToAnyPublisher() }
    var onEvent: ((CastEvent) -> Void)?
    private(set) var playingKey: String?

    /// Until the speaker has answered, it still reports about the song before.
    private var loadRequest: GCKRequest?
    private var sentKeys: [String] = []
    /// Since when the speaker has been doing nothing.
    private var idleSince: Date?
    private var hasReportedEnd = false

    func load(_ song: CastSong, startAt seconds: Double) -> Bool {
        guard let client = remoteClient else {
            PLog.cast.warning("load: no connection")
            return false
        }
        client.add(self)
        let queue = GCKMediaQueueDataBuilder(queueType: .generic)
        queue.items = [item(for: song)]
        let request = GCKMediaLoadRequestDataBuilder()
        request.queueData = queue.build()
        request.autoplay = true
        request.startTime = seconds
        loadRequest = client.loadMedia(with: request.build())
        loadRequest?.delegate = self
        sentKeys = [song.key]
        playingKey = song.key
        idleSince = nil
        hasReportedEnd = false
        castDurationSeconds = song.track.durationSeconds
        castPositionSeconds = seconds
        startPositionTimer()
        PLog.cast.debug("load: '\(song.track.title, privacy: .public)'")
        return true
    }

    func keep(_ count: Int, thenAdd songs: [CastSong]) -> Bool {
        guard loadRequest == nil, let client = remoteClient, client.mediaStatus != nil else { return false }
        if count < sentKeys.count {
            let queue = client.mediaQueue
            guard Int(queue.itemCount) == sentKeys.count else {
                PLog.cast.debug("keep: the speaker has \(queue.itemCount, privacy: .public) songs, not \(self.sentKeys.count, privacy: .public)")
                return false
            }
            let ids = (count..<sentKeys.count).map { queue.itemID(at: UInt($0)) }
            guard !ids.contains(kGCKMediaQueueInvalidItemID) else { return false }
            client.queueRemoveItems(withIDs: ids.map { NSNumber(value: $0) })
        }
        // One message to a speaker has to stay under 64 KB.
        for start in stride(from: 0, to: songs.count, by: 10) {
            let items = songs[start..<min(start + 10, songs.count)].map(item)
            client.queueInsert(items, beforeItemWithID: kGCKMediaQueueInvalidItemID)
        }
        sentKeys = sentKeys.prefix(count) + songs.map(\.key)
        PLog.cast.debug("keep: \(count, privacy: .public), added \(songs.count, privacy: .public)")
        return true
    }

    private func item(for song: CastSong) -> GCKMediaQueueItem {
        let track = song.track
        let metadata = GCKMediaMetadata(metadataType: .musicTrack)
        metadata.setString(track.title, forKey: kGCKMetadataKeyTitle)
        metadata.setString(track.artist, forKey: kGCKMetadataKeyArtist)
        metadata.setString(track.album, forKey: kGCKMetadataKeyAlbumTitle)
        if let year = track.year {
            metadata.setString("\(year)-01-01T00:00:00.000Z", forKey: kGCKMetadataKeyReleaseDate)
        }
        if let trackNumber = track.trackNumber {
            metadata.setInteger(trackNumber, forKey: kGCKMetadataKeyTrackNumber)
        }
        if let cover = song.cover { metadata.addImage(GCKImage(url: cover, width: 1000, height: 1000)) }

        let media = GCKMediaInformationBuilder(contentURL: song.url)
        media.streamType = .buffered
        media.contentType = track.format.mimeType
        media.metadata = metadata
        media.streamDuration = track.durationSeconds
        media.customData = ["key": song.key]
        let item = GCKMediaQueueItemBuilder()
        item.mediaInformation = media.build()
        item.autoplay = true
        item.preloadTime = 20
        return item.build()
    }

    /// Tells what has changed on the speaker. Called with every message from it, and with every
    /// tick in case one was missed while the phone slept.
    private func check(_ status: GCKMediaStatus?) {
        guard loadRequest == nil, let status else { return }
        let key = (status.mediaInformation?.customData as? [String: Any])?["key"] as? String
        guard status.playerState != .idle else {
            // Between two songs the speaker is idle too, so give it a moment, unless this was the last.
            let since = idleSince ?? Date()
            idleSince = since
            guard !hasReportedEnd, !status.queueHasLoadingItem,
                  status.idleReason == .finished || status.idleReason == .error,
                  (key ?? playingKey) == sentKeys.last || Date().timeIntervalSince(since) > 4 else { return }
            hasReportedEnd = true
            PLog.cast.debug("the speaker is done, reason \(status.idleReason.rawValue, privacy: .public)")
            onEvent?(status.idleReason == .finished ? .finished : .failed)
            return
        }
        idleSince = nil
        guard let key, key != playingKey else { return }
        playingKey = key
        castPositionSeconds = max(0, remoteClient?.approximateStreamPosition() ?? 0)
        castDurationSeconds = status.mediaInformation?.streamDuration ?? 0
        onEvent?(.song(key: key))
    }

    // MARK: - Transport controls
    func pause() {
#if canImport(GoogleCast)
        remoteClient?.pause()
#endif
    }

    func resume() {
#if canImport(GoogleCast)
        remoteClient?.play()
#endif
    }

    func stop() {
#if canImport(GoogleCast)
        remoteClient?.stop()
#endif
        stopPositionTimer()
        loadRequest = nil
        hasReportedEnd = true
        castPositionSeconds = 0
        castDurationSeconds = 0
    }

    func setVolume(_ volume: Float) {
#if canImport(GoogleCast)
        GCKCastContext.sharedInstance().sessionManager.currentCastSession?.setDeviceVolume(volume)
        castDeviceVolume = volume
#endif
    }

    func seek(to seconds: Double) {
#if canImport(GoogleCast)
        let opts = GCKMediaSeekOptions()
        opts.interval = seconds
        opts.resumeState = .unchanged
        remoteClient?.seek(with: opts)
#endif
        castPositionSeconds = seconds
    }

    // MARK: - Position polling
    private func startPositionTimer() {
        stopPositionTimer()
        positionTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pollPosition() }
        }
    }

    private func stopPositionTimer() {
        positionTimer?.invalidate()
        positionTimer = nil
    }

    private func pollPosition() {
#if canImport(GoogleCast)
        guard let client = remoteClient else { return }
        check(client.mediaStatus)
        // approximateStreamPosition() interpolates between SDK status updates
        // for a smooth, real-time position value.
        let pos = client.approximateStreamPosition()
        guard loadRequest == nil, pos > 0 else { return }
        castPositionSeconds = pos
        if let info = client.mediaStatus?.mediaInformation, info.streamDuration > 0 {
            castDurationSeconds = info.streamDuration
        }
#endif
    }
}

// MARK: - GCKSessionManagerListener
#if canImport(GoogleCast)
extension ChromecastService: GCKSessionManagerListener {

    nonisolated func sessionManager(
        _ sessionManager: GCKSessionManager,
        didStart session: GCKCastSession
    ) {
        let initialVolume = session.currentDeviceVolume
        Task { @MainActor in
            self.castDeviceVolume = initialVolume
            self.isCasting = true
            self.connectedDeviceName = session.device.friendlyName
        }
    }

    nonisolated func sessionManager(
        _ sessionManager: GCKSessionManager,
        didResumeCastSession session: GCKCastSession
    ) {
        let initialVolume = session.currentDeviceVolume
        Task { @MainActor in
            // It may have gone on to another song while the phone slept.
            session.remoteMediaClient?.add(self)
            session.remoteMediaClient?.requestStatus()
            if !self.isCasting {
                // The app was closed in the meantime. Find out what is on before taking over.
                for _ in 0..<12 where session.remoteMediaClient?.mediaStatus == nil {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                let status = session.remoteMediaClient?.mediaStatus
                if status?.playerState != .idle {
                    self.playingKey = (status?.mediaInformation?.customData as? [String: Any])?["key"] as? String
                    self.castPositionSeconds = session.remoteMediaClient?.approximateStreamPosition() ?? 0
                }
            }
            self.castDeviceVolume = initialVolume
            self.isCasting = true
            self.connectedDeviceName = session.device.friendlyName
        }
    }

    nonisolated func sessionManager(
        _ sessionManager: GCKSessionManager,
        castSession session: GCKCastSession,
        didReceiveDeviceVolume volume: Float,
        muted: Bool
    ) {
        Task { @MainActor in self.castDeviceVolume = volume }
    }

    /// The last moment the speaker still listens.
    nonisolated func sessionManager(
        _ sessionManager: GCKSessionManager,
        willEnd session: GCKCastSession
    ) {
        session.remoteMediaClient?.stop()
    }

    nonisolated func sessionManager(
        _ sessionManager: GCKSessionManager,
        didEnd session: GCKCastSession,
        withError error: Error?
    ) {
        // Capture the last known position BEFORE publishing isCasting = false.
        // PlaybackService's Combine subscriber fires asynchronously (next RunLoop
        // turn), so castPositionSeconds must already hold the right value by then.
        let lastPos = session.remoteMediaClient?.approximateStreamPosition() ?? 0
        Task { @MainActor in
            self.stopPositionTimer()
            self.loadRequest = nil
            self.playingKey = nil
            // Use the interpolated session position if available, otherwise fall back to
            // the last polled value so PlaybackService resumes at the right spot.
            let resumePos = lastPos > 0 ? lastPos : self.castPositionSeconds
            self.castPositionSeconds = resumePos  // keep until PlaybackService reads it
            self.isCasting = false                // triggers handleCastSessionEnded
            self.connectedDeviceName = nil
            self.castDurationSeconds = 0
        }
    }

    nonisolated func sessionManager(
        _ sessionManager: GCKSessionManager,
        didSuspend session: GCKCastSession,
        with reason: GCKConnectionSuspendReason
    ) {
        // Session is temporarily suspended (brief network hiccup, etc.).
        // The receiver is still playing; do NOT change isCasting or start
        // local playback. didResumeCastSession will fire when it reconnects,
        // or didEnd will fire if the session fully drops.
        PLog.cast.debug("connection paused, reason \(reason.rawValue, privacy: .public)")
    }
}

// MARK: - What the speaker says
extension ChromecastService: GCKRemoteMediaClientListener, GCKRequestDelegate {
    nonisolated func remoteMediaClient(_ client: GCKRemoteMediaClient, didUpdate mediaStatus: GCKMediaStatus?) {
        MainActor.assumeIsolated {
            check(mediaStatus)
            guard loadRequest == nil else { return }
            // Someone can also pause at the speaker itself, or by voice.
            switch mediaStatus?.playerState {
            case .playing: onEvent?(.playing)
            case .paused: onEvent?(.paused)
            default: break
            }
        }
    }

    nonisolated func requestDidComplete(_ request: GCKRequest) {
        MainActor.assumeIsolated {
            guard request === loadRequest else { return }
            loadRequest = nil
            check(remoteClient?.mediaStatus)
        }
    }

    nonisolated func request(_ request: GCKRequest, didFailWithError error: GCKError) {
        MainActor.assumeIsolated {
            guard request === loadRequest else { return }
            loadRequest = nil
            hasReportedEnd = true
            PLog.cast.warning("load failed: \(error.localizedDescription, privacy: .public)")
            onEvent?(.failed)
        }
    }

    nonisolated func request(_ request: GCKRequest, didAbortWith abortReason: GCKRequestAbortReason) {
        MainActor.assumeIsolated { if request === loadRequest { loadRequest = nil } }
    }
}
#endif

#endif // canImport(GoogleCast)
