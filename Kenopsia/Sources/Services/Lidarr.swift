import Foundation

// MARK: - Lidarr
/// The user's own Lidarr, which keeps track of the albums they want: the pictures it has
/// downloaded, what is missing, and what is on its way.
struct Lidarr {
    let address: String
    let apiKey: String
    let session: URLSession

    private static let addressKey = "lidarrAddress"
    private static let apiKeyKey = "lidarr_api_key"

    init(address: String, apiKey: String, session: URLSession = .shared) {
        var address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while address.hasSuffix("/") { address.removeLast() }
        self.address = address.isEmpty || address.contains("://") ? address : "http://" + address
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
    }

    // MARK: Connection
    /// Nil when the user hasn't connected one.
    static func saved(session: URLSession = .shared) -> Lidarr? {
        guard let address = UserDefaults.standard.string(forKey: addressKey),
              let key = try? KeychainHelper.shared.read(key: apiKeyKey) else { return nil }
        return Lidarr(address: address, apiKey: key, session: session)
    }

    func save() throws {
        try KeychainHelper.shared.save(key: Self.apiKeyKey, value: apiKey)
        UserDefaults.standard.set(address, forKey: Self.addressKey)
    }

    static func disconnect() {
        UserDefaults.standard.removeObject(forKey: addressKey)
        KeychainHelper.shared.delete(key: apiKeyKey)
    }

    // MARK: Pictures
    struct Artist: Decodable {
        struct Picture: Decodable { let coverType: String }
        let id: Int
        let artistName: String
        let images: [Picture]?
        var hasPicture: Bool { images?.contains { $0.coverType == "poster" } == true }
    }

    func artists() async throws -> [Artist] {
        try JSONDecoder().decode([Artist].self, from: await get("/api/v1/artist"))
    }

    func picture(of artist: Artist) async throws -> Data {
        try await get("/api/v1/mediacover/artist/\(artist.id)/poster.jpg")
    }

    // MARK: Albums
    struct Album: Decodable, Identifiable {
        struct Owner: Decodable { let artistName: String }
        let id: Int
        let title: String
        let artist: Owner?
        let releaseDate: String?
        let albumType: String?

        /// A day, the same one everywhere.
        var day: String? {
            // Year 1 is how Lidarr says it doesn't know.
            guard let releaseDate, !releaseDate.hasPrefix("0001"), let date = try? Date(String(releaseDate.prefix(10)), strategy: .iso8601.year().month().day()) else { return nil }
            var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
            style.timeZone = .gmt
            return date.formatted(style)
        }
    }

    struct Page<Item: Decodable>: Decodable {
        let records: [Item]
        let totalRecords: Int
    }

    func missing(page: Int) async throws -> Page<Album> {
        try await read("/api/v1/wanted/missing", ["page": "\(page)", "pageSize": "50", "includeArtist": "true",
                                                  "sortKey": "releaseDate", "sortDirection": "descending"])
    }

    /// What comes out in the next six months.
    func upcoming(from now: Date = .now) async throws -> [Album] {
        let albums: [Album] = try await read("/api/v1/calendar", [
            "start": now.ISO8601Format(), "end": (now + 183 * 86_400).ISO8601Format(), "includeArtist": "true",
        ])
        return albums.sorted { ($0.releaseDate ?? "") < ($1.releaseDate ?? "") }
    }

    func cover(ofAlbum id: Int) async throws -> Data { try await get("/api/v1/mediacover/album/\(id)/cover-250.jpg") }

    /// Whether Lidarr should look for this album.
    func setWanted(_ on: Bool, album: Int) async throws {
        try await send("PUT", "/api/v1/album/monitor", ["albumIds": [album], "monitored": on])
    }

    // MARK: Downloads
    struct Download: Decodable, Identifiable {
        struct Message: Decodable { let messages: [String]? }
        let id: Int
        let title: String?
        let album: Album?
        let artist: Album.Owner?
        let size: Double?
        let sizeleft: Double?
        let status: String?
        let trackedDownloadState: String?
        let errorMessage: String?
        let statusMessages: [Message]?

        var progress: Double { size.map { $0 > 0 ? min(max(1 - (sizeleft ?? 0) / $0, 0), 1) : 0 } ?? 0 }
        var problem: String? { errorMessage ?? statusMessages?.compactMap { $0.messages?.first }.first }
        var stateName: String {
            switch trackedDownloadState?.lowercased() {
            case "importpending", "importblocked": "Waiting to be added"
            case "importing": "Being added to your music"
            case "imported": "Done"
            case "failed", "downloadfailed", "importfailed", "failedpending": "Failed"
            default:
                switch status?.lowercased() {
                case "paused": "Paused"
                case "queued", "delay": "Waiting"
                case "completed": "Downloaded"
                default: "\(Int(progress * 100))%"
                }
            }
        }
    }

    func downloads() async throws -> [Download] {
        let page: Page<Download> = try await read("/api/v1/queue", [
            "page": "1", "pageSize": "100", "includeArtist": "true", "includeAlbum": "true",
        ])
        return page.records
    }

    /// Stops a download and removes what has been downloaded of it.
    func cancel(_ download: Download) async throws {
        _ = try await get("/api/v1/queue/\(download.id)?removeFromClient=true&blocklist=false", method: "DELETE")
    }

    // MARK: Commands
    /// Without an indexer Lidarr has nowhere to look for music.
    func canSearch() async throws -> Bool {
        struct Indexer: Decodable { let enableAutomaticSearch: Bool? }
        let all: [Indexer] = try await read("/api/v1/indexer")
        return all.contains { $0.enableAutomaticSearch != false }
    }

