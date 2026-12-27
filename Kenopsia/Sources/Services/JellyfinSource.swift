import Foundation

// MARK: - JellyfinSourceAdapter
/// The music on a Jellyfin server.
///
/// Jellyfin gives out songs and pictures without a sign-in, so their addresses hold nothing
/// secret. Everything else needs a token, which the server gives for a user name and password.
actor JellyfinSourceAdapter: MusicServerAdapter {
    let sourceID: MusicSourceID
    nonisolated let session: URLSession
    nonisolated let address: ServerAddress
    private let config: SubsonicSourceConfig
    private let givenPassword: String?

    /// `password` is for trying out a source that isn't saved yet.
    init(sourceID: MusicSourceID, config: SubsonicSourceConfig, password: String? = nil, session: URLSession? = nil) {
        self.sourceID = sourceID
        self.config = config
        givenPassword = password
        self.session = session ?? SubsonicSourceAdapter.makeSession(for: config)
        address = ServerAddress(config: config, session: self.session, check: .jellyfin)
    }

    // MARK: - Sign-in
    private struct SignIn: Decodable, Equatable {
        struct User: Decodable, Equatable { let Id: String }
        let AccessToken: String
        let User: User
    }
    private var signIn: SignIn?
    private var signingIn: Task<SignIn, Error>?

    /// Many requests can start at once, and they share one sign-in.
    private func currentSignIn() async throws -> SignIn {
        if let signIn { return signIn }
        if let signingIn { return try await signingIn.value }
        let task = Task {
            let password = try givenPassword ?? KeychainHelper.shared.read(key: config.keychainKey)
            let body = try JSONEncoder().encode(["Username": config.username, "Pw": password])
            let data = try await send("POST", "/Users/AuthenticateByName", body: body, token: nil)
            return try JSONDecoder().decode(SignIn.self, from: data)
        }
        signingIn = task
        defer { signingIn = nil }
        let new = try await task.value
        signIn = new
        return new
    }

    /// Signs in and out again. Returns the number of songs the user can see.
    func testSignIn() async throws -> Int {
        let count = try await songPage(startIndex: 0, limit: 0).TotalRecordCount
        _ = try? await ask("POST", "/Sessions/Logout")
        signIn = nil
        return count
    }

    // MARK: - Requests
    private func ask(_ method: String = "GET", _ path: String, _ items: [String: String] = [:],
                     body: Data? = nil) async throws -> Data {
        let signIn = try await currentSignIn()
        var items = items
        items["userId"] = signIn.User.Id
        do {
            return try await send(method, path, items, body: body, token: signIn.AccessToken)
        } catch SourceError.authenticationFailed {
            // The token was withdrawn, for example on the server's Devices page.
            if self.signIn == signIn { self.signIn = nil }
            return try await send(method, path, items, body: body, token: currentSignIn().AccessToken)
        }
    }

    private func send(_ method: String, _ path: String, _ items: [String: String] = [:],
                      body: Data?, token: String?) async throws -> Data {
        var request = URLRequest(url: try await url(path, items))
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        // Jellyfin keeps one sign-in for each device ID.
        var header = #"MediaBrowser Client="Kenopsia", Device="Kenopsia", DeviceId="\#(sourceID)", Version="\#(version)""#
        if let token { header += #", Token="\#(token)""# }
        request.setValue(header, forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300: return data
        case 401: throw SourceError.authenticationFailed
        case 403: throw SourceError.notAllowed
        case 404: throw SourceError.fileNotFound
        case let status: throw SourceError.serverError(status: status)
        }
    }

    private func url(_ path: String, _ items: [String: String] = [:]) async throws -> URL {
        guard var comps = await URLComponents(string: address.current()), comps.host != nil else { throw SourceError.networkUnavailable }
        while comps.path.hasSuffix("/") { comps.path.removeLast() }
        comps.path += path
        comps.queryItems = items.isEmpty ? nil : items.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = comps.url else { throw SourceError.networkUnavailable }
        return url
    }

    // MARK: - Songs
    func fetchTracks() async throws -> [Track] {
        var tracks: [String: Track] = [:]
        var start = 0
        while true {
            let page = try await songPage(startIndex: start, limit: 500)
            for song in page.Items { tracks[song.Id] = song.track(sourceID: sourceID) }
            start += page.Items.count
            if start >= page.TotalRecordCount { return Array(tracks.values) }
            // Songs missing from the list would be taken out of the library.
            if page.Items.isEmpty { throw SourceError.serverError(status: 0) }
        }
    }

    private func songPage(startIndex: Int, limit: Int) async throws -> JellyfinSongs {
        let data = try await ask("/Items", [
            "includeItemTypes": "Audio", "recursive": "true", "fields": "Genres,DateCreated,MediaSources",
            "sortBy": "DateCreated,SortName", "startIndex": "\(startIndex)", "limit": "\(limit)",
        ])
        return try JSONDecoder().decode(JellyfinSongs.self, from: data)
    }

    private func ask(_ path: String, _ items: [String: String] = [:]) async throws -> Data {
        try await ask("GET", path, items)
    }

    func streamURL(for trackID: String, maxBitrate: Int?) async throws -> URL {
        guard let maxBitrate else { return try await url("/Audio/\(trackID)/stream", ["static": "true"]) }
        return try await url("/Audio/\(trackID)/stream.mp3", [
            "audioCodec": "mp3", "audioBitRate": "\(maxBitrate * 1000)", "deviceId": "\(sourceID)",
        ])
    }

    func coverURL(id: String) async -> URL? {
        try? await url("/Items/\(id)/Images/Primary", ["maxWidth": "1200", "quality": "90"])
    }

    func coverArt(id: String) async -> Data? {
        guard let url = await coverURL(id: id),
              let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              response.mimeType?.hasPrefix("image/") == true else { return nil }
        return data
    }

    func timedLyrics(songID: String) async -> [LyricsLine]? {
        guard let data = try? await ask("/Audio/\(songID)/Lyrics") else { return nil }
        return try? JSONDecoder().decode(JellyfinLyrics.self, from: data).timedLines
    }

    // MARK: - New music
    func revision() async throws -> String? {
        let data = try await ask("/Items", ["includeItemTypes": "Audio", "recursive": "true", "limit": "20",
                                            "sortBy": "DateCreated,SortName", "sortOrder": "Descending"])
        let newest = try JSONDecoder().decode(JellyfinSongs.self, from: data)
        return "\(newest.TotalRecordCount) " + newest.Items.map(\.Id).joined(separator: " ")
    }

    func startScan() async throws { _ = try await ask("POST", "/Library/Refresh") }

    func isScanning() async throws -> Bool {
        struct Job: Decodable { let Key: String?, State: String? }
        let jobs = try JSONDecoder().decode([Job].self, from: await ask("/ScheduledTasks"))
        return jobs.contains { $0.Key == "RefreshLibrary" && $0.State != "Idle" }
    }

    // MARK: - Favourites and playlists
    var account: String { "\(config.username)@\(config.serverURL)" }

    private struct Entries: Decodable {
        struct Entry: Decodable {
            let Id: String
            let Name: String?
            let `Type`: String?
            let MediaType: String?
            let Etag: String?
            let CanDelete: Bool?
            let PlaylistItemId: String?
        }
        let Items: [Entry]
    }

    private func entries(_ path: String, _ items: [String: String] = [:]) async throws -> [Entries.Entry] {
        try JSONDecoder().decode(Entries.self, from: await ask(path, items)).Items
    }

    func starredSongs() async throws -> Set<String> {
        Set(try await entries("/Items", ["includeItemTypes": "Audio", "recursive": "true", "filters": "IsFavorite"]).map(\.Id))
    }

    func setStarred(_ on: Bool, songs: [String]) async throws {
        for song in songs { _ = try await ask(on ? "POST" : "DELETE", "/UserFavoriteItems/\(song)") }
    }

    func playlists() async throws -> [ServerPlaylist] {
        try await entries("/Items", ["includeItemTypes": "Playlist", "recursive": "true", "fields": "Etag,CanDelete"])
            .filter { $0.MediaType != "Video" }
            .map { ServerPlaylist(id: $0.Id, name: $0.Name ?? "Playlist", changed: $0.Etag, isReadOnly: $0.CanDelete == false) }
    }

    func songs(inPlaylist id: String) async throws -> [String] {
        try await entries("/Playlists/\(id)/Items").map(\.Id)
    }

    func createPlaylist(name: String, songs: [String]) async throws -> String {
        struct New: Encodable { let Name: String, Ids: [String], UserId: String, MediaType = "Audio" }
        struct Made: Decodable { let Id: String }
        let body = try JSONEncoder().encode(New(Name: name, Ids: songs, UserId: await currentSignIn().User.Id))
        return try JSONDecoder().decode(Made.self, from: await ask("POST", "/Playlists", body: body)).Id
    }

    func editPlaylist(id: String, name: String?, removing: [Int], adding: [String]) async throws {
        if !removing.isEmpty {
            let entries = try await entries("/Playlists/\(id)/Items")
            let gone = removing.filter(entries.indices.contains).compactMap { entries[$0].PlaylistItemId }
            for part in gone.parts(of: 50) {
                _ = try await ask("DELETE", "/Playlists/\(id)/Items", ["entryIds": part.joined(separator: ",")])
            }
        }
        for part in adding.parts(of: 50) {
            _ = try await ask("POST", "/Playlists/\(id)/Items", ["ids": part.joined(separator: ",")])
        }
        // Last: Jellyfin can lose changes made right after giving a new playlist another name.
        if let name {
            _ = try await ask("POST", "/Playlists/\(id)", body: JSONEncoder().encode(["Name": name]))
        }
    }

    func deletePlaylist(id: String) async throws {
        // The same call deletes songs and films from the disk, so make sure of what this is.
        let item = try JSONDecoder().decode(Entries.Entry.self, from: await ask("/Items/\(id)"))
        guard item.Type == "Playlist" else { throw SourceError.notAllowed }
        _ = try await ask("DELETE", "/Items/\(id)")
    }
}

// MARK: - Answers
struct JellyfinSongs: Decodable {
    let Items: [JellyfinSong]
    let TotalRecordCount: Int
}

struct JellyfinSong: Decodable {
    let Id: String
    let Name: String?
    let Artists: [String]?
    let AlbumArtist: String?
    let Album: String?
    let AlbumId: String?
    let AlbumPrimaryImageTag: String?
    let ImageTags: [String: String]?
    let Genres: [String]?
    let ProductionYear: Int?
    let IndexNumber: Int?
    let ParentIndexNumber: Int?
    let RunTimeTicks: Int64?
    let DateCreated: String?
    let NormalizationGain: Float?
    let AlbumNormalizationGain: Float?
    let MediaSources: [File]?

    struct File: Decodable {
        let Path: String?
        let Container: String?
        let Size: Int?
        let Bitrate: Int?
        let MediaStreams: [Stream]?
    }
    struct Stream: Decodable {
        let `Type`: String?
        let BitRate: Int?
        let BitDepth: Int?
        let Channels: Int?
        let SampleRate: Int?
    }

    func track(sourceID: MusicSourceID) -> Track {
        let file = MediaSources?.first
        let audio = file?.MediaStreams?.first { $0.Type == "Audio" }
        // The container can be a list, such as "mov,mp4,m4a".
        let types = [file?.Path.map { ($0 as NSString).pathExtension }].compactMap { $0 }
            + (file?.Container ?? "").components(separatedBy: ",")
        let artist = Artists?.joined(separator: ", ") ?? ""
        let cover = AlbumPrimaryImageTag != nil ? AlbumId : ImageTags?["Primary"] != nil ? Id : nil
        // "2011-11-19T16:16:30.0000000Z"
        let added = DateCreated.flatMap { try? Date($0.prefix(19) + "Z", strategy: .iso8601) }
        return Track(
            title: Name ?? "",
            artist: artist,
            albumArtist: AlbumArtist ?? artist,
            album: Album ?? "",
            genre: Genres?.first ?? "",
            moreGenres: Genres.map { Array($0.dropFirst()) },
            year: ProductionYear,
            trackNumber: IndexNumber,
            discNumber: ParentIndexNumber,
            source: sourceID,
            uri: .subsonicID(serverID: sourceID.rawValue, trackID: Id),
            format: types.lazy.compactMap { AudioFormat(fileExtension: $0) }.first ?? .mp3,
            durationSeconds: Double(RunTimeTicks ?? 0) / 10_000_000,
            fileSizeBytes: file?.Size,
            bitrateBps: audio?.BitRate ?? file?.Bitrate,
            sampleRateHz: audio?.SampleRate,
            bitDepth: audio?.BitDepth,
            channelCount: audio?.Channels,
            artworkCacheKey: cover.map { "subsonic_\(sourceID.rawValue)_\($0)" },
            replayGainTrack: NormalizationGain,
            replayGainAlbum: AlbumNormalizationGain,
            dateAdded: added ?? .now
        )
    }
}

struct JellyfinLyrics: Decodable {
    struct Line: Decodable { let Text: String?, Start: Int64? }
    struct Info: Decodable { let Offset: Int64? }
    let Lyrics: [Line]?
    let Metadata: Info?

    /// Nil unless every line has a time.
    var timedLines: [LyricsLine]? {
        guard let Lyrics, !Lyrics.isEmpty, Lyrics.allSatisfy({ $0.Start != nil }) else { return nil }
        return Lyrics.map {
            LyricsLine(id: UUID(), timestampSeconds: max(0, Double(($0.Start ?? 0) - (Metadata?.Offset ?? 0)) / 10_000_000),
                       text: $0.Text ?? "")
        }
    }
}
