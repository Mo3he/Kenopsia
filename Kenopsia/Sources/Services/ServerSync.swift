import Foundation

// MARK: - ServerLibrary
/// What a music server keeps besides the songs. Song and playlist IDs are the server's own.
protocol ServerLibrary: Sendable {
    /// Which server and user this is. Not shown anywhere.
    var account: String { get async }
    func starredSongs() async throws -> Set<String>
    func setStarred(_ on: Bool, songs: [String]) async throws
    func playlists() async throws -> [ServerPlaylist]
    func songs(inPlaylist id: String) async throws -> [String]
    /// Returns the new playlist's ID. For up to `createLimit` songs; add the rest with an edit.
    func createPlaylist(name: String, songs: [String]) async throws -> String
    /// `removing` are places in the server's current list.
    func editPlaylist(id: String, name: String?, removing: [Int], adding: [String]) async throws
    func deletePlaylist(id: String) async throws
}

struct ServerPlaylist: Equatable {
    var id: String
    var name: String
    /// Changes whenever the playlist does; nil if the server doesn't say.
    var changed: String?
    var isReadOnly = false
}

// MARK: - ServerSync
/// Keeps favourites and playlists the same in Kenopsia and on a music server (Navidrome, Jellyfin).
///
/// Compares three things: what both sides agreed on last time, what Kenopsia has and what the
/// server has. That tells who changed what, so changes made on either side survive, also when
/// the server was out of reach for a while.
@MainActor
struct ServerSync {
    var store: LibraryStore = .shared
    var defaults: UserDefaults = .standard
    nonisolated static let createLimit = 50
    /// This many hearts or playlists don't all disappear because someone deleted them.
    private static let resetLimit = 3

    func sync(sourceID: MusicSourceID, server: any ServerLibrary) async throws {
        guard !songIDs(of: sourceID).isEmpty else { return }
        // After a change of address or user it may be another server. What isn't there was
        // then never deleted, so start comparing afresh.
        let account = await server.account, key = Self.accountKey(sourceID)
        let isMoved = defaults.string(forKey: key).map { $0 != account } ?? false
        if isMoved { Self.forget(sourceID, in: defaults) }
        try await syncFavourites(sourceID, server)
        try await syncPlaylists(sourceID, server, isMoved: isMoved)
        defaults.set(account, forKey: key)
    }

    // MARK: - Favourites
    private func syncFavourites(_ sourceID: MusicSourceID, _ server: any ServerLibrary) async throws {
        let starred = try await server.starredSongs()
        let ids = songIDs(of: sourceID)
        let key = Self.favouritesKey(sourceID)
        var agreed = Set(defaults.stringArray(forKey: key) ?? [])
        // Every heart gone at once is a server that was set up again: give them back.
        if starred.isEmpty, agreed.count >= Self.resetLimit { agreed = [] }
        let remote = starred.filter { ids[$0] != nil }
        let local = Set(ids.filter { store.tracks[$0.value]?.isFavourited == true }.keys)

        store.setFavourite(true, for: remote.subtracting(agreed).subtracting(local).compactMap { ids[$0] })
        store.setFavourite(false, for: agreed.subtracting(remote).intersection(local).compactMap { ids[$0] })
        // Until the server has our changes, only its own list counts as agreed.
        defaults.set(Array(remote), forKey: key)

        let toStar = local.subtracting(agreed).subtracting(remote)
        let toUnstar = agreed.subtracting(local).intersection(remote).filter { ids[$0] != nil }
        if !toStar.isEmpty { try await server.setStarred(true, songs: Array(toStar)) }
        if !toUnstar.isEmpty { try await server.setStarred(false, songs: Array(toUnstar)) }
        defaults.set(Array(remote.union(toStar).subtracting(toUnstar)), forKey: key)
    }

