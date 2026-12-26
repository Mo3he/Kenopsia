import Foundation
import Combine

// MARK: - PlayerViewModel
/// The single @EnvironmentObject for all playback UI.
/// Thin bridge between PlaybackService and the SwiftUI layer.
/// Every screen watches it, so it only changes when something really happens. The position,
/// which moves all the time, is in `clock` for the few views that show it.
@MainActor
final class PlayerViewModel: ObservableObject {
    // MARK: - Published (forwarded from PlaybackService)
    /// Without the position: see `clock`.
    @Published private(set) var state = PlayerState()
    let clock = PlaybackClock()
    @Published var queue = Queue()
    @Published var lyrics: [LyricsLine] = []
    @Published private(set) var isLoadingLyrics = false
    @Published var eqPreset: EQPreset = .flat
    /// Why the current track couldn't be played, or nil.
    @Published var playbackError: String?
    @Published var sleepTimer: PlaybackService.SleepTimer?
    @Published var showingNowPlaying = false
    @Published var showingQueue = false

    // MARK: - Services
    private let playback: PlaybackService
    private var cancellables = Set<AnyCancellable>()

    init(playback: PlaybackService? = nil) {
        self.playback = playback ?? PlaybackService.shared
        bind()
    }

    // MARK: - Playback commands (forwarded to service)
    func togglePlayPause() { playback.togglePlayPause() }
    func next()            { playback.next() }
    func previous()        { playback.previous() }
    func seek(to seconds: Double) { playback.seek(to: seconds) }

    func toggleFavourite() { toggleFavourite(track: queue.currentTrack) }

    func toggleFavourite(track: Track?) {
        playback.toggleFavourite(track: track)
    }

    func setSleepTimer(_ timer: PlaybackService.SleepTimer?) { playback.setSleepTimer(timer) }

    var meter: SpectrumMeter { playback.meter }
    var canShowSpectrum: Bool { playback.canShowSpectrum }

    func play(track: Track) {
        playback.enqueue(tracks: [track], playImmediately: true)
    }

    func play(tracks: [Track], startAt index: Int = 0) {
        playback.replace(with: tracks, startAt: index)
    }

    /// Jump to a specific index within the current queue without rebuilding it.
    func skipTo(index: Int) {
        playback.skipTo(index: index)
    }

    func enqueueNext(_ track: Track)  { playback.enqueue(track) }
    func enqueueLast(_ track: Track) { queue.enqueueLast(track) }

    /// Clear the queue and stop all playback.
    func clearQueue() {
        playback.stop()
        queue.replace(with: [])
    }

    func apply(eqPreset preset: EQPreset) { playback.apply(preset: preset) }

    // MARK: - Binding
    private func bind() {
        playback.$state
            .sink { [weak self] new in
                guard let self else { return }
                if clock.seconds != new.positionSeconds { clock.seconds = new.positionSeconds }
                var rest = new
                rest.positionSeconds = 0
                if rest != state { state = rest }
            }
            .store(in: &cancellables)
        playback.$queue.assign(to: &$queue)
        playback.$currentLyrics.assign(to: &$lyrics)
        playback.$isLoadingLyrics.assign(to: &$isLoadingLyrics)
        playback.$playbackError.assign(to: &$playbackError)
        playback.$sleepTimer.assign(to: &$sleepTimer)
        playback.$currentEQPreset.assign(to: &$eqPreset)
        // Queue is a class; its internal @Published properties don't propagate through
        // our @Published var queue wrapper. Forward its objectWillChange so SwiftUI
        // views that read queue.currentTrack, queue.tracks, etc. always re-render.
        playback.queue.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }
}

// MARK: - PlaybackClock
/// How far the current song is.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published fileprivate(set) var seconds: Double = 0

    func progress(of duration: Double) -> Double { duration > 0 ? seconds / duration : 0 }
}
