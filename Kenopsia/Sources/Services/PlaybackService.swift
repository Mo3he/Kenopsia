import AVFoundation
import WidgetKit
import CoreMedia
import MediaPlayer
import MusicKit
import Combine
import UIKit

// MARK: - PlaybackService
/// Coordinates the AudioEngine with the Queue model.
/// Owns the Now Playing info center and remote command center.
/// This is the single source of truth for "what is playing".
///
/// Two playback paths:
///   • Local files  → AVAudioEngine (gapless, EQ, ReplayGain)
///   • Remote URLs  → AVPlayer     (HTTP streaming, HLS, Icecast)
@MainActor
final class PlaybackService: ObservableObject {
    // MARK: - Shared instance (used by CarPlay and the SwiftUI layer)
    static let shared = PlaybackService()
    // MARK: - Published state
    @Published private(set) var state = PlayerState()
    @Published private(set) var queue = Queue()
    @Published private(set) var currentLyrics: [LyricsLine] = []
    @Published private(set) var isLoadingLyrics = false
    @Published private(set) var currentEQPreset: EQPreset = .flat
    /// Why the current track couldn't be played, in plain language. nil when all is well.
    @Published private(set) var playbackError: String?

    // MARK: - Dependencies
    private let engine: AudioEngine
    private let sourceResolver: SourceResolver
    private let artworkCache: ArtworkCache
    private let lyricsService: LyricsService
    private let statsStore: ListeningStatsStore
    private let eqStore: EQPresetStore

    // MARK: - Remote stream player (for non-file URLs)
    private let streamPlayer = AVPlayer()
    private var streamObserver: Any?
    private var streamStatusObservation: NSKeyValueObservation?
    private var streamFailureObservation: NSKeyValueObservation?
    private var streamEndObserver: (any NSObjectProtocol)?   // stored token for AVPlayerItemDidPlayToEndTime
    // Monotonically incremented each time a new stream end observer is registered
    // or the stream is stopped. The observer closure captures its generation and
    // bails if it no longer matches, preventing stale notifications from firing
    // handleTrackFinished() after manual navigation has already advanced the queue.
    private var streamEndGeneration: Int = 0

    // MARK: - Apple Music player
    // Lazy so ApplicationMusicPlayer.shared is never touched when no Apple Music
    // tracks are present, preventing spurious daemon connection timeouts.
    private lazy var musicPlayer = ApplicationMusicPlayer.shared
    private var musicPlayerSubscription: AnyCancellable?
    private var currentPathIsAppleMusic = false

    // MARK: - Internal
    private var positionTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var currentPathIsStream = false
    private var currentPathIsCast = false
    private var settingsObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?
    /// A phone call or something like it paused the music, not the user.
    private var isInterrupted = false
    /// The engine was stopped while paused, so the song has to be lined up again before it plays.
    private var needsReload = false
    /// Seek offset for the AVAudioEngine path. AVAudioPlayerNode.sampleTime resets to 0
    /// whenever a new segment is scheduled, so we add this offset to get the file position.
    private var positionOffset: Double = 0
    /// The ID of the track most recently committed to hardware playback.
    /// handleTrackFinished() uses this to detect stale completion callbacks
    /// that fire after the user has already manually navigated to a new track.
    private var playingTrackID: Track.ID?
    /// Incremented every time play() is initiated. Stale gapless-transition callbacks
    /// compare against this to detect if the user navigated while the callback was in flight.
    private var playGeneration: Int = 0
    /// Set to true while handleTrackFinished is actively advancing the queue.
    /// Prevents re-entrant calls from the position-timer safety net.
    private var isAdvancingTrack = false
    /// Tracks stalled playback: last position value observed by tickPosition.
    private var lastObservedPosition: Double = -1
    /// How many consecutive timer ticks the position hasn't advanced.
    private var stallTickCount: Int = 0
    /// The playGeneration at the time the current track started. If playGeneration
    /// differs when a gapless callback arrives, a manual navigation happened.
    private var gaplessExpectedGeneration: Int = 0
    /// Throttle: last time we wrote state to the App Group container.
    private var lastAppGroupWriteDate: Date = .distantPast
    /// Set when the position timer triggers an early crossfade for the current track.
    /// Prevents re-triggering on subsequent timer ticks.
    private var crossfadeTriggeredForCurrentTrack = false
    /// The in-flight resolveAndPlay task. Cancelled when a new play() is issued
    /// so stale resolves never overwrite newer playback.
    private var playTask: Task<Void, Never>?
    /// True while resolveAndPlay is still finding or downloading the current track.
    private var isResolving = false
    /// Set when the current track has nothing loaded (it failed, or was paused while still
    /// downloading), so the play button has to start it from scratch.
    private var needsFullStart = false
    /// The file the engine is playing. Seeking and route changes reopen it directly, which
    /// also works for downloaded network tracks, whose resolved URL is not a file.
    private var activeFileURL: URL?
    /// What preScheduleNext put on the staging player. If the queue has changed since,
    /// it must not be used, or the wrong song plays under the next song's title.
    private var staged: (trackID: Track.ID, fileURL: URL, duration: Double)?
    /// While a crossfade runs, the staging player is the one still fading out.
    private var isCrossfading = false
    /// Downloads in progress, so play and pre-scheduling share one instead of racing.
    private var downloads: [Track.ID: SongDownload] = [:]

    /// When playback stops by itself.
    enum SleepTimer: Equatable { case at(Date), endOfSong }
    @Published private(set) var sleepTimer: SleepTimer?
    private var sleepTask: Task<Void, Never>?