    // MARK: - Playlists
    private func syncPlaylists(_ sourceID: MusicSourceID, _ server: any ServerLibrary, isMoved: Bool) async throws {
        try await deleteOnServer(sourceID, server)
        let deleted = Self.deletedPlaylists(sourceID, in: defaults)
        let all = try await server.playlists()
        let remotes = all.filter { !deleted.contains($0.id) }
        let isReset = all.isEmpty && linked(to: sourceID).count >= Self.resetLimit

        // Playlists the user asked to put on the server. Linked as soon as they exist, so a
        // lost connection halfway can't make a second one.
        var created = Set<String>()
        for playlist in linked(to: sourceID) where playlist.server?.playlistID.isEmpty == true {
            let songs = Array(serverSongs(of: playlist, sourceID).prefix(Self.createLimit))
            let id = try await server.createPlaylist(name: playlist.name, songs: songs)
            guard var now = store.playlists[playlist.id] else { continue }
            now.server = ServerPlaylistLink(sourceID: sourceID.rawValue, playlistID: id, name: playlist.name, songIDs: songs)
            store.save(playlist: now, fromServer: true)
            created.insert(id)
            try await sync(ServerPlaylist(id: id, name: playlist.name), sourceID, server)
        }

        // Playlists deleted on the server. Songs from elsewhere in them are only here, so
        // those playlists stay.
        let present = Set(remotes.map(\.id))
        let keepsMissing = isMoved || isReset
        for var playlist in linked(to: sourceID) {
            guard let link = playlist.server, !link.playlistID.isEmpty, !created.contains(link.playlistID), !present.contains(link.playlistID) else { continue }
            if keepsMissing || playlist.trackIDs.contains(where: { store.tracks[$0].map { $0.source != sourceID } ?? false }) {
                playlist.server = nil
                store.save(playlist: playlist, fromServer: true)
            } else {
                store.delete(playlistID: playlist.id, fromServer: true)
            }
        }

        for remote in remotes { try await sync(remote, sourceID, server) }
    }

    private func sync(_ remote: ServerPlaylist, _ sourceID: MusicSourceID, _ server: any ServerLibrary) async throws {
        func current() -> Playlist? { linked(to: sourceID).first { $0.server?.playlistID == remote.id } }

        if let playlist = current(), let link = playlist.server,
           remote.changed != nil, remote.changed == link.changed, link.missing == 0,
           playlist.name == link.name, serverSongs(of: playlist, sourceID) == link.songIDs { return }

        let remoteSongs = try await server.songs(inPlaylist: remote.id)
        let ids = songIDs(of: sourceID)
        let known = remoteSongs.filter { ids[$0] != nil }.uniqued()
        let missing = Set(remoteSongs).filter { ids[$0] == nil }.count

        guard let playlist = current(), let link = playlist.server else {
            var new = Playlist(name: remote.name)
            new.trackIDs = known.compactMap { ids[$0] }
            new.server = ServerPlaylistLink(sourceID: sourceID.rawValue, playlistID: remote.id, name: remote.name,
                                            songIDs: known, changed: remote.changed, missing: missing,
                                            isReadOnly: remote.isReadOnly)
            store.save(playlist: new, fromServer: true)
            return
        }

        // What the user changed here since the last time.
        let local = serverSongs(of: playlist, sourceID)
        let agreed = Set(link.songIDs)
        // An entry without a song means the library lost it, not that the user removed it.
        let isWhole = playlist.trackIDs.allSatisfy { store.tracks[$0] != nil }
        let removed = isWhole ? Set(link.songIDs.filter { ids[$0] != nil }).subtracting(local) : []
        let added = local.filter { !agreed.contains($0) && !remoteSongs.contains($0) }
        let places = remoteSongs.indices.filter { removed.contains(remoteSongs[$0]) }
        let newName = playlist.name == link.name ? nil : playlist.name

        var readOnly = remote.isReadOnly
        var pushed = false
        if !readOnly, newName != nil || !added.isEmpty || !places.isEmpty {
            do {
                try await server.editPlaylist(id: remote.id, name: newName, removing: places, adding: added)
                pushed = true
            } catch SourceError.notAllowed {
                readOnly = true
            }
        }

        let songs = pushed ? known.filter { !removed.contains($0) } + added : known
        let name = pushed ? newName ?? remote.name : remote.name
        guard var now = store.playlists[playlist.id] else { return }
        // Leave alone what the user changed while the server was answering; the next sync
        // sends it.
        if now.trackIDs == playlist.trackIDs {
            let elsewhere = now.trackIDs.filter { store.tracks[$0].map { $0.source != sourceID } ?? false }
            now.trackIDs = songs.compactMap { ids[$0] } + elsewhere
        }
        if now.name == playlist.name { now.name = name }
        now.server = ServerPlaylistLink(sourceID: sourceID.rawValue, playlistID: remote.id, name: name, songIDs: songs,
                                        changed: pushed ? nil : remote.changed, missing: missing, isReadOnly: readOnly)
        store.save(playlist: now, fromServer: true)
    }

