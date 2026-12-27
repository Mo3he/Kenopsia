import Foundation
import Observation

// MARK: - LibraryStore
/// In-memory library, persisted to disk as JSON in the App Group container.
/// All mutations happen on the MainActor; reads are safe from any context.
@MainActor
final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()

    @Published private(set) var tracks: [UUID: Track] = [:] { didSet { revision += 1 } }
    @Published private(set) var albums: [String: Album] = [:] { didSet { revision += 1 } }
    @Published private(set) var artists: [String: Artist] = [:] { didSet { revision += 1 } }
    @Published private(set) var playlists: [UUID: Playlist] = [:] { didSet { revision += 1 } }
    /// Goes up with every change, so lists made from the library can be kept until then.
    private(set) var revision = 0

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let storageURL: URL

    /// Copies the user took out, and the song each was a copy of, by their `stableKey`s. The
    /// files still exist, so without this the next scan would bring them back. Kept next to
    /// the library.
    @Published private(set) var removedCopies: [String: String] = [:]
    private var copiesURL: URL {
        storageURL.deletingPathExtension().appendingPathExtension("copies.json")
    }

    /// A library in a file of its own, for tests.
    init(storageURL: URL) {
        self.storageURL = storageURL
        load()
    }

    private init() {
        let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: "group.net.mohome.kenopsia")
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        storageURL = container.appendingPathComponent("library.json")
        load()
    }

    // MARK: - Mutations
    /// Merge a batch of newly scanned tracks from a source.
    /// Existing tracks with the same URI path are updated in-place; new ones are inserted.
    /// `stillPresent` is given by a complete folder scan: the keys of every file in it. A file
    /// that turns up in a new place while an entry with the same folder and name has lost its
    /// own is the same song moved (iOS can move the app's folders in an update), so it keeps
    /// its favourites, play counts and place in playlists.
    func merge(tracks newTracks: [Track], from sourceID: MusicSourceID, stillPresent: Set<String>? = nil) {
        let newTracks = withoutRemovedCopies(newTracks)
        // Build a URI-keyed lookup of existing tracks for this source so rescans update rather than duplicate.
        var byURI: [String: UUID] = [:]
        for (id, track) in tracks where track.source == sourceID {
            byURI[track.uri.stableKey] = id
        }
        if let stillPresent {
            var lost: [String: [UUID]] = [:]
            for (key, id) in byURI where !stillPresent.contains(key) {
                if let tail = tracks[id]?.uri.localPathTail { lost[tail, default: []].append(id) }
            }
            let arrivals = Dictionary(grouping: newTracks.filter { byURI[$0.uri.stableKey] == nil }) { $0.uri.localPathTail }
            for (tail, moved) in arrivals where moved.count == 1 {
                guard let tail, let ids = lost[tail], ids.count == 1 else { continue }
                byURI[moved[0].uri.stableKey] = ids[0]
            }
        }
        // Every change to a published dictionary copies it, so change a copy once.
        var tracks = self.tracks
        for var track in newTracks {
            if let existingID = byURI[track.uri.stableKey] {
                // Preserve accumulated stats from the existing record.
                if let existing = tracks[existingID] {
                    // A scan can only guess at cloud files (duration 0). Once a track has been
                    // played its real tags are known, so don't replace them with the guess.
                    if track.durationSeconds <= 0, existing.durationSeconds > 0 {
                        if existing.uri != track.uri { tracks[existingID]?.uri = track.uri }
                        continue
                    }
                    track = Track(
                        id: existingID,
                        title: track.title, artist: track.artist, albumArtist: track.albumArtist,
                        album: track.album, genre: track.genre, moreGenres: track.moreGenres, year: track.year,
                        trackNumber: track.trackNumber, discNumber: track.discNumber,
                        composer: track.composer, comment: track.comment,
                        source: track.source, uri: track.uri, format: track.format,
                        durationSeconds: track.durationSeconds, fileSizeBytes: track.fileSizeBytes,
                        bitrateBps: track.bitrateBps, sampleRateHz: track.sampleRateHz,
                        bitDepth: track.bitDepth, channelCount: track.channelCount,
                        artworkCacheKey: track.artworkCacheKey ?? existing.artworkCacheKey,
                        replayGainTrack: track.replayGainTrack, replayGainAlbum: track.replayGainAlbum,
                        playCount: existing.playCount, lastPlayedAt: existing.lastPlayedAt,
                        dateAdded: existing.dateAdded,
                        isFavourited: existing.isFavourited, isExplicit: track.isExplicit || existing.isExplicit,
                        bpm: track.bpm, acoustID: track.acoustID ?? existing.acoustID,
                        rating: existing.rating
                    )
                }
                tracks[existingID] = track
            } else {
                tracks[track.id] = track
            }
        }
        self.tracks = tracks
        rebuildDerivedCollections()
        save()
        NotificationCenter.default.post(name: .libraryDidChange, object: nil)
    }

    /// The local files of a source by path, for a scan to compare with.
    func localTracks(from sourceID: MusicSourceID) -> [String: Track] {
        var result: [String: Track] = [:]
        for track in tracks.values where track.source == sourceID {
            if case .localFile(let path) = track.uri { result[path] = track }
        }
        return result
    }

    /// Every song of these albums, in order.
    func songs(in albums: [Album]) -> [Track] {
        albums.flatMap(\.trackIDs).compactMap { tracks[$0] }
    }

    func update(track: Track) {
        tracks[track.id] = track
        rebuildDerivedCollections()
        save()
    }

    /// Updates `artworkCacheKey` on every track that belongs to the given album.
    /// Called after ArtworkFixer stores art under the canonical key so library
    /// rows and the Fixer's own scan both find the artwork on the next refresh.
    func setArtworkCacheKey(_ key: String, forAlbumID albumID: String) {
        guard let album = albums[albumID] else { return }
        var tracks = self.tracks
        for trackID in album.trackIDs {
            tracks[trackID]?.artworkCacheKey = key
        }
        self.tracks = tracks
        rebuildDerivedCollections()
        save()
    }

    func delete(trackID: UUID) {
        tracks.removeValue(forKey: trackID)
        rebuildDerivedCollections()
        save()
        NotificationCenter.default.post(name: .libraryDidChange, object: nil)
    }

    /// Takes copies of songs out of the library, in one go. `keepers` says which song stays for
    /// each one; it takes the copy's place in playlists and gets its heart and plays.
    func removeCopies(keepers: [UUID: UUID]) {
        var removed = removedCopies
        for (id, keeperID) in keepers where id != keeperID {
            guard let copy = tracks[id]?.uri.stableKey, let keeper = tracks[keeperID]?.uri.stableKey else { continue }
            for (key, value) in removed where value == copy { removed[key] = keeper }
            removed[copy] = keeper
            removed[keeper] = nil
        }
        setRemovedCopies(removed)
        var tracks = self.tracks
        for (id, keeperID) in keepers where id != keeperID {
            guard var keeper = tracks[keeperID], let copy = tracks.removeValue(forKey: id) else { continue }
            keeper.isFavourited = keeper.isFavourited || copy.isFavourited
            keeper.playCount += copy.playCount
            keeper.rating = max(keeper.rating, copy.rating)
            keeper.lastPlayedAt = [keeper.lastPlayedAt, copy.lastPlayedAt].compactMap { $0 }.max()
            tracks[keeperID] = keeper
        }
        let gained = keepers.values.filter { tracks[$0]?.isFavourited == true && self.tracks[$0]?.isFavourited == false }
        self.tracks = tracks

        var changed: [Playlist] = []
        for var playlist in playlists.values
        where !playlist.isReadOnly && playlist.trackIDs.contains(where: { keepers[$0] != nil && tracks[$0] == nil }) {
            var seen = Set<UUID>()
            playlist.trackIDs = playlist.trackIDs
                .map { tracks[$0] == nil ? keepers[$0] ?? $0 : $0 }
                .filter { seen.insert($0).inserted }
            playlist.dateModified = .now
            changed.append(playlist)
        }
        if !changed.isEmpty {
            playlists.merge(changed.map { ($0.id, $0) }) { $1 }
        }
        rebuildDerivedCollections()
        save()
        NotificationCenter.default.post(name: .libraryDidChange, object: nil)
        changed.forEach { NotificationCenter.default.post(name: .playlistDidChange, object: $0) }
        Set(gained).compactMap { tracks[$0] }.forEach { NotificationCenter.default.post(name: .favouriteDidChange, object: $0) }
    }

    /// The next scans bring back every copy that was taken out.
    func forgetRemovedCopies() { setRemovedCopies([:]) }

    private func setRemovedCopies(_ copies: [String: String]) {
        removedCopies = copies
        try? encoder.encode(copies).write(to: copiesURL, options: .atomic)
    }

    /// A copy stays out for as long as the song that was kept is still there.
    private func withoutRemovedCopies(_ new: [Track]) -> [Track] {
        guard !removedCopies.isEmpty else { return new }
        let kept = Set(removedCopies.values)
        let present = Set(new.map(\.uri.stableKey)).union(tracks.values.map(\.uri.stableKey)).intersection(kept)
        return new.filter { track in
            removedCopies[track.uri.stableKey].map { !present.contains($0) } ?? true
        }
    }

    func removeTracks(from sourceID: MusicSourceID) {
        tracks = tracks.filter { $0.value.source != sourceID }
        playlists = playlists.filter { $0.value.server?.sourceID != sourceID.rawValue }
        rebuildDerivedCollections()
        save()
        NotificationCenter.default.post(name: .libraryDidChange, object: nil)
    }

    /// Removes tracks from the given source whose `uri.stableKey` is not in `keepingURIKeys`.
    /// Used after a rescan to drop entries for files that no longer exist at the source.
    /// Returns the tracks that were removed so callers can clean up related state
    /// (e.g. evict offline cached files).
    @discardableResult
    func pruneTracks(from sourceID: MusicSourceID, keepingURIKeys keep: Set<String>) -> [Track] {
        let removed = tracks.values.filter { $0.source == sourceID && !keep.contains($0.uri.stableKey) }
        guard !removed.isEmpty else { return [] }
        let gone = Set(removed.map(\.id))
        tracks = tracks.filter { !gone.contains($0.key) }
        rebuildDerivedCollections()
        save()
        NotificationCenter.default.post(name: .libraryDidChange, object: nil)
        return removed
    }

    /// `fromServer` marks what ServerSync brings in, which needn't be sent back.
    func save(playlist: Playlist, fromServer: Bool = false) {
        playlists[playlist.id] = playlist
        save()
        if !fromServer { NotificationCenter.default.post(name: .playlistDidChange, object: playlist) }
    }

    func delete(playlistID: UUID, fromServer: Bool = false) {
        guard let playlist = playlists.removeValue(forKey: playlistID) else { return }
        save()
        guard !fromServer else { return }
        if let link = playlist.server { ServerSync.rememberDeleted(link) }
        NotificationCenter.default.post(name: .playlistDidChange, object: playlist)
    }

    /// Hearts changed on a server.
    func setFavourite(_ on: Bool, for ids: [UUID]) {
        guard !ids.isEmpty else { return }
        var tracks = self.tracks
        for id in ids { tracks[id]?.isFavourited = on }
        self.tracks = tracks
        save()
        PlaybackService.shared.refreshFavourites()
    }

    // MARK: - Derived collections
    private func rebuildDerivedCollections() {
        let tracks = self.tracks
        // Albums
        var albumMap: [String: Album] = [:]
        for track in tracks.values {
            let artist = track.albumArtist.isEmpty ? track.artist : track.albumArtist
            let key = Album.id(artist: artist, title: track.album)
            if let album = albumMap[key] {
                albumMap[key]?.trackIDs.append(track.id)
                // Songs of one album can be tagged "Kings of Leon" and "Kings Of Leon". Always
                // show the same one of the two.
                if track.album < album.title { albumMap[key]?.title = track.album }
                if artist < album.artist { albumMap[key]?.artist = artist }
            } else {
                albumMap[key] = Album(
                    id: key,
                    title: track.album,
                    artist: artist,
                    year: track.year,
                    genre: track.genre,
                    trackIDs: [track.id],
                    artworkCacheKey: track.artworkCacheKey
                )
            }
        }
        // Sort each album's tracks by disc number then track number so the
        // order is deterministic regardless of dictionary-iteration order.
        for key in Array(albumMap.keys) {
            albumMap[key]?.trackIDs.sort { lhsID, rhsID in
                guard let lhs = tracks[lhsID], let rhs = tracks[rhsID] else { return false }
                let lDisc = lhs.discNumber ?? 1
                let rDisc = rhs.discNumber ?? 1
                if lDisc != rDisc { return lDisc < rDisc }
                return (lhs.trackNumber ?? 0, lhs.title) < (rhs.trackNumber ?? 0, rhs.title)
            }
            // The first song with a cover, so the album doesn't change its cover by chance.
            let keys = albumMap[key]?.trackIDs.lazy.compactMap { tracks[$0]?.artworkCacheKey }
            albumMap[key]?.artworkCacheKey = keys?.first
        }

        albums = albumMap

        // Artists
        var artistMap: [String: Artist] = [:]
        for album in albumMap.values {
            let key = album.artist.lowercased()
            if var artist = artistMap[key] {
                artist.albumIDs.append(album.id)
                if album.artist < artist.name { artist.name = album.artist }
                // Prefer an album that has artwork over one that doesn't.
                if artist.artworkCacheKey == nil { artist.artworkCacheKey = album.artworkCacheKey }
                artistMap[key] = artist
            } else {
                artistMap[key] = Artist(id: key, name: album.artist, albumIDs: [album.id],
                                        artworkCacheKey: album.artworkCacheKey)
            }
        }
        artists = artistMap
    }

    // MARK: - Persistence
    private struct StoragePayload: Codable {
        var tracks: [Track]
        var playlists: [Playlist]
    }

    private func save() {
        let payload = StoragePayload(
            tracks: Array(tracks.values),
            playlists: Array(playlists.values)
        )
        if let data = try? encoder.encode(payload) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }

    private func load() {
        if let data = try? Data(contentsOf: copiesURL) {
            removedCopies = (try? decoder.decode([String: String].self, from: data)) ?? [:]
        }
        guard let data = try? Data(contentsOf: storageURL) else { return }
        guard let payload = try? decoder.decode(StoragePayload.self, from: data) else {
            // Never lose a library that can't be read: the next save would replace it.
            let copy = storageURL.deletingLastPathComponent().appendingPathComponent("library-unreadable.json")
            try? FileManager.default.removeItem(at: copy)
            try? FileManager.default.copyItem(at: storageURL, to: copy)
            return
        }
        tracks = Dictionary(uniqueKeysWithValues: payload.tracks.map { ($0.id, $0) })
        playlists = Dictionary(uniqueKeysWithValues: payload.playlists.map { ($0.id, $0) })
        rebuildDerivedCollections()
    }
}

extension Notification.Name {
    static let libraryDidChange = Notification.Name("net.mohome.kenopsia.libraryDidChange")
    /// The user turned a heart on or off. `object` is the Track.
    static let favouriteDidChange = Notification.Name("net.mohome.kenopsia.favouriteDidChange")
    /// The user made, changed or deleted a playlist. `object` is the Playlist.
    static let playlistDidChange = Notification.Name("net.mohome.kenopsia.playlistDidChange")
}