    func search(forAlbum id: Int) async throws {
        try await send("POST", "/api/v1/command", ["name": "AlbumSearch", "albumIds": [id]])
    }

    func scanFolder() async throws { try await send("POST", "/api/v1/command", ["name": "RescanFolders"]) }

    // MARK: Finding and adding
    /// An artist or album Lidarr can add. It wants everything it said about it back.
    struct Found: Identifiable {
        let id: String
        let isArtist: Bool
        let title: String
        let detail: String
        let isAdded: Bool
        fileprivate let object: [String: Any]
    }

    enum Wanted: String { case all, future, none }

    func find(_ words: String) async throws -> [Found] {
        let data = try await get(Self.path("/api/v1/search", ["term": words]), timeout: 40)
        let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
        return list.compactMap { item in
            guard let id = item["foreignId"] as? String else { return nil }
            if let artist = item["artist"] as? [String: Any], let name = artist["artistName"] as? String {
                let about = [artist["artistType"], artist["disambiguation"]].compactMap { $0 as? String }.filter { !$0.isEmpty }
                return Found(id: "artist " + id, isArtist: true, title: name, detail: about.joined(separator: " \u{00B7} "),
                             isAdded: artist["id"] as? Int ?? 0 > 0, object: artist)
            }
            guard let album = item["album"] as? [String: Any], let title = album["title"] as? String else { return nil }
            let artist = (album["artist"] as? [String: Any])?["artistName"] as? String
            let year = (album["releaseDate"] as? String).map { String($0.prefix(4)) }.flatMap { $0 == "0001" ? nil : $0 }
            let isKnown = album["id"] as? Int ?? 0 > 0
            return Found(id: "album " + id, isArtist: false, title: title,
                         detail: [artist, year, album["albumType"] as? String].compactMap { $0 }.joined(separator: " \u{00B7} "),
                         // Lidarr lists all albums of its artists, but doesn't look for all of them.
                         isAdded: isKnown && album["monitored"] as? Bool == true, object: album)
        }
    }

    /// Adds to the first music folder, with the settings the user gave that folder in Lidarr.
    func add(_ found: Found, wanting wanted: Wanted = .all) async throws {
        if !found.isArtist, let id = found.object["id"] as? Int, id > 0 { return try await setWanted(true, album: id) }
        struct Folder: Decodable { let path: String; let defaultQualityProfileId: Int?, defaultMetadataProfileId: Int? }
        let folders: [Folder] = try await read("/api/v1/rootfolder")
        guard let folder = folders.first else { throw LidarrError.noFolder }
        let canSearch = (try? await canSearch()) == true

        var artist = found.isArtist ? found.object : found.object["artist"] as? [String: Any] ?? [:]
        if artist["id"] as? Int ?? 0 == 0 {
            artist["qualityProfileId"] = folder.defaultQualityProfileId ?? 1
            artist["metadataProfileId"] = folder.defaultMetadataProfileId ?? 1
            artist["rootFolderPath"] = folder.path
            artist["monitored"] = true
            // For one album, not everything else by the same artist too.
            artist["monitorNewItems"] = found.isArtist && wanted != .none ? "all" : "none"
            artist["addOptions"] = ["monitor": found.isArtist ? wanted.rawValue : "none",
                                    "searchForMissingAlbums": found.isArtist && wanted == .all && canSearch] as [String: Any]
        }
        if found.isArtist { return try await send("POST", "/api/v1/artist", artist) }
        var album = found.object
        album["artist"] = artist
        album["monitored"] = true
        album["addOptions"] = ["searchForNewAlbum": canSearch]
        try await send("POST", "/api/v1/album", album)
    }

    // MARK: Requests
    private static func path(_ path: String, _ items: [String: String]) -> String {
        var comps = URLComponents()
        comps.path = path
        if !items.isEmpty { comps.queryItems = items.map { URLQueryItem(name: $0.key, value: $0.value) } }
        // URLComponents leaves "+" alone, and servers read it as a space.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return comps.string ?? path
    }

    private func read<Answer: Decodable>(_ path: String, _ items: [String: String] = [:]) async throws -> Answer {
        try JSONDecoder().decode(Answer.self, from: await get(Self.path(path, items), timeout: 20))
    }

    private func send(_ method: String, _ path: String, _ body: [String: Any]) async throws {
        _ = try await get(path, method: method, body: JSONSerialization.data(withJSONObject: body), timeout: 40)
    }

    private func get(_ path: String, method: String = "GET", body: Data? = nil, timeout: Double = 8) async throws -> Data {
        guard let url = URL(string: address + path), url.host != nil else { throw SourceError.networkUnavailable }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        // In a header, so it doesn't end up in the logs of a server in between.
        request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300: return data
        case 400:
            // Lidarr explains what is wrong with a request.
            struct Problem: Decodable { let errorMessage: String? }
            guard let text = (try? JSONDecoder().decode([Problem].self, from: data))?.first?.errorMessage else {
                throw SourceError.serverError(status: 400)
            }
            throw LidarrError.refused(text)
        case 401, 403: throw SourceError.authenticationFailed
        case 404: throw SourceError.fileNotFound
        case let status: throw SourceError.serverError(status: status)
        }
    }
}

enum LidarrError: LocalizedError {
    case noFolder
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .noFolder: "Lidarr has no music folder yet. Add one in Lidarr under Settings, Media Management."
        case .refused(let text): "Lidarr says: \(text)"
        }
    }
}