    // MARK: - Deleting
    /// Remembers that the user deleted a playlist that is also on the server. If the server
    /// refuses (someone else's playlist), it stays hidden here.
    static func rememberDeleted(_ link: ServerPlaylistLink, in defaults: UserDefaults = .standard) {
        guard !link.playlistID.isEmpty else { return }
        let key = deletedKey(MusicSourceID(link.sourceID))
        defaults.set((defaults.stringArray(forKey: key) ?? []) + [link.playlistID], forKey: key)
    }

    /// Forgets everything about a source that is being removed.
    static func forget(_ sourceID: MusicSourceID, in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: favouritesKey(sourceID))
        defaults.removeObject(forKey: deletedKey(sourceID))
        defaults.removeObject(forKey: accountKey(sourceID))
    }

    private func deleteOnServer(_ sourceID: MusicSourceID, _ server: any ServerLibrary) async throws {
        for id in Self.deletedPlaylists(sourceID, in: defaults) {
            do { try await server.deletePlaylist(id: id) }
            catch SourceError.notAllowed { continue }
            catch SourceError.fileNotFound {}
            let left = Self.deletedPlaylists(sourceID, in: defaults).filter { $0 != id }
            defaults.set(left, forKey: Self.deletedKey(sourceID))
        }
    }

    private static func deletedPlaylists(_ sourceID: MusicSourceID, in defaults: UserDefaults) -> [String] {
        defaults.stringArray(forKey: deletedKey(sourceID)) ?? []
    }
    private static func deletedKey(_ id: MusicSourceID) -> String { "deletedServerPlaylists_\(id)" }
    private static func accountKey(_ id: MusicSourceID) -> String { "syncedAccount_\(id)" }
    private static func favouritesKey(_ id: MusicSourceID) -> String { "syncedFavourites_\(id)" }

    // MARK: - Helpers
    /// The server's song IDs and the library entries they belong to.
    private func songIDs(of sourceID: MusicSourceID) -> [String: UUID] {
        var result: [String: UUID] = [:]
        for track in store.tracks.values where track.source == sourceID {
            if case .subsonicID(_, let id) = track.uri { result[id] = track.id }
        }
        return result
    }

    private func linked(to sourceID: MusicSourceID) -> [Playlist] {
        store.playlists.values.filter { $0.server?.sourceID == sourceID.rawValue }
    }

    private func serverSongs(of playlist: Playlist, _ sourceID: MusicSourceID) -> [String] {
        playlist.trackIDs.compactMap { id in
            guard let track = store.tracks[id], track.source == sourceID,
                  case .subsonicID(_, let songID) = track.uri else { return nil }
            return songID
        }
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

// MARK: - Subsonic API
extension SubsonicSourceAdapter {
    private struct Reply: Decodable {
        struct Body: Decodable {
            struct Failure: Decodable { var code: Int? }
            struct Song: Decodable { var id: String }
            struct Starred: Decodable { var song: [Song]? }
            struct List: Decodable { var playlist: [Item]? }
            struct Item: Decodable {
                var id: String
                var name: String?
                var owner: String?
                var changed: String?
                var readonly: Bool?
                var entry: [Song]?
            }
            var status: String
            var error: Failure?
            var starred2: Starred?
            var playlists: List?
            var playlist: Item?
            struct Scan: Decodable { var scanning: Bool; var count: Int? }
            struct Albums: Decodable { var album: [Song]? }
            var scanStatus: Scan?
            var albumList2: Albums?
        }
        var body: Body
        enum CodingKeys: String, CodingKey { case body = "subsonic-response" }
    }

    var account: String { "\(username)@\(serverAddress)" }

    private func ask(_ call: String, _ items: [URLQueryItem] = []) async throws -> Reply.Body {
        let (data, response) = try await session.data(from: await apiURL(call, items))
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data).body else {
            throw SourceError.serverError(status: (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        guard reply.status == "ok" else {
            switch reply.error?.code {
            case 40, 41: throw SourceError.authenticationFailed
            case 50:     throw SourceError.notAllowed
            case 70:     throw SourceError.fileNotFound
            default:     throw SourceError.serverError(status: reply.error?.code ?? 0)
            }
        }
        return reply
    }

    func starredSongs() async throws -> Set<String> {
        Set(try await ask("getStarred2").starred2?.song?.map(\.id) ?? [])
    }

    func setStarred(_ on: Bool, songs: [String]) async throws {
        for part in songs.parts(of: 50) {
            _ = try await ask(on ? "star" : "unstar", part.map { URLQueryItem(name: "id", value: $0) })
        }
    }

    func playlists() async throws -> [ServerPlaylist] {
        try await (ask("getPlaylists").playlists?.playlist ?? []).map {
            ServerPlaylist(id: $0.id, name: $0.name ?? "Playlist", changed: $0.changed,
                           isReadOnly: $0.readonly == true
                               || ($0.owner.map { $0.lowercased() != username.lowercased() } ?? false))
        }
    }

    func songs(inPlaylist id: String) async throws -> [String] {
        try await ask("getPlaylist", [URLQueryItem(name: "id", value: id)]).playlist?.entry?.map(\.id) ?? []
    }

    func createPlaylist(name: String, songs: [String]) async throws -> String {
        let reply = try await ask("createPlaylist", [URLQueryItem(name: "name", value: name)]
            + songs.map { URLQueryItem(name: "songId", value: $0) })
        var id = reply.playlist?.id
        // Older servers don't say what they made.
        if id == nil { id = try await ask("getPlaylists").playlists?.playlist?.last { $0.name == name }?.id }
        guard let id else { throw SourceError.serverError(status: 0) }
        return id
    }

    func editPlaylist(id: String, name: String?, removing: [Int], adding: [String]) async throws {
        let playlist = URLQueryItem(name: "playlistId", value: id)
        if let name { _ = try await ask("updatePlaylist", [playlist, URLQueryItem(name: "name", value: name)]) }
        // From the end, so the places of the ones still to go stay right.
        for part in removing.sorted(by: >).parts(of: 100) {
            _ = try await ask("updatePlaylist", [playlist] + part.map { URLQueryItem(name: "songIndexToRemove", value: "\($0)") })
        }
        // Addresses can only be so long, so big changes go in parts.
        for part in adding.parts(of: 50) {
            _ = try await ask("updatePlaylist", [playlist] + part.map { URLQueryItem(name: "songIdToAdd", value: $0) })
        }
    }

    func deletePlaylist(id: String) async throws {
        _ = try await ask("deletePlaylist", [URLQueryItem(name: "id", value: id)])
    }

    // MARK: New music
    func revision() async throws -> String? {
        guard let scan = try await ask("getScanStatus").scanStatus, !scan.scanning, let count = scan.count else { return nil }
        let newest = try await ask("getAlbumList2", [URLQueryItem(name: "type", value: "newest"),
                                                     URLQueryItem(name: "size", value: "20")]).albumList2?.album ?? []
        return "\(count) " + newest.map(\.id).joined(separator: " ")
    }

    func startScan() async throws { _ = try await ask("startScan") }

    func isScanning() async throws -> Bool { try await ask("getScanStatus").scanStatus?.scanning == true }
}

extension Array {
    func parts(of size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
