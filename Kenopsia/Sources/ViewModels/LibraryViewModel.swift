import Foundation
import Combine

// MARK: - LibraryViewModel
/// Drives the Library tab: albums, artists, tracks, playlists, and smart playlists.
/// Also owns the scan lifecycle.
@MainActor
final class LibraryViewModel: ObservableObject {
    // MARK: - Published
    @Published var sortOrder: LibrarySortOrder = .album
    @Published var filterText = ""
    @Published var selectedSourceID: MusicSourceID? = nil
    @Published var isScanningNow = false
    @Published var scanProgress: Double = 0

    // MARK: - Lists from LibraryStore
    /// Views ask for these every time they redraw, and sorting thousands of songs takes long,
    /// so each list is kept until the library, the search text or the order changes.
    private struct ListsKey: Equatable {
        let revision: Int, order: LibrarySortOrder, filter: String, source: MusicSourceID?
    }
    private var listsKey: ListsKey?
    private var lists: [String: Any] = [:]

    private func kept<T>(_ name: String = #function, _ make: () -> T) -> T {
        let key = ListsKey(revision: store.revision, order: sortOrder, filter: filterText, source: selectedSourceID)
        if key != listsKey { (listsKey, lists) = (key, [:]) }
        if let list = lists[name] as? T { return list }
        let list = make()
        lists[name] = list
        return list
    }

    /// Every song of the chosen source, in order.
    var sourceTracks: [Track] {
        kept {
            let base = Array(store.tracks.values)
            return (selectedSourceID.map { sid in base.filter { $0.source == sid } } ?? base).sorted(by: sortOrder)
        }
    }

    var tracks: [Track] { kept { applyFilter(sourceTracks) } }

    var totalHours: Double { kept { sourceTracks.reduce(0) { $0 + $1.durationSeconds } / 3600 } }

    /// Albums with a song from the chosen source.
    private func albums(from sid: MusicSourceID) -> [Album] {
        store.albums.values.filter { $0.trackIDs.contains { store.tracks[$0]?.source == sid } }
    }

    var albums: [Album] {
        kept { (selectedSourceID.map(albums(from:)) ?? Array(store.albums.values)).sorted { $0.title < $1.title } }
    }

    var artists: [Artist] {
        kept {
            guard let sid = selectedSourceID else { return store.artists.values.sorted { $0.name < $1.name } }
            let ids = Set(albums(from: sid).map(\.id))
            return store.artists.values
                .filter { $0.albumIDs.contains { ids.contains($0) } }
                .sorted { $0.name < $1.name }
        }
    }

    var filteredAlbums: [Album] {
        guard !filterText.isEmpty else { return albums }
        return kept {
            let q = filterText.searchable
            return albums.filter { $0.title.searchable.contains(q) || $0.artist.searchable.contains(q) }
        }
    }

    var filteredArtists: [Artist] {
        guard !filterText.isEmpty else { return artists }
        return kept {
            let q = filterText.searchable
            return artists.filter { $0.name.searchable.contains(q) }
        }
    }

    /// Genres present in the current source selection.
    var genres: [Genre] { kept { GenreIndex.sortedGenres(in: tracks) } }

    var filteredGenres: [Genre] {
        guard !filterText.isEmpty else { return genres }
        return kept {
            let q = filterText.searchable
            return genres.filter { $0.name.searchable.contains(q) }
        }
    }

    var playlists: [Playlist] { kept { store.playlists.values.sorted { $0.name < $1.name } } }

    /// Playlists songs can be added to.
    var editablePlaylists: [Playlist] { playlists.filter { $0.kind == .manual && !$0.isReadOnly } }

    /// Source IDs that have at least one track in the library.
    var populatedSourceIDs: Set<MusicSourceID> { kept { Set(store.tracks.values.map(\.source)) } }

    // MARK: - Dependencies
    private let store: LibraryStore
    private let scanner: LibraryScanner
    private var cancellables = Set<AnyCancellable>()