    // MARK: - Init
    init(
        engine: AudioEngine = AudioEngine(),
        sourceResolver: SourceResolver = .shared,
        artworkCache: ArtworkCache = ArtworkCache.shared,
        lyricsService: LyricsService = LyricsService(),
        statsStore: ListeningStatsStore? = nil,
        eqStore: EQPresetStore = .shared
    ) {
        self.engine = engine
        self.sourceResolver = sourceResolver
        self.artworkCache = artworkCache
        self.lyricsService = lyricsService
        self.statsStore = statsStore ?? ListeningStatsStore.shared
        self.eqStore = eqStore

        // Activate the .playback audio session up front. AVAudioEngine.start()
        // does this for local files, but the AVPlayer stream path (DLNA, NAS,
        // Subsonic, B2) never starts the engine — without this call the first
        // streamed track plays silently under the default .soloAmbient category.
        engine.configureAudioSession()

        // Sweep any temp stream files left over from previous sessions. Without
        // this, downloaded remote tracks accumulate in /tmp indefinitely.
        // Not in the background: that could delete a song that has just started to load.
        Self.purgeStreamTempFiles()

        engine.onTrackDidFinish = { [weak self] in
            Task { @MainActor [weak self] in self?.handleTrackFinished() }
        }

        engine.onGaplessTransitionDidComplete = { [weak self] in
            Task { @MainActor [weak self] in self?.handleGaplessTransitionComplete() }
        }

        // Pre-schedule the next-next track once a crossfade finishes and the old
        // (fading-out) player has fully stopped and is free to be reused as staging.
        engine.onCrossfadeCompleted = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isCrossfading = false
                guard let next = self.queue.nextTrack else { return }
                await self.preScheduleNext(next)
            }
        }

        engine.shouldRestart = { [weak self] in
            MainActor.assumeIsolated { self?.state.status == .playing || self?.state.status == .buffering }
        }
        engine.onEngineConfigurationChange = { [weak self] in
            Task { @MainActor [weak self] in self?.handleEngineConfigChange() }
        }

        engine.onWaitingForDownload = { [weak self] isWaiting in
            Task { @MainActor [weak self] in
                guard let self, !self.isResolving else { return }
                if isWaiting, self.state.status == .playing {
                    self.state.status = .buffering
                    self.updateNowPlayingPlaybackRate(0)
                } else if !isWaiting, self.state.status == .buffering {
                    self.state.status = .playing
                    self.updateNowPlayingPlaybackRate(1)
                }
            }
        }

        engine.onDownloadFailed = { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, !self.isResolving else { return }
                self.failPlayback(SourceError.message(for: error))
            }
        }

        // Sync engine crossfade settings from UserDefaults immediately and on change.
        syncEngineSettings()
        settingsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor [weak self] in self?.syncEngineSettings() } }

        setupRemoteCommandCenter()
        setupInterruptionHandling()
        setupRouteHandling()

        // Persist queue whenever shuffle/repeat/tracks change (debounced via objectWillChange).
        queue.objectWillChange
            .debounce(for: .seconds(0.5), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.writeStateToAppGroupNow()
                self?.refreshStagedTrack()
            }
            .store(in: &cancellables)

        // The widget draws what was last saved, and only when it is told to.
        $state
            .map { [$0.status.rawValue, $0.nowPlayingTitle, $0.nowPlayingArtist, $0.nowPlayingArtworkCacheKey ?? ""] }
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .seconds(0.3), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.writeStateToAppGroupNow()
                WidgetCenter.shared.reloadAllTimelines()
            }
            .store(in: &cancellables)

        // Restore persisted queue so the user can resume where they left off.
        restoreQueue()

        // React to Chromecast session lifecycle: auto-cast on connect, pause on the phone on disconnect.
        ChromecastService.shared.$isCasting
            .receive(on: DispatchQueue.main)
            .removeDuplicates()
            .dropFirst()   // ignore the initial false emitted at subscription time
            .sink { [weak self] isCasting in
                guard let self else { return }
                if isCasting {
                    self.handleCastSessionStarted()
                } else {
                    // Capture position before ChromecastService resets it to 0.
                    let lastPos = ChromecastService.shared.castPositionSeconds
                    self.handleCastSessionEnded(resumeFrom: lastPos)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Playback commands
    func play() { play(startAt: 0) }

    private func play(startAt seconds: Double) {
        guard let track = queue.currentTrack else { return }
        discardStaleDownloads()
        playGeneration += 1
        stallTickCount = 0
        lastObservedPosition = -1
        crossfadeTriggeredForCurrentTrack = false
        playTask?.cancel()
        // Re-check isCasting so non-DRM tracks route to Cast even after an Apple Music
        // track played locally (which temporarily sets currentPathIsCast = false).
        if currentPathIsCast || ChromecastService.shared.isCasting {
            currentPathIsCast = true
            playTask = Task { await self.castCurrentTrack(track: track, startAt: seconds) }
        } else {
            playTask = Task { await resolveAndPlay(track: track, startAt: seconds) }
        }
    }

    func pause() {
        if isResolving {
            // Nothing is playing yet: stop fetching, and start over on the next play.
            playTask?.cancel()
            isResolving = false
            needsFullStart = true
        } else if currentPathIsCast {
            ChromecastService.shared.pause()
        } else if currentPathIsAppleMusic {
            musicPlayer.pause()
        } else if currentPathIsStream {
            streamPlayer.pause()
        } else {
            engine.pause()
        }
        state.status = .paused
        updateNowPlayingPlaybackRate(0)
    }

    func stop() {
        playTask?.cancel()
        isResolving = false
        needsFullStart = false
        playbackError = nil
        staged = nil
        activeFileURL = nil
        isCrossfading = false
        engine.stopPlayers()
        stopStreamPlayer()
        stopMusicPlayer()
        if currentPathIsCast {
            ChromecastService.shared.stop()
            currentPathIsCast = false
            Task { await CastHTTPServer.shared.stop() }
        }
        stopPositionTimer()
        state.status = .stopped
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        writeStateToAppGroupNow()
    }

    /// Takes the songs of a source that is going away out of the queue.
    func removeFromQueue(sourceID: MusicSourceID) {
        let places = IndexSet(queue.tracks.indices.filter { queue.tracks[$0].source == sourceID })
        guard !places.isEmpty else { return }
        if queue.currentTrack?.source == sourceID { stop() }
        queue.remove(at: places)
    }

    func togglePlayPause() {
        switch state.status {
        case .playing, .buffering: pause()
        case .paused:   resumePlayback()
        default:        play()
        }
    }

    /// For buttons outside the app: with nothing in the queue, plays the whole library shuffled.
    func togglePlayPauseOrShuffle() {
        guard queue.currentTrack == nil else { return togglePlayPause() }
        let songs = Array(LibraryStore.shared.tracks.values)
        if !songs.isEmpty { replace(with: songs.shuffled()) }
    }

    // MARK: - Sleep timer
    /// Stops the music after some minutes, or at the end of the current song. Nil turns it off.
    func setSleepTimer(_ timer: SleepTimer?) {
        let waitedForSong = sleepTimer == .endOfSong
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = timer
        switch timer {
        case .at(let date):
            sleepTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
                guard !Task.isCancelled else { return }
                await self?.fallAsleep()
            }
        case .endOfSong:
            // The next song must not be ready to take over.
            staged = nil
            if !isCrossfading { engine.clearStaging() }
        case nil:
            break
        }
        if waitedForSong, timer != .endOfSong { refreshStagedTrack() }
    }

    /// Turns the sound down over a few seconds, then pauses.
    private func fallAsleep() async {
        let volume = state.volume
        if state.status == .playing, !currentPathIsCast, !currentPathIsAppleMusic {
            for step in stride(from: 19, through: 0, by: -1) {
                engine.volume = volume * Float(step) / 20
                streamPlayer.volume = volume * Float(step) / 20
                try? await Task.sleep(for: .milliseconds(250))
                if Task.isCancelled { break }
            }
        }
        if !Task.isCancelled {
            if state.status == .playing || state.status == .buffering { pause() }
            sleepTimer = nil
            sleepTask = nil
        }
        engine.volume = volume
        streamPlayer.volume = volume
    }

    func next() {
        guard let index = queue.skipIndex else {
            stop()
            return
        }
        queue.currentIndex = index
        play()
    }

    func previous() {
        if state.positionSeconds > 3 {
            seek(to: 0)
        } else {
            queue.moveToPrevious()
            play()
        }
    }

    func seek(to seconds: Double) {
        if currentPathIsCast {
            ChromecastService.shared.seek(to: seconds)
            state.positionSeconds = seconds
            updateNowPlayingPlaybackRate(state.status == .playing ? 1 : 0)
            return
        } else if currentPathIsAppleMusic {
            musicPlayer.playbackTime = seconds
            state.positionSeconds = seconds
        } else if currentPathIsStream {
            streamPlayer.seek(to: CMTime(seconds: seconds, preferredTimescale: 1000))
            state.positionSeconds = seconds
        } else {
            // Stay inside the song, or the clock runs on past its end.
            let end = max(0, state.durationSeconds - 0.25)
            let target = max(0, state.durationSeconds > 0 ? min(seconds, end) : seconds)
            state.positionSeconds = target
            // Still loading: load from there instead.
            if isResolving { return play(startAt: target) }
            // Nothing loaded yet: the position is used when playback starts again.
            guard !needsFullStart else { return }
            let isPlaying = state.status == .playing || state.status == .buffering
            // There is no finished file yet while a song is still downloading.
            guard let url = activeFileURL, let file = try? AVAudioFile(forReading: url) else {
                if isPlaying { play(startAt: target) } else { needsFullStart = true }
                return
            }
            engine.seekActivePlayer(to: target, in: file, startPlaying: isPlaying)
            positionOffset = target
            crossfadeTriggeredForCurrentTrack = false
            stallTickCount = 0
            lastObservedPosition = -1
        }
        updateNowPlayingPlaybackRate(state.status == .playing ? 1 : 0)
    }

    func setVolume(_ volume: Float) {
        let clamped = max(0, min(1, volume))
        if currentPathIsCast {
            ChromecastService.shared.setVolume(clamped)
            state.volume = clamped
            return
        }
        engine.volume = clamped
        streamPlayer.volume = clamped
        // ApplicationMusicPlayer volume is system-controlled; adjust via MPVolumeView.
        state.volume = clamped
    }

    var meter: SpectrumMeter { engine.meter }
    /// Only songs that go through the engine can be measured, not radio.
    var canShowSpectrum: Bool { !currentPathIsStream && !currentPathIsAppleMusic && !currentPathIsCast }

    // MARK: - Queue management (pass-through)
    func enqueue(_ track: Track) { queue.enqueue(track) }
    func enqueue(tracks: [Track], playImmediately: Bool = false) {
        queue.enqueue(tracks: tracks, playImmediately: playImmediately)
        if playImmediately { play() }
    }
    func replace(with tracks: [Track], startAt index: Int = 0) {
        queue.replace(with: tracks, startAt: index)
        play()
    }
    /// Jump to a specific index in the current queue without replacing it.
    /// Preserves shuffle order and queue state.
    /// Heart on or off, for the current song unless another is given.
    func toggleFavourite(track: Track? = nil) {
        guard let track = track ?? queue.currentTrack else { return }
        let store = LibraryStore.shared
        // The library's copy has the latest play counts; the queue's may be older.
        let on = !(store.tracks[track.id] ?? track).isFavourited
        for i in queue.tracks.indices where queue.tracks[i].id == track.id { queue.tracks[i].isFavourited = on }
        if var song = store.tracks[track.id] {
            song.isFavourited = on
            store.update(track: song)
            NotificationCenter.default.post(name: .favouriteDidChange, object: song)
        }
    }

    /// Takes over hearts that were changed elsewhere.
    func refreshFavourites() {
        for i in queue.tracks.indices {
            if let on = LibraryStore.shared.tracks[queue.tracks[i].id]?.isFavourited, on != queue.tracks[i].isFavourited {
                queue.tracks[i].isFavourited = on
            }
        }
    }

    func skipTo(index: Int) {
        guard queue.tracks.indices.contains(index) else { return }
        queue.currentIndex = index
        play()
    }

    // MARK: - EQ
    func apply(preset: EQPreset) {
        currentEQPreset = preset
        engine.applyEQPreset(preset)
        // Persist the assignment so it survives track changes and app restart.
        if let track = queue.currentTrack {
            eqStore.assign(preset: preset, to: track.source)
        }
    }

    // MARK: - Settings sync
    private var lastSyncedCrossfade: Double = -1
    private var lastSyncedCurve: String?

    private func syncEngineSettings() {
        let defaults = UserDefaults.standard
        // If the key has never been set, double(forKey:) returns 0.
        // Treat "never set" as the default crossfade of 3s. Once the user
        // explicitly sets it (even to 0 for true gapless), respect that value.
        let crossfade: Double
        if defaults.object(forKey: "crossfadeDuration") != nil {
            crossfade = defaults.double(forKey: "crossfadeDuration")
        } else {
            crossfade = 3.0
        }
        let curveRaw = defaults.string(forKey: "crossfadeCurve")

        // Skip if nothing changed (avoids spam from unrelated UserDefaults writes).
        guard crossfade != lastSyncedCrossfade || curveRaw != lastSyncedCurve else { return }
        lastSyncedCrossfade = crossfade
        lastSyncedCurve = curveRaw

        engine.crossfadeDuration = crossfade
        if let curveRaw, let curve = CrossfadeCurve(rawValue: curveRaw) {
            engine.crossfadeCurve = curve
        }
    }

    /// Selects the correct ReplayGain value based on the user preference.
    private func replayGain(for track: Track) -> Float? {
        let mode = UserDefaults.standard.string(forKey: "replayGainMode") ?? "track"
        switch mode {
        case "off":   return nil
        case "album": return track.replayGainAlbum ?? track.replayGainTrack
        default:      return track.replayGainTrack ?? track.replayGainAlbum
        }
    }

    /// Creates an AVURLAsset for a remote URL. If the URL contains an `Authorization`
    /// query parameter (e.g. from Backblaze B2 private buckets), strips it from the URL
    /// and injects it as an HTTP header so it doesn't appear in caches or logs.
    private func makeAVAssetExtractingAuth(from url: URL) -> AVURLAsset {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              var queryItems = comps.queryItems,
              let idx = queryItems.firstIndex(where: { $0.name == "Authorization" }),
              let token = queryItems[idx].value else {
            return AVURLAsset(url: url)
        }
        queryItems.remove(at: idx)
        comps.queryItems = queryItems.isEmpty ? nil : queryItems
        let cleanURL = comps.url ?? url
        // "AVURLAssetHTTPHeaderFieldsKey" is the stable ObjC string underlying the Swift
        // constant (which has import scoping issues in some SDK configurations).
        return AVURLAsset(url: cleanURL, options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": token]])
    }

    /// Prefix used for the temporary files of downloaded songs. Used by the
    /// startup sweep so we don't accidentally delete other apps' temp files.
    private nonisolated static let streamTempPrefix = "kenopsia_stream_"

    /// The track's audio: a file on this device, or a download that is on its way to one.
    private enum Audio { case file(URL), download(SongDownload) }

    /// Finds the track's audio, and starts downloading it if needed. The file ends up in a
    /// temporary place, or is still there from going back to a recent track.
    private func audio(for track: Track) async throws -> Audio {
        let url = try await sourceResolver.localURL(for: track)
        if url.isFileURL { return .file(url) }
        let ext = RemoteFileFetcher.fileExtension(for: url, format: track.format)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.streamTempPrefix)\(track.id.uuidString).\(ext)")
        let session = await sourceResolver.downloadSession(for: track)
        if let running = downloads[track.id], running.isRunning { return .download(running) }
        if FileManager.default.fileExists(atPath: tempURL.path) { return .file(tempURL) }
        let download = SongDownload(from: url, session: session, to: tempURL, cellular: MobileData.setting != .wifiOnly,
                                    renewURL: { [sourceResolver] in await sourceResolver.newURL(for: track, insteadOf: $0) })
        downloads[track.id] = download
        return .download(download)
    }

    /// Does something with the track's audio. A sign-in may simply have expired, so that
    /// gets a second try with a fresh one.
    private func withAudio<Outcome>(for track: Track, _ use: (Audio) async throws -> Outcome) async throws -> Outcome {
        do {
            return try await use(audio(for: track))
        } catch SourceError.authenticationFailed {
            await sourceResolver.refreshSignIn(for: track)
            return try await use(audio(for: track))
        } catch let error as URLError where error.code != .cancelled {
            guard let url = error.failingURL, await sourceResolver.newURL(for: track, insteadOf: url) != nil else { throw error }
            return try await use(audio(for: track))
        }
    }

    /// Finds the track's audio as a finished file on this device, downloading it if needed.
    private func playableFile(for track: Track) async throws -> URL {
        try await withAudio(for: track) { audio in
            switch audio {
            case .file(let url): url
            case .download(let download): try await download.finishedFile()
            }
        }
    }

    /// Starts a song that is still downloading. False if it has to be complete first.
    private func startDownloading(_ track: Track, at seconds: Double) async throws -> Bool {
        try await withAudio(for: track) { audio in
            guard case .download(let download) = audio, !Task.isCancelled,
                  let feeder = try? engine.prepare(download: download, expectedDuration: track.durationSeconds,
                                                   replayGainDB: replayGain(for: track), at: seconds) else { return false }
            guard let duration = try await feeder.enoughToPlay() else { return false }
            guard !Task.isCancelled else {
                feeder.cancel()
                throw CancellationError()
            }
            currentPathIsStream = false
            currentPathIsAppleMusic = false
            positionOffset = seconds
            activeFileURL = download.fileURL
            state.durationSeconds = duration
            feeder.play()
            Task { [weak self] in await self?.noteFinished(download, of: track) }
            return true
        }
    }

    /// Some things can only be read from the complete file.
    private func noteFinished(_ download: SongDownload, of track: Track) async {
        guard let url = try? await download.finishedFile() else { return }
        if activeFileURL == url, let file = try? AVAudioFile(forReading: url), file.length > 0 {
            state.durationSeconds = file.durationSeconds
        }
        if track.durationSeconds <= 0 { await readDetails(of: track, from: url) }
    }

    /// Stops downloads and deletes temp files that are no longer near the current track,
    /// so skipping through a queue doesn't fetch, or keep, every song on the way.
    private func discardStaleDownloads() {
        let index = queue.currentIndex
        var keep = Set([index - 1, index, index + 1]
            .filter { queue.tracks.indices.contains($0) }
            .map { queue.tracks[$0].id })
        if let next = queue.nextTrack { keep.insert(next.id) }
        for (id, download) in downloads where !keep.contains(id) || !download.isRunning {
            download.cancel()
            downloads[id] = nil
        }
        let names = Set(keep.map { "\(Self.streamTempPrefix)\($0.uuidString)" })
        Self.purgeStreamTempFiles(keeping: names)
    }

    /// Deletes every temporary song file. Called on init
    /// so we don't leak megabytes after each launch.
    private nonisolated static func purgeStreamTempFiles(keeping names: Set<String> = []) {
        let tmp = FileManager.default.temporaryDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix(streamTempPrefix)
            && !names.contains(String(entry.lastPathComponent.prefix { $0 != "." })) {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    // MARK: - Private helpers
    private func resolveAndPlay(track: Track, startAt seconds: Double = 0) async {
        // Between two tracks no sound is playing, so with the screen locked iOS may suspend
        // the app while the next one downloads. Ask for the time to finish.
        let backgroundTime = BackgroundTime(name: "Load track")
        defer { backgroundTime.end() }
        let generation = playGeneration
        isResolving = true
        defer { if generation == playGeneration { isResolving = false } }

        state.status = .buffering
        state.positionSeconds = seconds
        state.durationSeconds = track.durationSeconds
        playbackError = nil
        needsFullStart = false
        needsReload = false
        staged = nil
        activeFileURL = nil
        isCrossfading = false
        stopPositionTimer()

        // Stop ALL backends immediately so old audio never bleeds through while
        // we await URL resolution. Each backend is idempotent to double-stop.
        engine.stopPlayers()
        stopStreamPlayer()
        stopMusicPlayer()
        streamEndGeneration += 1   // invalidate any queued stream-end notification

        // ── Apple Music path (MusicKit / ApplicationMusicPlayer) ──────────────
        if case .appleMusicID(let id) = track.uri {
            await playWithMusicPlayer(track: track, musicItemID: MusicItemID(rawValue: id), startAt: seconds)
            return
        }

        do {
            // Web radio never ends and can't be downloaded; anything else is played from a
            // file, for EQ, spectrum, gapless and seeking.
            let isLiveStream: Bool
            switch track.uri {
            case .webRadio, .remoteURL: isLiveStream = true
            case .localFile, .subsonicID, .dlnaURL, .cloudFile, .appleMusicID: isLiveStream = false
            }
            if isLiveStream {
                let url = try await sourceResolver.localURL(for: track)
                guard !Task.isCancelled else { return }
                await startStreamPlayer(asset: makeAVAssetExtractingAuth(from: url), track: track, at: seconds)
            } else if try await startDownloading(track, at: seconds) {
                // Playing already, while the rest arrives.
            } else {
                var fileURL = try await playableFile(for: track)
                // If a newer play() was issued while we awaited, abandon this stale resolve.
                guard !Task.isCancelled else { return }
                if (try? AVAudioFile(forReading: fileURL)) == nil,
                   await OfflineCacheService.shared.localURL(for: track) == fileURL {
                    // A damaged offline copy (older versions could save an error page as a
                    // song). Drop it and fetch the track again.
                    await OfflineCacheService.shared.delete(track: track)
                    fileURL = try await playableFile(for: track)
                }
                guard !Task.isCancelled else { return }
                if !startEngine(fileURL: fileURL, track: track, at: seconds) {
                    // AVAudioEngine can't start or can't read this format: AVPlayer might.
                    await startStreamPlayer(asset: AVURLAsset(url: fileURL), track: track, at: seconds)
                }
                // Cloud files are listed by their folder names until their tags can be read.
                if track.durationSeconds <= 0 {
                    Task { await self.readDetails(of: track, from: fileURL) }
                }
            }

            // Final cancellation check before committing state. If a newer play()
            // was issued and already set up its own playback, don't overwrite it.
            guard !Task.isCancelled else { return }

            // A stream reports .playing itself once sound starts (see observeStreamPlayer).
            if !currentPathIsStream || streamPlayer.timeControlStatus == .playing { state.status = .playing }
            playingTrackID = track.id
            gaplessExpectedGeneration = playGeneration
            state.currentTrackID = track.id
            state.positionSeconds = seconds
            state.nowPlayingTitle = track.title
            state.nowPlayingArtist = track.artist
            state.nowPlayingAlbum = track.album
            state.nowPlayingArtworkCacheKey = track.artworkCacheKey
            updateNowPlayingInfo(track: track)

            // Fetch artwork asynchronously if not already cached; update Now Playing once available
            Task {
                if let key = await ArtworkFetchService.shared.fetchIfNeeded(for: track) {
                    state.nowPlayingArtworkCacheKey = key
                    // Refresh lock screen artwork now that it's been fetched
                    if state.currentTrackID == track.id {
                        updateNowPlayingInfo(track: track, artworkKey: key)
                    }
                }
            }

            let sourcePreset = eqStore.preset(for: track.source)
            apply(preset: sourcePreset)
            startPositionTimer()

            loadLyrics(for: track)

            if !currentPathIsStream, let next = queue.nextTrack {
                Task { await preScheduleNext(next) }
            }
        } catch {
            guard !Task.isCancelled, generation == playGeneration else { return }
            failPlayback(SourceError.message(for: error))
        }
    }

    /// Starts the file on AVAudioEngine. Returns false if the engine or the file won't open.
    private func startEngine(fileURL: URL, track: Track, at seconds: Double) -> Bool {
        currentPathIsStream = false
        currentPathIsAppleMusic = false
        guard let file = try? AVAudioFile(forReading: fileURL), file.length > 0,
              (try? engine.play(file: file, replayGainDB: replayGain(for: track))) != nil else { return false }
        if seconds > 0 { engine.seekActivePlayer(to: seconds, in: file) }
        positionOffset = seconds
        activeFileURL = fileURL
        state.durationSeconds = file.durationSeconds
        return true
    }

    private func startStreamPlayer(asset: AVURLAsset, track: Track, at seconds: Double) async {
        currentPathIsStream = true
        currentPathIsAppleMusic = false
        streamPlayer.replaceCurrentItem(with: AVPlayerItem(asset: asset))
        streamPlayer.volume = state.volume
        observeStreamPlayer(track: track)
        if seconds > 0 {
            await streamPlayer.seek(to: CMTime(seconds: seconds, preferredTimescale: 1000))
        }
        guard !Task.isCancelled else { return }
        streamPlayer.play()
    }

    /// Stops trying and says why. The track stays current, so play tries it again.
    private func failPlayback(_ message: String) {
        PLog.service.warning("playback failed: \(message, privacy: .public)")
        engine.stopPlayers()
        stopStreamPlayer()
        stopPositionTimer()
        currentPathIsStream = false
        activeFileURL = nil
        needsFullStart = true
        isResolving = false
        playbackError = message
        state.status = .paused
        updateNowPlayingPlaybackRate(0)
        writeStateToAppGroupNow()
    }

    private var lyricsTask: Task<Void, Never>?
    private func loadLyrics(for track: Track) {
        lyricsTask?.cancel()
        currentLyrics = []
        isLoadingLyrics = true
        lyricsTask = Task {
            let lines = await lyricsService.lyrics(for: track)
            // By now the next song may be on.
            guard !Task.isCancelled else { return }
            currentLyrics = lines
            isLoadingLyrics = false
        }
    }

    /// Reads the real tags of a cloud file that has just arrived, and updates the library,
    /// the queue and the player with them.
    private func readDetails(of track: Track, from fileURL: URL) async {
        let meta = await MetadataReader().read(url: fileURL)
        var updated = LibraryStore.shared.tracks[track.id] ?? track
        updated.apply(meta)
        if let art = meta.artworkData, !art.isEmpty {
            let key = ArtworkFetchService.generateCacheKey(artist: updated.artist, album: updated.album)
            if !artworkCache.hasArtwork(forKey: key) { artworkCache.store(imageData: art, forKey: key) }
            updated.artworkCacheKey = key
        }
        guard updated != track else { return }
        if LibraryStore.shared.tracks[track.id] != nil { LibraryStore.shared.update(track: updated) }
        for i in queue.tracks.indices where queue.tracks[i].id == track.id { queue.tracks[i] = updated }
        guard state.currentTrackID == track.id else { return }
        showNowPlaying(updated)
    }

    private func showNowPlaying(_ track: Track) {
        state.nowPlayingTitle = track.title
        state.nowPlayingArtist = track.artist
        state.nowPlayingAlbum = track.album
        state.nowPlayingArtworkCacheKey = track.artworkCacheKey
        updateNowPlayingInfo(track: track)
    }

    /// Re-stages the next track after the queue, shuffle or repeat setting has changed.
    private func refreshStagedTrack() {
        guard !isResolving, !needsFullStart, !isCrossfading, sleepTimer != .endOfSong,
              !currentPathIsStream, !currentPathIsAppleMusic, !currentPathIsCast,
              activeFileURL != nil,
              state.status == .playing || state.status == .paused else { return }
        let next = queue.nextTrack
        guard next?.id != staged?.trackID else { return }
        staged = nil
        engine.clearStaging()
        discardStaleDownloads()
        if let next { Task { await preScheduleNext(next) } }
    }

    private func observeStreamPlayer(track: Track) {
        streamStatusObservation?.invalidate()
        streamFailureObservation?.invalidate()
        if let obs = streamObserver {
            streamPlayer.removeTimeObserver(obs)
            streamObserver = nil
        }
        // Watch for stream end — use a generation counter so stale end notifications
        // (e.g. from a track that ended while we were awaiting a URL) are ignored.
        if let obs = streamEndObserver { NotificationCenter.default.removeObserver(obs) }
        streamEndGeneration += 1
        let capturedGen = streamEndGeneration
        streamEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: streamPlayer.currentItem, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.streamEndGeneration == capturedGen else { return }
                self.handleTrackFinished()
            }
        }
        // Without these two, a dead station or a refused file looks like it is playing.
        streamFailureObservation = streamPlayer.currentItem?.observe(\.status) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let error = item.error
            Task { @MainActor [weak self] in
                guard let self, self.streamEndGeneration == capturedGen else { return }
                let isRadio: Bool = if case .webRadio = track.uri { true } else { false }
                let cause = (error as NSError?)?.userInfo[NSUnderlyingErrorKey] as? NSError
                self.failPlayback(isRadio
                    ? "This station can't be played right now. It may be off the air, or the address may have changed."
                    : cause?.domain == NSURLErrorDomain
                        ? SourceError.message(for: URLError(URLError.Code(rawValue: cause!.code)))
                        : "This file can't be played. It may be damaged or in a format iOS doesn't support.")
            }
        }
        streamStatusObservation = streamPlayer.observe(\.timeControlStatus) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.streamEndGeneration == capturedGen, self.currentPathIsStream else { return }
                switch status {
                case .playing: self.state.status = .playing
                case .waitingToPlayAtSpecifiedRate where self.state.status == .playing:
                    self.state.status = .buffering
                default: break
                }
            }
        }
        // Stream time updates
        let interval = CMTime(seconds: 0.5, preferredTimescale: 1000)
        streamObserver = streamPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self else { return }
            Task { @MainActor in
                self.state.positionSeconds = time.seconds
                // Update duration once known
                if let dur = self.streamPlayer.currentItem?.duration, dur.isNumeric {
                    self.state.durationSeconds = dur.seconds
                }
                self.writeStateToAppGroup()
            }
        }
    }

    private func stopStreamPlayer() {
        streamEndGeneration += 1   // invalidate any pending stream-end notification
        streamPlayer.pause()
        streamPlayer.replaceCurrentItem(with: nil)
        streamStatusObservation?.invalidate()
        streamStatusObservation = nil
        streamFailureObservation?.invalidate()
        streamFailureObservation = nil
        if let obs = streamObserver { streamPlayer.removeTimeObserver(obs) }
        streamObserver = nil
        if let obs = streamEndObserver { NotificationCenter.default.removeObserver(obs) }
        streamEndObserver = nil
    }

    // MARK: - Apple Music playback

    private func stopMusicPlayer() {
        guard currentPathIsAppleMusic else { return }
        musicPlayer.stop()
        musicPlayerSubscription?.cancel()
        musicPlayerSubscription = nil
        currentPathIsAppleMusic = false
    }

    private func playWithMusicPlayer(track: Track, musicItemID: MusicItemID, startAt seconds: Double) async {
        currentPathIsStream = false
        currentPathIsAppleMusic = true

        do {
            guard let song = try await AppleMusicService.song(for: musicItemID) else {
                guard !Task.isCancelled else { return }
                failPlayback("Apple Music couldn't find this song."); return
            }
            guard !Task.isCancelled else { return }
            musicPlayer.queue = [song]
            if seconds > 0 { musicPlayer.playbackTime = seconds }
            try await musicPlayer.play()
            guard !Task.isCancelled else { return }
            // Cache artwork while we have the Song object.
            let artKey = "applemusic:\(musicItemID.rawValue)"
            Task { await AppleMusicService.cacheArtwork(for: song, key: artKey) }
        } catch {
            guard !Task.isCancelled else { return }
            currentPathIsAppleMusic = false
            failPlayback("Apple Music couldn't play this song. Check your subscription and that Kenopsia may use Apple Music.")
            return
        }

        state.status = .playing
        playingTrackID = track.id
        gaplessExpectedGeneration = playGeneration
        state.currentTrackID = track.id
        state.durationSeconds = track.durationSeconds
        state.positionSeconds = seconds
        state.nowPlayingTitle = track.title
        state.nowPlayingArtist = track.artist
        state.nowPlayingAlbum = track.album
        state.nowPlayingArtworkCacheKey = track.artworkCacheKey
            ?? ArtworkFetchService.generateCacheKey(artist: track.artist, album: track.album)
        updateNowPlayingInfo(track: track)
        startPositionTimer()

        // Observe MusicPlayer state so we can sync pause/stop changes back to PlaybackState.
        musicPlayerSubscription = musicPlayer.state.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.currentPathIsAppleMusic else { return }
                let status = self.musicPlayer.state.playbackStatus
                switch status {
                case .playing:  self.state.status = .playing
                case .paused:
                    // ApplicationMusicPlayer reports .paused (not .stopped) when a
                    // track finishes naturally. Distinguish from a real user-pause by
                    // checking whether playback reached the end of the track.
                    let pos = self.musicPlayer.playbackTime
                    let dur = self.state.durationSeconds
                    if dur > 0, pos >= dur - 1.5 {
                        self.handleTrackFinished()
                    } else if pos < 0.5, dur > 0 {
                        // Position resets to ~0 when track ends on some iOS versions
                        self.handleTrackFinished()
                    } else {
                        self.state.status = .paused
                    }
                case .stopped, .interrupted:
                    self.handleTrackFinished()
                default: break
                }
            }
    }

    private func preScheduleNext(_ track: Track) async {
        PLog.scheduler.debug("preScheduleNext: start '\(track.title, privacy: .public)'")
        // The song that is playing needs the connection more.
        if let current = queue.currentTrack, current.id != track.id, let download = downloads[current.id] {
            _ = try? await download.finishedFile()
            guard queue.nextTrack?.id == track.id else { return }
        }
        // Apple Music is DRM-only, and radio or a plain web address may never end:
        // none of them can be fetched ahead of time.
        switch track.uri {
        case .appleMusicID, .webRadio, .remoteURL:
            return
        case .localFile, .subsonicID, .dlnaURL, .cloudFile:
            break
        }
        // Server and cloud songs are downloaded ahead of time, the same way resolveAndPlay
        // does it, so they get gapless and crossfade too. If the user skips to this track
        // meanwhile, resolveAndPlay shares the download or reuses the file.
        guard let fileURL = try? await playableFile(for: track),
              let file = try? AVAudioFile(forReading: fileURL) else {
            PLog.scheduler.warning("preScheduleNext: BAIL, failed to fetch/open file for '\(track.title, privacy: .public)'")
            return
        }
        // The download can take a while. Leave the players alone if playback has stopped or
        // is starting another song, or if a crossfade is running: the staging player is then
        // the one fading out, and onCrossfadeCompleted stages the next track afterwards.
        guard activeFileURL != nil, !isResolving, !isCrossfading, staged?.trackID != track.id,
              sleepTimer != .endOfSong else { return }
        // Only schedule if we're still on the engine path and the track we're
        // pre-scheduling for is still the actual next track. If a transition
        // happened while we were resolving the URL, the player slots have
        // swapped and scheduling now would corrupt the active player.
        guard !currentPathIsStream, !currentPathIsAppleMusic, !currentPathIsCast,
              queue.nextTrack?.id == track.id else {
            PLog.scheduler.warning("preScheduleNext: BAIL — guard failed (stream=\(self.currentPathIsStream, privacy: .public) appleMusic=\(self.currentPathIsAppleMusic, privacy: .public) cast=\(self.currentPathIsCast, privacy: .public) nextTrackMatch=\(self.queue.nextTrack?.id == track.id, privacy: .public)) for '\(track.title, privacy: .public)'")
            return
        }
        PLog.scheduler.debug("preScheduleNext: calling scheduleNext for '\(track.title, privacy: .public)'")
        engine.scheduleNext(file: file)
        staged = (track.id, file.url, file.durationSeconds)
    }

    // MARK: - Cast session lifecycle

    /// Called when a Cast session becomes active. Stops local playback and
    /// begins casting the current track to the connected device.
    private func handleCastSessionStarted() {
        // Apple Music tracks are DRM-protected and cannot be cast.
        // If that's what's playing, leave it running locally and do nothing else.
        if let track = queue.currentTrack, case .appleMusicID = track.uri {
            return
        }
        engine.stopPlayers()
        stopStreamPlayer()
        stopMusicPlayer()
        currentPathIsCast = true
        guard let track = queue.currentTrack else { return }
        let resumeAt = state.positionSeconds
        playGeneration += 1
        playTask?.cancel()
        playTask = Task { await self.castCurrentTrack(track: track, startAt: resumeAt) }
    }

    /// Called when the Cast session ends (user disconnects or session drops).
    /// Leaves the song paused on the phone where the speaker was: someone who stops casting
    /// wants silence, not the music from their pocket.
    private func handleCastSessionEnded(resumeFrom seconds: Double) {
        guard currentPathIsCast else { return }
        currentPathIsCast = false
        Task { await CastHTTPServer.shared.stop() }
        playGeneration += 1
        playTask?.cancel()
        isResolving = false
        stopPositionTimer()
        guard state.status != .stopped, let track = queue.currentTrack else { return }
        activeFileURL = nil
        staged = nil
        needsFullStart = true
        show(track, pausedAt: seconds > 0 ? seconds : state.positionSeconds)
        updateNowPlayingPlaybackRate(0)
        writeStateToAppGroupNow()
    }

    /// Resolves the stream URL for `track` and loads it onto the Chromecast receiver.
    /// For local files, starts the CastHTTPServer and registers the file so the
    /// Chromecast can pull it over the local network. Apple Music tracks (DRM) are
    /// unsupported and result in a stopped state.
    private func castCurrentTrack(track: Track, startAt seconds: Double = 0) async {
        print("[Cast] castCurrentTrack: '\(track.title)' at \(seconds)s")
        state.status = .buffering

        // Apple Music tracks are DRM-protected and cannot be streamed to Chromecast.
        // Fall back to local Apple Music playback for this track.
        if case .appleMusicID = track.uri {
            print("[Cast] Track is Apple Music DRM — falling back to local Apple Music")
            currentPathIsCast = false
            await resolveAndPlay(track: track, startAt: seconds)
            return
        }

        do {
            let url = try await sourceResolver.localURL(for: track)
            print("[Cast] Resolved URL: \(url)")
            guard !Task.isCancelled else { return }

            let castURL: URL
            if url.isFileURL {
                await CastHTTPServer.shared.start()
                guard let httpURL = await CastHTTPServer.shared.register(
                    fileURL: url,
                    trackID: track.id,
                    format: track.format
                ) else {
                    print("[Cast] HTTP server register returned nil (no local IP?)")
                    state.status = .stopped; return
                }
                castURL = httpURL
            } else {
                castURL = url
            }

            guard !Task.isCancelled else { return }

            let castSucceeded = ChromecastService.shared.cast(track: track, streamURL: castURL, startAt: seconds)

            guard castSucceeded else {
                print("[Cast] cast() returned false — remoteClient nil. Falling back to local.")
                // remoteClient wasn't ready yet; fall back to local playback.
                currentPathIsCast = false
                Task { await CastHTTPServer.shared.stop() }
                await resolveAndPlay(track: track, startAt: seconds)
                return
            }

            print("[Cast] Cast started successfully")
            state.status = .playing
            playingTrackID = track.id
            state.currentTrackID = track.id
            state.durationSeconds = track.durationSeconds
            state.positionSeconds = seconds
            state.nowPlayingTitle = track.title
            state.nowPlayingArtist = track.artist
            state.nowPlayingAlbum = track.album
            state.nowPlayingArtworkCacheKey = track.artworkCacheKey
                ?? ArtworkFetchService.generateCacheKey(artist: track.artist, album: track.album)
            updateNowPlayingInfo(track: track)
            startPositionTimer()
            loadLyrics(for: track)
        } catch {
            state.status = .stopped
        }
    }

    private func resumePlayback() {
        isInterrupted = false
        if needsFullStart {
            play(startAt: state.positionSeconds)
            return
        }
        if needsReload || !engine.hasSongLinedUp, !currentPathIsStream, !currentPathIsAppleMusic, !currentPathIsCast {
            state.status = .playing
            handleEngineConfigChange()
            updateNowPlayingPlaybackRate(1)
            return
        }
        if currentPathIsCast {
            ChromecastService.shared.resume()
        } else if currentPathIsAppleMusic {
            Task { try? await musicPlayer.play() }
        } else if currentPathIsStream {
            streamPlayer.play()
        } else {
            // Fast path: if the engine is running and the player is still connected,
            // a simple play() call on the paused node resumes instantly.
            if engine.isActivePlayerConnected, let isPlaying = try? engine.resume() {
                state.status = isPlaying ? .playing : .buffering
                updateNowPlayingPlaybackRate(isPlaying ? 1 : 0)
                return
            } else {
                // Engine was stopped (route change, interruption) — do a full play()
                // which re-resolves the file and restarts the engine.
                play()
                return
            }
        }
        state.status = .playing
        updateNowPlayingPlaybackRate(1)
    }

    private func handleTrackFinished() {
        // Prevent re-entrant calls (position-timer safety net + completion callback).
        guard !isAdvancingTrack else {
            PLog.service.debug("handleTrackFinished: skipped — isAdvancingTrack=true")
            return
        }
        // Discard stale callbacks: if the user manually navigated to a different
        // track (next/previous/queue-tap), playingTrackID will no longer match the
        // queue's current track. The real play() call will handle state correctly.
        guard queue.currentTrack?.id == playingTrackID else {
            PLog.service.debug("handleTrackFinished: skipped — trackID mismatch (current=\(self.queue.currentTrack?.title ?? "nil", privacy: .public) playing=\(self.playingTrackID?.uuidString ?? "nil", privacy: .public))")
            return
        }
        PLog.service.debug("handleTrackFinished: advancing from '\(self.queue.currentTrack?.title ?? "?", privacy: .public)' stagingReady=\(self.engine.stagingIsReady, privacy: .public) xfade=\(self.engine.crossfadeDuration, privacy: .public)s")
        isAdvancingTrack = true
        defer { isAdvancingTrack = false }
        crossfadeTriggeredForCurrentTrack = false
        if let track = queue.currentTrack {
            statsStore.record(played: track)
        }
        if sleepTimer == .endOfSong {
            setSleepTimer(nil)
            stopAtNextSong()
            return
        }
        // Repeat One takes the same route: its "next" track is itself. Restarting it with
        // play() cut off the last seconds whenever crossfade was on.
        if queue.nextIndex != nil {
            if currentPathIsCast || currentPathIsStream || currentPathIsAppleMusic {
                // Streams and Apple Music tracks can't use gapless engine handoff;
                // just advance the index and call play() to start the next item.
                queue.moveToNext()
                play()
            } else {
                // Local file: attempt gapless handoff to the pre-scheduled staging player.
                // For crossfade: set the incoming track's ReplayGain BEFORE the transition
                // so crossfadeToStaging uses the correct target volume for the new track.
                if engine.crossfadeDuration > 0, let nextTrack = queue.nextTrack {
                    let nextGain = replayGain(for: nextTrack)
                    engine.preparePendingReplayGain(nextGain)
                }
                let ready = staged.flatMap { $0.trackID == queue.nextTrack?.id ? $0 : nil }
                staged = nil
                let transitioned = ready != nil && engine.transition(crossfade: engine.crossfadeDuration > 0)
                queue.moveToNext()
                if transitioned { discardStaleDownloads() }
                if !transitioned {
                    // Staging player had nothing queued (preScheduleNext failed).
                    // Fall back to a full resolve-and-play for the next track.
                    PLog.service.warning("handleTrackFinished: transition failed — calling play() fallback for '\(self.queue.currentTrack?.title ?? "?", privacy: .public)'")
                    play()
                    return
                }
                state.status = .playing
                activeFileURL = ready?.fileURL
                isCrossfading = engine.crossfadeDuration > 0
                stallTickCount = 0
                lastObservedPosition = -1
                PLog.service.debug("handleTrackFinished: transition OK → '\(self.queue.currentTrack?.title ?? "?", privacy: .public)'")
                if let track = queue.currentTrack {
                    playingTrackID = track.id   // update so the next completion is accepted
                    gaplessExpectedGeneration = playGeneration
                    // For gapless (no crossfade): apply ReplayGain immediately so the new
                    // active player plays at the right volume from the first sample.
                    // For crossfade: the ramp's final asyncAfter step applies
                    // pendingActivePlayerVolume. Calling applyReplayGain here would
                    // immediately set the volume to the target, then the first ramp step
                    // (i=0, fires on the next run-loop tick) resets it back to fadeIn(0)=0,
                    // making the new track briefly loud then silent — no audible crossfade.
                    if engine.crossfadeDuration == 0 {
                        let rg = UserDefaults.standard.string(forKey: "replayGainMode") == "album"
                            ? (track.replayGainAlbum ?? track.replayGainTrack)
                            : track.replayGainTrack
                        engine.applyReplayGain(rg)
                    }
                    state.currentTrackID = track.id
                    state.durationSeconds = ready?.duration ?? track.durationSeconds
                    if track.durationSeconds <= 0, let url = activeFileURL {
                        Task { await self.readDetails(of: track, from: url) }
                    }
                    state.positionSeconds = 0
                    state.nowPlayingTitle = track.title
                    state.nowPlayingArtist = track.artist
                    state.nowPlayingAlbum = track.album
                    state.nowPlayingArtworkCacheKey = track.artworkCacheKey
                    positionOffset = 0
                    updateNowPlayingInfo(track: track)
                    writeStateToAppGroupNow()
                    loadLyrics(for: track)
                    Task {
                        if let key = await ArtworkFetchService.shared.fetchIfNeeded(for: track) {
                            state.nowPlayingArtworkCacheKey = key
                            if state.currentTrackID == track.id {
                                updateNowPlayingInfo(track: track, artworkKey: key)
                            }
                        }
                    }
                    // For gapless: pre-schedule the next-next track immediately — the old
                    // player is already stopped so scheduleNext() can reuse it safely.
                    // For crossfade: the old player is still fading out. Pre-scheduling now
                    // would call stagingPlayer.stop() on the fading player, killing the fade.
                    // Instead, onCrossfadeCompleted fires when the ramp finishes and the old
                    // player has stopped, then pre-schedules from there.
                    if engine.crossfadeDuration == 0 {
                        if let next = queue.nextTrack { Task { await preScheduleNext(next) } }
                    }
                }
            }
        } else {
            state.status = .stopped
            stopPositionTimer()
        }
    }

    /// Leaves the next song ready to play from its start, without playing it.
    private func stopAtNextSong() {
        engine.stopPlayers()
        stopStreamPlayer()
        stopMusicPlayer()
        if currentPathIsCast { ChromecastService.shared.pause() }
        stopPositionTimer()
        if queue.nextIndex != nil { queue.moveToNext() }
        guard let track = queue.currentTrack else { return }
        activeFileURL = nil
        needsFullStart = true
        staged = nil
        isCrossfading = false
        show(track, pausedAt: 0)
        updateNowPlayingPlaybackRate(0)
        writeStateToAppGroupNow()
    }

    /// Shows a song that isn't loaded as paused.
    private func show(_ track: Track, pausedAt seconds: Double) {
        var new = state
        new.status = .paused
        new.currentTrackID = track.id
        new.positionSeconds = seconds
        new.durationSeconds = track.durationSeconds
        new.nowPlayingTitle = track.title
        new.nowPlayingArtist = track.artist
        new.nowPlayingAlbum = track.album
        new.nowPlayingArtworkCacheKey = track.artworkCacheKey
            ?? ArtworkFetchService.generateCacheKey(artist: track.artist, album: track.album)
        state = new
    }

    /// Called when the AudioEngine already performed a gapless player swap in its
    /// completion callback (on the audio thread) to avoid the main-actor hop latency.
    /// We just need to advance the queue and update metadata here.
    private func handleGaplessTransitionComplete() {
        // If play() was called manually between the engine swap and this handler
        // executing on the main actor, this callback is stale. Discard it.
        guard gaplessExpectedGeneration == playGeneration else {
            PLog.service.debug("handleGaplessTransitionComplete: stale (gen \(self.gaplessExpectedGeneration, privacy: .public) != play \(self.playGeneration, privacy: .public))")
            return
        }
        guard queue.currentTrack?.id == playingTrackID else {
            PLog.service.debug("handleGaplessTransitionComplete: stale (trackID mismatch)")
            return
        }
        PLog.service.debug("handleGaplessTransitionComplete: advancing from '\(self.queue.currentTrack?.title ?? "?", privacy: .public)'")
        if let track = queue.currentTrack {
            statsStore.record(played: track)
        }
        let ready = staged
        staged = nil
        guard queue.nextIndex != nil else {
            engine.stopPlayers()
            state.status = .stopped
            stopPositionTimer()
            return
        }
        guard let ready, ready.trackID == queue.nextTrack?.id else {
            // The queue changed in the last moment, so the engine moved on to a song that
            // is no longer next. Start the right one.
            queue.moveToNext()
            play()
            return
        }
        activeFileURL = ready.fileURL
        if queue.repeatMode == .one {
            // Repeat-one: the engine already transitioned to the same track's file
            // (since nextTrack == currentTrack for repeat-one). Just reset position
            // and pre-schedule the next repeat.
            state.positionSeconds = 0
            positionOffset = 0
            writeStateToAppGroupNow()
            if let next = queue.nextTrack { Task { await preScheduleNext(next) } }
            return
        }
        queue.moveToNext()
        discardStaleDownloads()
        state.status = .playing
        stallTickCount = 0
        lastObservedPosition = -1
        crossfadeTriggeredForCurrentTrack = false
        if let track = queue.currentTrack {
            playingTrackID = track.id
            gaplessExpectedGeneration = playGeneration
            let replayGain = UserDefaults.standard.string(forKey: "replayGainMode") == "album"
                ? (track.replayGainAlbum ?? track.replayGainTrack)
                : track.replayGainTrack
            engine.applyReplayGain(replayGain)
            state.currentTrackID = track.id
            state.durationSeconds = ready.duration
            if track.durationSeconds <= 0 {
                Task { await self.readDetails(of: track, from: ready.fileURL) }
            }
            state.positionSeconds = 0
            state.nowPlayingTitle = track.title
            state.nowPlayingArtist = track.artist
            state.nowPlayingAlbum = track.album
            state.nowPlayingArtworkCacheKey = track.artworkCacheKey
            positionOffset = 0
            updateNowPlayingInfo(track: track)
            writeStateToAppGroupNow()
            loadLyrics(for: track)
            Task {
                if let key = await ArtworkFetchService.shared.fetchIfNeeded(for: track) {
                    state.nowPlayingArtworkCacheKey = key
                    if state.currentTrackID == track.id {
                        updateNowPlayingInfo(track: track, artworkKey: key)
                    }
                }
            }
            if let next = queue.nextTrack { Task { await preScheduleNext(next) } }
        }
    }

    // MARK: - Position timer
    private func startPositionTimer() {
        stopPositionTimer()
        positionTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.tickPosition() }
        }
    }

    private func stopPositionTimer() {
        positionTimer?.invalidate()
        positionTimer = nil
    }

    private func tickPosition() {
        // Cast: sync position from ChromecastService's polled media status.
        if currentPathIsCast {
            let pos = ChromecastService.shared.castPositionSeconds
            let dur = ChromecastService.shared.castDurationSeconds
            state.positionSeconds = pos
            if dur > 0 { state.durationSeconds = dur }
            writeStateToAppGroup()
            // Stall-detect end-of-track (same heuristic used for AVAudioEngine path).
            if state.status == .playing, dur > 0, pos >= dur - 0.5 {
                if abs(pos - lastObservedPosition) < 0.01 {
                    stallTickCount += 1
                    if stallTickCount >= 4 {
                        stallTickCount = 0
                        handleTrackFinished()
                    }
                } else {
                    stallTickCount = 0
                }
            }
            lastObservedPosition = pos
            return
        }
        guard !currentPathIsStream else { return }  // stream uses periodic observer
        if currentPathIsAppleMusic {
            let playbackTime = musicPlayer.playbackTime
            let mpState = musicPlayer.state.playbackStatus
            state.positionSeconds = playbackTime
            writeStateToAppGroup()
            // Detect end-of-track for Apple Music: if the player reports stopped/paused
            // and we think we're still playing, the track ended naturally.
            if state.status == .playing {
                if mpState == .stopped || mpState == .interrupted {
                    handleTrackFinished()
                } else if state.durationSeconds > 0, playbackTime >= state.durationSeconds - 0.5 {
                    // Near end - check if position stalled
                    if abs(playbackTime - lastObservedPosition) < 0.01 {
                        stallTickCount += 1
                        if stallTickCount >= 3 {
                            stallTickCount = 0
                            handleTrackFinished()
                        }
                    } else {
                        stallTickCount = 0
                    }
                } else {
                    stallTickCount = 0
                }
                lastObservedPosition = playbackTime
            }
            return
        }
        guard state.status == .playing else {
            stallTickCount = 0
            return
        }
        engine.checkMetering()
        let player = engine.activePlayer
        guard let nodeTime = player.lastRenderTime,
              nodeTime.isSampleTimeValid,
              let playerTime = player.playerTime(forNodeTime: nodeTime) else {
            // Player node has no render time — might have finished and stopped.
            // If we're supposedly playing, this is likely end-of-track.
            stallTickCount += 1
            PLog.stall.debug("tickPosition: lastRenderTime nil — stallCount=\(self.stallTickCount, privacy: .public) track='\(self.queue.currentTrack?.title ?? "?", privacy: .public)'")
            if stallTickCount >= 3 {
                PLog.stall.warning("tickPosition: stall limit reached (nil lastRenderTime) — calling handleTrackFinished")
                stallTickCount = 0
                // iOS stopped the sound without saying so: go on with this song, not the next.
                if engine.hasSongLinedUp { handleTrackFinished() } else { handleEngineConfigChange() }
            }
            return
        }
        let format = player.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return }
        let seconds = Double(playerTime.sampleTime) / format.sampleRate + positionOffset
        state.positionSeconds = seconds
        writeStateToAppGroup()

        // Crossfade trigger: start the crossfade transition N seconds before track end.
        // Only fires once per track (guarded by crossfadeTriggeredForCurrentTrack).
        let xfade = engine.crossfadeDuration
        if !crossfadeTriggeredForCurrentTrack,
           xfade > 0,
           state.durationSeconds > xfade,
           engine.stagingIsReady,
           seconds >= state.durationSeconds - xfade {
            crossfadeTriggeredForCurrentTrack = true
            handleTrackFinished()
            return
        }

        // Safety net: detect end-of-track if the completion callback failed to fire.
        // If position hasn't advanced for multiple timer ticks while we think we're
        // playing, the track has ended and the callback was lost.
        if abs(seconds - lastObservedPosition) < 0.01 {
            stallTickCount += 1
            if stallTickCount >= 3, state.durationSeconds > 0,
               seconds >= state.durationSeconds - 0.5 {
                PLog.stall.warning("tickPosition: stall limit reached (pos stalled at \(seconds, privacy: .public)/\(self.state.durationSeconds, privacy: .public)) — calling handleTrackFinished")
                stallTickCount = 0
                handleTrackFinished()
            }
        } else {
            stallTickCount = 0
        }
        lastObservedPosition = seconds
    }

    // MARK: - Now Playing Info Center
    private func updateNowPlayingInfo(track: Track, artworkKey: String? = nil) {
        // Append to recents the first time we see this track. recordStarted dedupes
        // against the head of the list, so artwork-update re-calls are no-ops.
        statsStore.recordStarted(track)

        var info: [String: Any] = [
            MPMediaItemPropertyTitle:            track.title,
            MPMediaItemPropertyArtist:           track.artist,
            MPMediaItemPropertyAlbumTitle:       track.album,
            MPMediaItemPropertyPlaybackDuration: track.durationSeconds,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: state.positionSeconds,
            // Also called when a cover or tags arrive, and by then the song may be paused.
            MPNowPlayingInfoPropertyPlaybackRate: state.status == .paused || state.status == .stopped ? 0.0 : 1.0,
            MPMediaItemPropertyMediaType: MPMediaType.music.rawValue
        ]
        let resolvedKey = artworkKey ?? track.artworkCacheKey
        if let key = resolvedKey {
            // Prefer the full-resolution image for CarPlay / lock screen / Now Playing widget;
            // fall back to grid (300 px) if the full size hasn't been generated yet.
            let largest = artworkCache.fullImage(forKey: key) ?? artworkCache.gridImage(forKey: key)
            if let largest {
                let cache = artworkCache
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: largest.size) { requested in
                    // Return the smallest cached size that satisfies the request to save memory.
                    if max(requested.width, requested.height) <= 64,
                       let thumb = cache.thumbnailImage(forKey: key) { return thumb }
                    if max(requested.width, requested.height) <= 300,
                       let grid = cache.gridImage(forKey: key) { return grid }
                    return largest
                }
            }
        }
        if let albumArtist = Optional(track.albumArtist), !albumArtist.isEmpty {
            info[MPMediaItemPropertyAlbumArtist] = albumArtist
        }
        if let trackNumber = track.trackNumber {
            info[MPMediaItemPropertyAlbumTrackNumber] = trackNumber
        }
        if let disc = track.discNumber {
            info[MPMediaItemPropertyDiscNumber] = disc
        }
        if !track.genre.isEmpty {
            info[MPMediaItemPropertyGenre] = track.genre
        }
        let q = queue
        info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = q.currentIndex
        info[MPNowPlayingInfoPropertyPlaybackQueueCount] = q.tracks.count
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = (state.status == .playing) ? .playing : .paused
    }

    private func updateNowPlayingPlaybackRate(_ rate: Float) {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = state.positionSeconds
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        // CarPlay (iOS 13+) uses playbackState rather than playbackRate alone
        // to drive the play/pause icon. Mirror it explicitly.
        MPNowPlayingInfoCenter.default().playbackState = (rate > 0) ? .playing : .paused
    }

    // MARK: - Remote Command Center
    private func setupRemoteCommandCenter() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.addTarget { [weak self] _ in
            self?.resumeOrPlay(); return .success
        }
        cc.pauseCommand.addTarget { [weak self] _ in
            guard let self else { return .success }
            // AirPods and many Bluetooth remotes send pauseCommand for both
            // pause and resume taps. Toggle based on current state so a single
            // gesture works correctly in both directions.
            if self.state.status == .paused {
                self.resumeOrPlay()
            } else {
                self.pause()
            }
            return .success
        }
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlayPause(); return .success
        }
        cc.nextTrackCommand.addTarget { [weak self] _ in
            self?.next(); return .success
        }
        cc.previousTrackCommand.addTarget { [weak self] _ in
            self?.previous(); return .success
        }
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let e = event as? MPChangePlaybackPositionCommandEvent {
                self?.seek(to: e.positionTime)
            }
            return .success
        }
    }

    /// Always resumes or starts playback. Used by the lock screen play command.
    private func resumeOrPlay() {
        if state.status == .paused {
            resumePlayback()
        } else {
            play()
        }
    }

    // MARK: - Engine Configuration Change (Route Switch)
    /// Called when AVAudioEngine restarts after a route change (headphones, AirPlay, etc.).
    /// Player nodes lose their scheduled buffers, so we reschedule from the current position.
    private func handleEngineConfigChange() {
        // Only relevant if we were playing via the engine path.
        guard !currentPathIsStream, !currentPathIsAppleMusic, !currentPathIsCast,
              !isResolving, !needsFullStart,
              state.status != .stopped,
              let track = queue.currentTrack else { return }
        // Paused: line the song up again when it is wanted.
        needsReload = state.status == .paused
        if needsReload { staged = nil; return }
        let position = state.positionSeconds
        // Still downloading: start again from here.
        guard let url = activeFileURL else { return play(startAt: position) }

        staged = nil
        isCrossfading = false
        Task {
            guard let file = try? AVAudioFile(forReading: url) else {
                // Still downloading: start again from here.
                play(startAt: position)
                return
            }
            // Paused in the meantime.
            guard state.status != .paused else { needsReload = true; return }
            do {
                try engine.resumeActivePlayer(at: position, in: file)
                // resumeActivePlayer reschedules from `position`, which resets the
                // node's sampleTime to 0. tickPosition computes the reported position
                // as sampleTime/sampleRate + positionOffset, so without this the
                // reported position drops by `position` and never climbs back —
                // the crossfade trigger (seconds >= duration - xfade) then never fires
                // and every transition after a route change is a hard cut.
                positionOffset = position
                crossfadeTriggeredForCurrentTrack = false
                // The engine restart cleared the staging node's scheduled buffers, so
                // the next track has to be pre-scheduled again. Without this the
                // staging player is empty and the crossfade fades into silence.
                if let next = queue.nextTrack {
                    await preScheduleNext(next)
                }
            } catch {
                // Engine truly broken -- fall back to AVPlayer for this track
                currentPathIsStream = true
                let item = AVPlayerItem(url: url)
                streamPlayer.replaceCurrentItem(with: item)
                streamPlayer.volume = state.volume
                await streamPlayer.seek(to: CMTime(seconds: position, preferredTimescale: 1000))
                streamPlayer.play()
                observeStreamPlayer(track: track)
            }
        }
    }

    // MARK: - Audio Interruption Handling
    private func setupInterruptionHandling() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let info = notification.userInfo,
                      let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
                // A phone call or Siri doesn't stop a speaker.
                guard !self.currentPathIsCast else { return }

                switch type {
                case .began:
                    // System paused our audio (phone call, Siri, etc.)
                    guard self.state.status == .playing || self.state.status == .buffering else { return }
                    self.isInterrupted = true
                    self.pause()
                case .ended:
                    // Check if we should resume
                    let options = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let shouldResume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                    if shouldResume, self.isInterrupted, self.state.status == .paused {
                        self.resumePlayback()
                    }
                @unknown default:
                    break
                }
            }
        }
    }

    // MARK: - Speakers and headphones
    /// Pauses when the speaker or headphones that were playing are gone.
    private func setupRouteHandling() {
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let value = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: value) == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated { self?.handleSpeakerLost() }
        }
    }

    private func handleSpeakerLost() {
        // Apple Music does this itself, and a Google speaker has nothing to do with it.
        guard !currentPathIsCast, !currentPathIsAppleMusic else { return }
        // Not a phone call: the music stays paused until someone presses play.
        isInterrupted = false
        guard state.status != .stopped else { return }
        if state.status != .paused { pause() }
        if !currentPathIsStream {
            engine.suspend()
            needsReload = true
            staged = nil
        }
        updateNowPlayingPlaybackRate(0)
        writeStateToAppGroupNow()
    }

    // MARK: - App Group state (for widget and launch restore)
    private func writeStateToAppGroup() {
        // Throttle: writing the full queue to disk every 500ms causes main-thread
        // hitching for large queues. Only write at most once every 5 seconds for
        // position updates; explicit state changes (track change, stop) call
        // writeStateToAppGroupNow() directly.
        let now = Date()
        guard now.timeIntervalSince(lastAppGroupWriteDate) >= 5.0 else { return }
        writeStateToAppGroupNow()
    }

    private func writeStateToAppGroupNow() {
        lastAppGroupWriteDate = Date()
        let defaults = UserDefaults(suiteName: "group.net.mohome.kenopsia")
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(state) {
            defaults?.set(data, forKey: "playerState")
        }
        if let data = try? encoder.encode(queue) {
            defaults?.set(data, forKey: "playerQueue")
        }
    }

    /// Restores queue from the App Group defaults (called once at launch).
    func restoreQueue() {
        let defaults = UserDefaults(suiteName: "group.net.mohome.kenopsia")
        guard let data = defaults?.data(forKey: "playerQueue"),
              let savedQueue = try? JSONDecoder().decode(Queue.self, from: data) else { return }
        // Replace the entire queue object with the decoded one to preserve
        // shuffledOrder and all other internal state exactly as persisted.
        queue.restore(from: savedQueue)

        // Show the song that was on, paused where it was, so one tap carries on.
        guard let track = queue.currentTrack,
              let stateData = defaults?.data(forKey: "playerState"),
              let old = try? JSONDecoder().decode(PlayerState.self, from: stateData),
              old.status != .stopped, old.currentTrackID == track.id else { return }
        let live = track.durationSeconds <= 0 && old.durationSeconds <= 0
        needsFullStart = true
        show(track, pausedAt: live ? 0 : old.positionSeconds)
        if track.durationSeconds <= 0 { state.durationSeconds = old.durationSeconds }
    }

    // MARK: - Demo / screenshot support
#if DEBUG
    /// Injects a static playback state and queue without triggering audio.
    /// Only used by DemoDataProvider for App Store screenshot automation.
    func setDemoState(_ demoState: PlayerState, queue demoQueue: Queue) {
        stopPositionTimer()
        state = demoState
        queue.replace(with: demoQueue.tracks, startAt: demoQueue.currentIndex)
        currentLyrics = ["Rain on the roof and the kettle on", "A quiet street, the lights are low", "The radio is playing slow",
                         "We leave the window open wide", "And let the evening come inside", "A train goes by on the other side of the river and the town",
                         "Nobody here, but still a sound", "The empty rooms go round and round", "The street light hums along below", "One more song, and then we go home"]
            .enumerated().map { LyricsLine(id: UUID(), timestampSeconds: 20 + Double($0) * 15, text: $1) }
    }
#endif
}

// MARK: - BackgroundTime
/// Keeps the app awake for a short job. Ends itself if iOS calls time.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid
    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

private extension AVAudioFile {
    var durationSeconds: Double {
        let rate = processingFormat.sampleRate
        return rate > 0 ? Double(length) / rate : 0
    }
}
