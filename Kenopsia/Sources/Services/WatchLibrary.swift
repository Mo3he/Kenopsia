import Foundation

// MARK: - WatchLibrary
/// Answers the Watch's questions about the library and the queue.
@MainActor
struct WatchLibrary {
    var store: LibraryStore = .shared
    var queue: Queue = PlaybackService.shared.queue

    /// Songs in a list, in the order they're shown and played.
    func songs(in list: WatchList) -> [Track] {
        let all = store.tracks.values
        switch list {
        case .allSongs:       return Array(all).sorted(by: .artist)
        case .favourites:     return all.filter(\.isFavourited).sorted(by: .title)
        case .recentlyPlayed: return Array(all.filter { $0.lastPlayedAt != nil }.sorted(by: .recentlyPlayed).prefix(100))
        case .recentlyAdded:  return Array(Array(all).sorted(by: .dateAdded).prefix(100))
        case .playlist(let id):
            guard let playlist = UUID(uuidString: id).flatMap({ store.playlists[$0] }) else { return [] }
            return playlist.songs(in: store.tracks)
        case .album(let id):
            return (store.albums[id.lowercased()]?.trackIDs ?? []).compactMap { store.tracks[$0] }
        case .artist(let id):
            return albums(of: id).flatMap(\.trackIDs).compactMap { store.tracks[$0] }
        case .search(let text):
            let words = text.lowercased().split(separator: " ")
            guard !words.isEmpty else { return [] }
            return all.filter { track in
                let haystack = "\(track.title) \(track.artist) \(track.album)".lowercased()
                return words.allSatisfy { haystack.contains($0) }
            }.sorted(by: .title)
        case .upNext, .playlists, .albums, .artists:
            return []
        }
    }

    func page(of list: WatchList, from offset: Int) -> WatchPage {
        let start = max(offset, 0)
        func cut<T>(_ all: [T], _ row: (T) -> WatchItem) -> WatchPage {
            WatchPage(items: all.dropFirst(start).prefix(WatchLink.pageSize).map(row), total: all.count)
        }
        switch list {
        case .upNext:
            // The same song can be queued twice, so the id is its place in the queue.
            return cut(queue.upcomingIndices) {
                WatchItem(id: String($0), title: Self.title(queue.tracks[$0]), subtitle: Self.filled(queue.tracks[$0].artist))
            }
        case .playlists:
            return cut(store.playlists.values.sorted { Self.before($0.name, $1.name) }) {
                WatchItem(id: $0.id.uuidString, title: $0.name, opens: .playlist($0.id.uuidString))
            }
        case .albums:
            return cut(store.albums.values.sorted { Self.before($0.title, $1.title) }, Self.row)
        case .artists:
            return cut(store.artists.values.sorted { Self.before($0.name, $1.name) }, Self.row)
        case .search(let text):
            // Artists and albums whose own name matches come before the songs.
            let words = text.lowercased().split(separator: " ")
            guard !words.isEmpty else { return WatchPage(items: [], total: 0) }
            func matches(_ name: String) -> Bool { words.allSatisfy { name.lowercased().contains($0) } }
            let artists = store.artists.values.filter { matches($0.name) }.sorted { Self.before($0.name, $1.name) }.prefix(3)
            let albums = store.albums.values.filter { matches($0.title) }.sorted { Self.before($0.title, $1.title) }.prefix(5)
            return cut(artists.map(Self.row) + albums.map(Self.row) + songs(in: list).map { Self.row($0, subtitle: $0.artist) }) { $0 }
        case .album:
            return cut(songs(in: list)) { Self.row($0, subtitle: "") }
        case .artist:
            return cut(songs(in: list)) { Self.row($0, subtitle: $0.album) }
        case .allSongs, .favourites, .recentlyPlayed, .recentlyAdded, .playlist:
            return cut(songs(in: list)) { Self.row($0, subtitle: $0.artist) }
        }
    }

    /// The songs to put in the queue and where to start.
    func queue(for request: WatchPlayRequest) -> (songs: [Track], start: Int)? {
        var songs = songs(in: request.list)
        if request.shuffle { songs.shuffle() }
        guard let id = request.songID.flatMap(UUID.init(uuidString:)) else {
            return songs.isEmpty ? nil : (songs, 0)
        }
        if let index = songs.firstIndex(where: { $0.id == id }) { return (songs, index) }
        // A random playlist can come out differently the second time.
        guard let song = store.tracks[id] else { return nil }
        return ([song] + songs, 0)
    }

    // MARK: - Rows

    private func albums(of artistID: String) -> [Album] {
        (store.artists[artistID]?.albumIDs ?? []).compactMap { store.albums[$0] }
            .sorted { ($0.year ?? .max, $0.title) < ($1.year ?? .max, $1.title) }
    }

    private static func row(_ album: Album) -> WatchItem {
        WatchItem(id: "album:\(album.id)", title: filled(album.title) ?? "Unknown Album",
                  subtitle: filled(album.artist), opens: .album(album.id))
    }

    private static func row(_ artist: Artist) -> WatchItem {
        WatchItem(id: "artist:\(artist.id)", title: filled(artist.name) ?? "Unknown Artist", opens: .artist(artist.id))
    }

    private static func row(_ track: Track, subtitle: String) -> WatchItem {
        WatchItem(id: track.id.uuidString, title: title(track), subtitle: filled(subtitle))
    }

    private static func title(_ track: Track) -> String { filled(track.title) ?? "Unknown Title" }
    private static func filled(_ text: String) -> String? { text.isEmpty ? nil : text }
    private static func before(_ a: String, _ b: String) -> Bool {
        a.localizedStandardCompare(b) == .orderedAscending
    }
}