    init(libraryStore: LibraryStore? = nil) {
        let resolvedStore = libraryStore ?? LibraryStore.shared
        self.store = resolvedStore
        self.scanner = LibraryScanner(store: resolvedStore)
        // Forward store mutations so views observing LibraryViewModel re-render immediately.
        resolvedStore.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - Accessors
    /// The artist's albums from the chosen source, newest first.
    func albums(by artist: Artist) -> [Album] {
        artist.albumIDs.compactMap { store.albums[$0] }
            .filter { album in selectedSourceID.map { sid in album.trackIDs.contains { store.tracks[$0]?.source == sid } } ?? true }
            .sorted { ($0.year ?? 0, $1.title) > ($1.year ?? 0, $0.title) }
    }

    /// Everything by the artist, album after album as on the artist's page.
    func songs(by artist: Artist) -> [Track] {
        store.songs(in: albums(by: artist)).filter { selectedSourceID == nil || $0.source == selectedSourceID }
    }

    func track(for id: UUID) -> Track? { store.tracks[id] }

    // MARK: - Scanning
    func scanLocalLibrary(urls: [URL], source: MusicSource) {
        isScanningNow = true
        Task {
            await scanner.scan(source: source, urls: urls)
            isScanningNow = false
        }
    }

    /// Scan a single folder into the library (used after Wi-Fi Transfer uploads).
    func scanFolder(_ folder: URL, for source: MusicSource) {
        Task {
            await scanner.scan(source: source, urls: [folder])
        }
    }

    // MARK: - Editing
    func update(track: Track) { store.update(track: track) }
    func delete(trackID: UUID) { store.delete(trackID: trackID) }
    func removeCopies(keepers: [UUID: UUID]) { store.removeCopies(keepers: keepers) }

    var removedCopyCount: Int { store.removedCopies.count }
    func forgetRemovedCopies() { store.forgetRemovedCopies() }

    /// Every song, whatever is being searched for or filtered in the library.
    var allTracks: [Track] { Array(store.tracks.values) }

    /// Stamps the canonical artwork cache key onto every track in the given album
    /// so that library rows and the Artwork Fixer both see the artwork immediately.
    func setArtworkCacheKey(_ key: String, forAlbumID albumID: String) {
        store.setArtworkCacheKey(key, forAlbumID: albumID)
    }

    func save(playlist: Playlist) { store.save(playlist: playlist) }
    func delete(playlistID: UUID) { store.delete(playlistID: playlistID) }

    /// Songs waiting for the name of their new playlist.
    @Published var songsForNewPlaylist: [UUID]?

    func createPlaylist(named name: String, with trackIDs: [UUID], on server: MusicSource? = nil) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var playlist = Playlist(name: name.isEmpty ? "New Playlist" : name)
        playlist.trackIDs = trackIDs
        playlist.server = server.map { ServerPlaylistLink(sourceID: $0.id.rawValue, playlistID: "", name: playlist.name, songIDs: []) }
        store.save(playlist: playlist)
    }

    /// Adds songs to a manual playlist, leaving out the ones it already has.
    func addTracks(_ trackIDs: [UUID], to playlistID: UUID) {
        guard var playlist = store.playlists[playlistID], playlist.kind == .manual else { return }
        let new = trackIDs.filter { !playlist.trackIDs.contains($0) }
        guard !new.isEmpty else { return }
        playlist.trackIDs += new
        playlist.dateModified = .now
        store.save(playlist: playlist)
    }

    /// Remove a track from a manual playlist (without deleting from library).
    func removeTrack(_ trackID: UUID, from playlistID: UUID) {
        guard var playlist = store.playlists[playlistID],
              playlist.kind == .manual else { return }
        playlist.trackIDs.removeAll { $0 == trackID }
        playlist.dateModified = .now
        store.save(playlist: playlist)
    }

    // MARK: - Smart playlists
    func resolve(smartPlaylist: Playlist) -> [Track] {
        guard smartPlaylist.kind == .smart else { return [] }
        return smartPlaylist.songs(in: store.tracks)
    }

    // MARK: - Filter
    private func applyFilter(_ tracks: [Track]) -> [Track] {
        guard !filterText.isEmpty else { return tracks }
        let q = filterText.searchable
        return tracks.filter {
            $0.title.searchable.contains(q)
            || $0.artist.searchable.contains(q)
            || $0.album.searchable.contains(q)
        }
    }
}

// MARK: - LibrarySortOrder
enum LibrarySortOrder: String, CaseIterable {
    case album, artist, title, dateAdded, recentlyPlayed

    var displayName: String {
        switch self {
        case .album:          "Album"
        case .artist:         "Artist"
        case .title:          "Title"
        case .dateAdded:      "Date Added"
        case .recentlyPlayed: "Recently Played"
        }
    }
}

private extension Track {
    /// Place on the album, disc first.
    var position: Int { (discNumber ?? 1) * 10_000 + (trackNumber ?? 0) }
}

extension [Track] {
    func sorted(by order: LibrarySortOrder) -> [Track] {
        switch order {
        case .title:          sorted { ($0.title, $0.artist) < ($1.title, $1.artist) }
        case .artist:         sorted { ($0.artist, $0.album, $0.position, $0.title) < ($1.artist, $1.album, $1.position, $1.title) }
        case .album:          sorted { ($0.album, $0.albumArtist, $0.position, $0.title) < ($1.album, $1.albumArtist, $1.position, $1.title) }
        case .dateAdded:      sorted { $0.dateAdded > $1.dateAdded }
        case .recentlyPlayed: sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
        }
    }
}

