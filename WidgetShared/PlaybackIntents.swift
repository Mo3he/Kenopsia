import AppIntents

// The widget's buttons. Part of both the app and the widget: iOS runs an AudioPlaybackIntent
// inside the app, starting it in the background if it isn't running.

struct TogglePlayPauseIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play or Pause"
    static var isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WIDGET
        PlaybackService.shared.togglePlayPauseOrShuffle()
        #endif
        return .result()
    }
}

struct NextTrackIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Next Song"
    static var isDiscoverable: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WIDGET
        PlaybackService.shared.next()
        #endif
        return .result()
    }
}
