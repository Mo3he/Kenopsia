import AppIntents

// Siri and the Shortcuts app.

struct ShuffleLibraryIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Shuffle My Library"
    static var description = IntentDescription("Plays all your music in random order.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try play(Array(LibraryStore.shared.tracks.values).shuffled())
        return .result()
    }
}

struct PlayFavouritesIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play My Favourites"
    static var description = IntentDescription("Plays the songs you gave a heart, shuffled.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try play(LibraryStore.shared.tracks.values.filter(\.isFavourited).shuffled())
        return .result()
    }
}

struct PlayPlaylistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play Playlist"
    static var description = IntentDescription("Plays one of your playlists.")

    @Parameter(title: "Playlist") var playlist: PlaylistEntity
    @Parameter(title: "Shuffle", default: false) var shuffle: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$playlist)") { \.$shuffle }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let songs = LibraryStore.shared.playlists[playlist.id]?.songs(in: LibraryStore.shared.tracks) ?? []
        try play(shuffle ? songs.shuffled() : songs)
        return .result()
    }
}

struct PlayVibeIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Play a Vibe"
    static var description = IntentDescription("Plays songs from your library that fit a mood.")

    @Parameter(title: "Vibe") var vibe: VibeChoice

    static var parameterSummary: some ParameterSummary { Summary("Play \(\.$vibe) music") }

    @MainActor
    func perform() async throws -> some IntentResult {
        let match = LibraryVibe.all.first { $0.id == vibe.rawValue }
        try play(match?.generate(from: Array(LibraryStore.shared.tracks.values)) ?? [])
        return .result()
    }
}

struct SleepTimerIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Sleep Timer"
    static var description = IntentDescription("Stops the music after some minutes.")

    @Parameter(title: "Minutes", default: 30, inclusiveRange: (1, 600)) var minutes: Int

    static var parameterSummary: some ParameterSummary { Summary("Stop playing in \(\.$minutes) minutes") }

    @MainActor
    func perform() async throws -> some IntentResult {
        PlaybackService.shared.setSleepTimer(.at(.now.addingTimeInterval(Double(minutes) * 60)))
        return .result()
    }
}

// MARK: - Choices
/// Raw values are the IDs in LibraryVibe.
enum VibeChoice: String, AppEnum {
    case chill, focus, energy, party
    case lateNight = "late_night"
    case feelGood = "feel_good"
    case rediscover
    case newArrivals = "new_arrivals"

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Vibe"
    static var caseDisplayRepresentations: [VibeChoice: DisplayRepresentation] = [
        .chill: "Chill", .focus: "Focus", .energy: "Energy", .party: "Party", .lateNight: "Late Night",
        .feelGood: "Feel Good", .rediscover: "Rediscover", .newArrivals: "New Arrivals",
    ]
}

struct PlaylistEntity: AppEntity {
    let id: UUID
    let name: String

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Playlist"
    static var defaultQuery = PlaylistQuery()
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct PlaylistQuery: EntityStringQuery {
    @MainActor
    private func all() -> [PlaylistEntity] {
        LibraryStore.shared.playlists.values
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { PlaylistEntity(id: $0.id, name: $0.name) }
    }

    func entities(for identifiers: [UUID]) async throws -> [PlaylistEntity] {
        await all().filter { identifiers.contains($0.id) }
    }
    func entities(matching text: String) async throws -> [PlaylistEntity] {
        await all().filter { $0.name.localizedCaseInsensitiveContains(text) }
    }
    func suggestedEntities() async throws -> [PlaylistEntity] { await all() }
}

// MARK: - Playing
private enum NothingToPlay: Error, CustomLocalizedStringResourceConvertible {
    case noSongs
    var localizedStringResource: LocalizedStringResource { "There are no songs for that in Kenopsia yet." }
}

@MainActor
private func play(_ songs: [Track]) throws {
    guard !songs.isEmpty else { throw NothingToPlay.noSongs }
    PlaybackService.shared.replace(with: songs)
}

// MARK: - Phrases for Siri
struct KenopsiaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ShuffleLibraryIntent(),
                    phrases: ["Shuffle \(.applicationName)", "Shuffle my music in \(.applicationName)", "Play my music in \(.applicationName)"],
                    shortTitle: "Shuffle Library", systemImageName: "shuffle")
        AppShortcut(intent: PlayFavouritesIntent(),
                    phrases: ["Play my favourites in \(.applicationName)", "Play my favorites in \(.applicationName)"],
                    shortTitle: "Play Favourites", systemImageName: "heart.fill")
        AppShortcut(intent: PlayPlaylistIntent(),
                    phrases: ["Play \(\.$playlist) in \(.applicationName)", "Play a playlist in \(.applicationName)"],
                    shortTitle: "Play Playlist", systemImageName: "music.note.list")
        AppShortcut(intent: PlayVibeIntent(),
                    phrases: ["Play \(\.$vibe) music in \(.applicationName)", "Play a vibe in \(.applicationName)"],
                    shortTitle: "Play a Vibe", systemImageName: "waveform")
        AppShortcut(intent: SleepTimerIntent(),
                    phrases: ["Set a sleep timer in \(.applicationName)"],
                    shortTitle: "Sleep Timer", systemImageName: "moon.zzz")
    }
}