// MARK: - Playlist songs
extension Playlist {
    /// The songs in this playlist. A smart playlist works them out from its rules.
    func songs(in library: [UUID: Track]) -> [Track] {
        guard kind == .smart else { return trackIDs.compactMap { library[$0] } }
        let allTracks = Array(library.values)
        let matched = allTracks.filter { track in
            let results = rules.map { SmartPlaylistEvaluator.evaluate(rule: $0, track: track) }
            return ruleOperator == .all
                ? results.allSatisfy { $0 }
                : results.contains { $0 }
        }
        // Apply sort before the count limit
        let sorted: [Track]
        switch limit?.sortBy {
        case .mostPlayed:     sorted = matched.sorted { $0.playCount > $1.playCount }
        case .leastPlayed:    sorted = matched.sorted { $0.playCount < $1.playCount }
        case .recentlyAdded:  sorted = matched.sorted { $0.dateAdded > $1.dateAdded }
        case .recentlyPlayed: sorted = matched.sorted {
            ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast)
        }
        case .title:          sorted = matched.sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
        case .random:         sorted = matched.shuffled()
        case nil:             sorted = matched
        }
        return Array(sorted.prefix(limit?.count ?? Int.max))
    }
}

// MARK: - SmartPlaylistEvaluator
enum SmartPlaylistEvaluator {
    static func evaluate(rule: SmartPlaylistRule, track: Track) -> Bool {
        switch rule.field {
        case .title:        return match(string: track.title,  rule: rule)
        case .artist:       return match(string: track.artist, rule: rule)
        case .album:        return match(string: track.album,  rule: rule)
        case .genre:        return match(string: track.genre,  rule: rule)
        case .acoustID:     return match(string: track.acoustID ?? "", rule: rule)
        case .isLossless:   return matchBool(track.isLossless, rule: rule)
        case .isFavourited: return matchBool(track.isFavourited, rule: rule)
        case .isExplicit:   return matchBool(track.isExplicit, rule: rule)
        case .playCount:    return matchNumeric(Double(track.playCount), rule: rule)
        case .durationSeconds: return matchNumeric(track.durationSeconds, rule: rule)
        case .dateAdded:    return matchDate(track.dateAdded, rule: rule)
        case .lastPlayed:   return matchDate(track.lastPlayedAt ?? .distantPast, rule: rule)
        case .format:       return match(string: track.format.rawValue, rule: rule)
        case .year:         return matchNumeric(Double(track.year ?? 0), rule: rule)
        case .bitrateBps:   return matchNumeric(Double(track.bitrateBps ?? 0), rule: rule)
        case .sampleRateHz: return matchNumeric(Double(track.sampleRateHz ?? 0), rule: rule)
        case .bpm:          return matchNumeric(track.bpm ?? 0, rule: rule)
        case .rating:       return matchNumeric(Double(track.rating), rule: rule)
        }
    }

    private static func match(string: String, rule: SmartPlaylistRule) -> Bool {
        let v = rule.value.lowercased()
        let s = string.lowercased()
        switch rule.condition {
        case .contains:       return s.contains(v)
        case .doesNotContain: return !s.contains(v)
        case .is_:            return s == v
        case .isNot:          return s != v
        case .startsWith:     return s.hasPrefix(v)
        case .endsWith:       return s.hasSuffix(v)
        default:              return false
        }
    }

    private static func matchNumeric(_ value: Double, rule: SmartPlaylistRule) -> Bool {
        guard let threshold = Double(rule.value) else { return false }
        switch rule.condition {
        case .isGreaterThan: return value > threshold
        case .isLessThan:    return value < threshold
        case .is_:           return value == threshold
        case .isNot:         return value != threshold
        default:             return false
        }
    }

    private static func matchBool(_ value: Bool, rule: SmartPlaylistRule) -> Bool {
        switch rule.condition {
        case .isTrue:  return value
        case .isFalse: return !value
        default:       return false
        }
    }

    private static func matchDate(_ date: Date, rule: SmartPlaylistRule) -> Bool {
        guard let days = Double(rule.value) else { return false }
        let cutoff = Date().addingTimeInterval(-days * 86400)
        switch rule.condition {
        case .isInTheLast:    return date >= cutoff
        case .isNotInTheLast: return date < cutoff
        default:              return false
        }
    }
}
