import Foundation
import CryptoKit
import Network

// MARK: - SourceResolver
/// Translates a TrackURI into a local URL that AVFoundation can open.
/// For remote tracks, this may involve downloading or generating a temp auth URL.
actor SourceResolver {
    static let shared = SourceResolver()

    private var adapters: [MusicSourceID: any MusicSourceAdapter] = [:]

    func register(adapter: some MusicSourceAdapter, for sourceID: MusicSourceID) {
        adapters[sourceID] = adapter
    }

    func adapter(for sourceID: MusicSourceID) -> (any MusicSourceAdapter)? {
        adapters[sourceID]
    }

    /// `original` asks for the untouched file even when the user wants smaller ones on
    /// mobile data: offline copies are kept, so they should be the real thing.
    func localURL(for track: Track, original: Bool = false) async throws -> URL {
        // Check offline cache first — works for any source type
        if let cachedURL = await OfflineCacheService.shared.localURL(for: track) {
            return cachedURL
        }

        switch track.uri {
        case .localFile(let path):
            let url = URL(fileURLWithPath: path)
            // Fast path: file is where it was stored (downloading it first if it is an
            // iCloud Drive file that isn't on the device yet).
            if FileManager.default.fileExists(atPath: url.path) || CloudFileDownloader.needsDownload(url) {
                try await CloudFileDownloader.ensureLocal(url)
                return url
            }
            // Slow path: app was reinstalled and the sandbox container UUID changed.
            // Re-anchor any Documents/-relative path to the current container.
            if let docsRange = path.range(of: "/Documents/"),
               let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let relative = String(path[docsRange.upperBound...])
                let remapped = docsURL.appendingPathComponent(relative)
                if FileManager.default.fileExists(atPath: remapped.path) { return remapped }
            }
            throw SourceError.fileNotFound

        case .remoteURL(let url):
            return url
        case .dlnaURL(let url):
            return url
        case .webRadio(let streamURL):
            return streamURL

        case .subsonicID(let serverID, let trackID):
            guard let adapter = adapters[MusicSourceID(serverID)] as? any MusicServerAdapter else {
                throw SourceError.adapterNotFound
            }
            return try await adapter.streamURL(for: trackID, maxBitrate: original ? nil : MobileData.maxBitrateNow)

        case .cloudFile(let provider, let fileID):
            // Ask the source the track came from. With two accounts of the same
            // provider, any other adapter would sign the URL with the wrong token.
            guard let adapter = adapters[track.source] as? CloudSourceAdapter,
                  adapter.provider == provider else {
                throw SourceError.adapterNotFound
            }
            return try await adapter.downloadURL(for: fileID)

        case .appleMusicID:
            // Apple Music tracks are played via ApplicationMusicPlayer in PlaybackService.
            // There is no local URL — throw so PlaybackService knows to take that path.
            throw SourceError.appleMusicTrack
        }
    }

    /// Where a Google speaker can get the song: from the music server itself, also when there is
    /// a copy on the phone, because the phone may be asleep by then. A speaker refuses a
    /// self-signed certificate, so those songs go through the phone.
    func castURL(for track: Track) async throws -> URL {
        if case .subsonicID(_, let trackID) = track.uri, let server = openServer(of: track) {
            return try await server.streamURL(for: trackID, maxBitrate: nil)
        }
        return try await localURL(for: track, original: true)
    }

    /// The same for its cover, if the server has it.
    func castCoverURL(for track: Track) async -> URL? {
        guard let key = track.artworkCacheKey else { return nil }
        if key.hasPrefix("dlna_art_") { return URL(string: String(key.dropFirst("dlna_art_".count))) }
        let prefix = "subsonic_\(track.source.rawValue)_"
        guard key.hasPrefix(prefix), let server = openServer(of: track) else { return nil }
        return await server.coverURL(id: String(key.dropFirst(prefix.count)))
    }

    private func openServer(of track: Track) -> (any MusicServerAdapter)? {
        guard let server = adapters[track.source] as? any MusicServerAdapter, server.session === URLSession.shared else { return nil }
        return server
    }

    /// The session to download this track with. A server with a self-signed
    /// certificate needs its own session, or every download is refused.
    func downloadSession(for track: Track) -> URLSession {
        (adapters[track.source] as? any MusicServerAdapter)?.session ?? .shared
    }

    /// Where a song that couldn't be reached at `url` is now, or nil when it hasn't moved,
    /// for example because the phone left home.
    func newURL(for track: Track, insteadOf url: URL) async -> URL? {
        guard let address = (adapters[track.source] as? any MusicServerAdapter)?.address,
              address.away != nil else { return nil }
        await address.forget()
        let new = await address.moved(url)
        return new == url ? nil : new
    }

    /// Forgets any cached sign-in for the track's source, so the next request signs in again.
    func refreshSignIn(for track: Track) async {
        await (adapters[track.source] as? CloudSourceAdapter)?.forgetSignIn()
    }
}

enum SourceError: Error, Equatable {
    case adapterNotFound
    case authenticationFailed
    case networkUnavailable
    case fileNotFound
    case serverError(status: Int)
    /// The server sent something that isn't an audio file.
    case notAudio
    /// An iCloud Drive (or other Files provider) file could not be downloaded.
    case cloudDownloadFailed
    /// An iCloud Drive source that has no folder yet.
    case noCloudFolder
    /// On mobile data, and the user only wants downloads on Wi-Fi.
    case wifiOnly
    /// The server doesn't let this user change something.
    case notAllowed
    /// Sentinel: Apple Music tracks have no local URL; PlaybackService handles them via ApplicationMusicPlayer.
    case appleMusicTrack
}

// MARK: - Messages for people
extension SourceError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .adapterNotFound:
            "This track's music source is no longer set up."
        case .authenticationFailed:
            "The server didn't accept the sign-in. Check the user name and password in Sources."
        case .networkUnavailable:
            "Can't reach the server. Check the address and your connection."
        case .fileNotFound:
            "The file isn't there any more. Scan the source again to update your library."
        case .serverError(let status):
            "The server reported a problem (error \(status)). Try again later."
        case .notAudio:
            "The server didn't send a playable audio file."
        case .cloudDownloadFailed:
            "The file couldn't be downloaded. Check your connection and that iCloud Drive is on."
        case .noCloudFolder:
            "Choose your music folder in iCloud Drive first."
        case .notAllowed:
            "The server doesn't allow this user to change that."
        case .wifiOnly:
            "You're on mobile data, and Kenopsia is set to download on Wi-Fi only. You can change this in Settings."
        case .appleMusicTrack:
            "This track can only be played by Apple Music."
        }
    }

    /// Plain-language text for any error met while scanning or playing.
    static func message(for error: Error) -> String {
        if let known = error as? SourceError { return known.localizedDescription }
        if error is DLNAError { return "The media server sent an answer Kenopsia couldn't read." }
        if error is DecodingError { return "The server sent an answer Kenopsia couldn't read. Check the address." }
        guard let urlError = error as? URLError else { return error.localizedDescription }
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
            return "You're offline. Check your connection and try again."
        case .timedOut:
            return "The server took too long to answer."
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return "Can't reach the server. Check the address and your connection."
        case .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid, .secureConnectionFailed:
            return "The server's security certificate isn't trusted. For a server at home, turn on \u{201C}Allow self-signed certificate\u{201D} in Sources."
        case .appTransportSecurityRequiresSecureConnection:
            return "iOS blocks unencrypted connections to this address. Use https://, or the server's IP address at home."
        default:
            return urlError.localizedDescription
        }
    }
}

// MARK: - Lenient TLS delegate (self-signed certificate support)
/// Accepts TLS certificates from specific hosts without verifying the chain.
/// Only used when the user explicitly enables "Allow self-signed certificate" for a
/// Subsonic/Navidrome source — intended for home LAN deployments.
final class LenientTLSDelegate: NSObject, URLSessionDelegate {
    let trustedHosts: Set<String>

    init(trustedHosts: Set<String>) {
        self.trustedHosts = trustedHosts
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              trustedHosts.contains(challenge.protectionSpace.host),
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: serverTrust))
    }
}

// MARK: - MusicSourceAdapter protocol
protocol MusicSourceAdapter: Actor {
    var sourceID: MusicSourceID { get }
    /// Enumerate all tracks available from this source.
    func fetchTracks() async throws -> [Track]
}

/// A music server such as Navidrome or Jellyfin: songs, covers and lyrics, and hearts and
/// playlists to keep the same. Its songs are `.subsonicID`, whichever kind of server it is.
protocol MusicServerAdapter: MusicSourceAdapter, ServerLibrary {
    nonisolated var session: URLSession { get }
    nonisolated var address: ServerAddress { get }
    /// `maxBitrate` in kbps asks the server for a smaller MP3; nil is the original file.
    func streamURL(for trackID: String, maxBitrate: Int?) async throws -> URL
    /// The server's own picture for a cover ID, or nil if it has none.
    func coverArt(id: String) async -> Data?
    /// Where a speaker with a screen can fetch that picture.
    func coverURL(id: String) async -> URL?
    func timedLyrics(songID: String) async -> [LyricsLine]?
    /// Changes when songs are added or removed. Nil when the server doesn't say, or is busy.
    func revision() async throws -> String?
    /// Makes the server look through its folders for new files. Only for administrators.
    func startScan() async throws
    func isScanning() async throws -> Bool
}

// MARK: - Concrete adapters (stubs — each filled in with full logic)

// LocalSource is handled directly by LibraryScanner + SourceResolver (local file path).
// Adapters below handle sources that require network or auth.

actor SubsonicSourceAdapter: MusicServerAdapter {
    let sourceID: MusicSourceID
    private let config: SubsonicSourceConfig
    nonisolated let session: URLSession
    nonisolated let address: ServerAddress

    init(sourceID: MusicSourceID, config: SubsonicSourceConfig, session: URLSession? = nil) {
        self.sourceID = sourceID
        self.config = config
        self.session = session ?? Self.makeSession(for: config)
        address = ServerAddress(config: config, session: self.session, check: .subsonic)
    }

    static func makeSession(for config: SubsonicSourceConfig) -> URLSession {
        let hosts = [config.serverURL, config.usableAwayURL].compactMap { $0.flatMap { URLComponents(string: $0)?.host } }
        guard config.allowsSelfSignedCertificate, !hosts.isEmpty else { return .shared }
        // Accepts self-signed certificates from this server's own addresses only.
        return URLSession(configuration: .default, delegate: LenientTLSDelegate(trustedHosts: Set(hosts)),
                          delegateQueue: nil)
    }

    func fetchTracks() async throws -> [Track] {
        let tracks = try await fetchAlbumList()
        return tracks
    }

    /// `maxBitrate` in kbps asks the server for a smaller MP3; nil is the original file.
    func streamURL(for trackID: String, maxBitrate: Int? = nil) async throws -> URL {
        let (salt, token) = try makeAuthTokens()
        var comps = await subsonicComponents(restPath: "/rest/stream.view")
        comps.queryItems = authQueryItems(salt: salt, token: token) + [
            URLQueryItem(name: "id",           value: trackID),
            URLQueryItem(name: "maxBitRate",   value: "\(maxBitrate ?? 0)"),    // 0 = original quality
            URLQueryItem(name: "format",       value: maxBitrate == nil ? "raw" : "mp3")
        ]
        guard let url = comps.url else { throw SourceError.networkUnavailable }
        return url
    }

    var username: String { config.username }
    var serverAddress: String { config.serverURL }

    /// Address of an API call, for ServerSync.
    func apiURL(_ call: String, _ items: [URLQueryItem]) async throws -> URL {
        let (salt, token) = try makeAuthTokens()
        var comps = await subsonicComponents(restPath: "/rest/\(call).view")
        comps.queryItems = authQueryItems(salt: salt, token: token) + items
        // URLComponents leaves "+" alone, and servers read it as a space.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = comps.url else { throw SourceError.networkUnavailable }
        return url
    }

    func timedLyrics(songID: String) async -> [LyricsLine]? {
        guard let url = try? await apiURL("getLyricsBySongId", [URLQueryItem(name: "id", value: songID)]),
              let (data, _) = try? await session.data(from: url) else { return nil }
        return try? JSONDecoder().decode(SubsonicLyrics.self, from: data).timedLines
    }

    func coverURL(id: String) async -> URL? {
        try? await apiURL("getCoverArt", [URLQueryItem(name: "id", value: id), URLQueryItem(name: "size", value: "1000")])
    }

    /// The server's own picture for a cover ID, or nil if it has none.
    func coverArt(id: String) async -> Data? {
        guard let cover = await picture(id: id).data else { return nil }
        return await cover == standInCover() ? nil : cover
    }

    /// Navidrome sends a picture of a record for albums without a cover, and doesn't say so.
    /// It sends the same one when asked for no cover in particular.
    private func standInCover() async -> Data? {
        if let standIn { return standIn.data }
        let answer = await picture(id: "")
        if answer.isReached { standIn = answer }
        return answer.data
    }
    private var standIn: Picture?

    /// Earlier versions kept the stand-in as if it were the cover. Takes those out, once.
    private func removeStoredStandIns() async {
        let done = "standInCoversRemoved_\(sourceID.rawValue)"
        guard !UserDefaults.standard.bool(forKey: done) else { return }
        let cover = await standInCover()
        guard standIn != nil else { return }
        if let cover {
            ArtworkCache.shared.removeCopies(of: cover, keyPrefix: "subsonic_\(sourceID.rawValue)_")
        }
        UserDefaults.standard.set(true, forKey: done)
    }

    private struct Picture { var data: Data?, isReached = false }

    private func picture(id: String) async -> Picture {
        guard let url = try? await apiURL("getCoverArt", [URLQueryItem(name: "id", value: id)]),
              let (data, response) = try? await session.data(from: url),
              let status = (response as? HTTPURLResponse)?.statusCode, status < 500 else { return Picture() }
        let isPicture = status == 200 && response.mimeType?.hasPrefix("image/") == true
        return Picture(data: isPicture ? data : nil, isReached: true)
    }

    // MARK: - Library fetch
    /// Fetches all albums via getAlbumList2, then each album's tracks via getAlbum.
    private func fetchAlbumList() async throws -> [Track] {
        var offset = 0
        let size = 500
        var allTracks: [Track] = []

        while true {
            let (salt, token) = try makeAuthTokens()
            var comps = await subsonicComponents(restPath: "/rest/getAlbumList2.view")
            comps.queryItems = authQueryItems(salt: salt, token: token) + [
                URLQueryItem(name: "type",   value: "alphabeticalByArtist"),
                URLQueryItem(name: "size",   value: "\(size)"),
                URLQueryItem(name: "offset", value: "\(offset)")
            ]
            guard let url = comps.url else { break }
            let (data, _) = try await session.data(from: url)
            let response = try JSONDecoder().decode(SubsonicResponse<AlbumList2>.self, from: data)
            guard response.isOK else { throw SourceError.authenticationFailed }
            let albums = response.subsonicResponse.albumList2?.album ?? []
            if albums.isEmpty { break }

            // Fetch each album's tracks concurrently (up to 8 at a time) to avoid
            // the N+1 serial-request bottleneck on large libraries.
            let batchedTracks = try await withThrowingTaskGroup(of: [Track].self) { group in
                var pending = albums
                var results: [Track] = []
                let concurrency = 8

                // Seed initial batch
                for album in pending.prefix(concurrency) {
                    group.addTask { try await self.fetchAlbumTracks(albumID: album.id) }
                }
                pending = Array(pending.dropFirst(min(concurrency, pending.count)))

                for try await tracks in group {
                    results.append(contentsOf: tracks)
                    if let next = pending.first {
                        pending.removeFirst()
                        group.addTask { try await self.fetchAlbumTracks(albumID: next.id) }
                    }
                }
                return results
            }
            allTracks.append(contentsOf: batchedTracks)
            offset += albums.count
            if albums.count < size { break }
        }
        await removeStoredStandIns()
        return allTracks
    }

    private func fetchAlbumTracks(albumID: String) async throws -> [Track] {
        let (salt, token) = try makeAuthTokens()
        var comps = await subsonicComponents(restPath: "/rest/getAlbum.view")
        comps.queryItems = authQueryItems(salt: salt, token: token) + [
            URLQueryItem(name: "id", value: albumID)
        ]
        guard let url = comps.url else { return [] }
        let (data, _) = try await session.data(from: url)
        let response = try JSONDecoder().decode(SubsonicResponse<AlbumDetail>.self, from: data)
        // An album deleted meanwhile has no songs. Any other error must stop the scan: its
        // songs would look deleted and be taken out of the library.
        if response.isNotFound { return [] }
        guard response.isOK else { throw SourceError.networkUnavailable }
        let album = response.subsonicResponse.album
        return (album?.song ?? []).map { $0.track(albumArtist: album?.artist, sourceID: sourceID) }
    }

    // MARK: - Token-based auth (Subsonic API 1.13.0+)
    /// Generates a cryptographically random salt and computes MD5(password + salt).
    /// The password is never transmitted in plain text.
    private func makeAuthTokens() throws -> (salt: String, token: String) {
        let password = try KeychainHelper.shared.read(key: config.keychainKey)
        // Random hex salt (16 bytes)
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let salt = bytes.map { String(format: "%02x", $0) }.joined()
        let token = md5(password + salt)
        return (salt, token)
    }

    private func authQueryItems(salt: String, token: String) -> [URLQueryItem] {
        [
            URLQueryItem(name: "u", value: config.username),
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "s", value: salt),
            URLQueryItem(name: "c", value: "Kenopsia"),
            URLQueryItem(name: "v", value: "1.16.1"),
            URLQueryItem(name: "f", value: "json")
        ]
    }

    /// MD5 via CryptoKit — Subsonic API spec requires it.
    private func md5(_ string: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Builds URLComponents for a Subsonic REST endpoint, preserving any base path
    /// in the server URL so reverse-proxy deployments (e.g. example.com/music) work.
    private func subsonicComponents(restPath: String) async -> URLComponents {
        var comps = await URLComponents(string: address.current()) ?? URLComponents()
        let base = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = (base == "/" ? "" : base) + restPath
        return comps
    }
}

actor NASSourceAdapter: MusicSourceAdapter {
    let sourceID: MusicSourceID
    private let config: NASSourceConfig
    private let browser = DLNABrowser()

    init(sourceID: MusicSourceID, config: NASSourceConfig) {
        self.sourceID = sourceID
        self.config = config
    }

    func fetchTracks() async throws -> [Track] {
        let descURL = try await resolvedDescriptionURL()
        return try await browser.browse(serverURL: descURL, sourceID: sourceID, rootObjectID: config.browseRoot)
    }

    /// Runs SSDP discovery and returns description URLs of any found MediaServers.
    /// Called from SourceViewModel to let the user pick a discovered server.
    func discoverServers(timeout: TimeInterval = 5) async -> [URL] {
        return await browser.discoverServers(timeout: timeout)
    }

    /// Lists containers at the given level so the UI can present a folder picker.
    func listContainers(parentID: String = "0") async throws -> [DLNAItem] {
        let descURL = try await resolvedDescriptionURL()
        return try await browser.listContainers(serverURL: descURL, parentID: parentID)
    }

    // If a host is configured, run SSDP filtering to that host first (SSDP returns
    // the canonical LOCATION URL, which is the only reliable way to find the right path).
    // Fall back to trying well-known description paths if SSDP times out.
    // If no host is configured, pick the first SSDP result.
    private func resolvedDescriptionURL() async throws -> URL {
        if !config.host.isEmpty {
            let discovered = await browser.discoverServers(timeout: 3)
            if let match = discovered.first(where: { $0.host == config.host }) {
                return match
            }
            // SSDP gave nothing for this host — try common description paths.
            let commonPaths = ["/rootDesc.xml", "/description.xml", "/DeviceDescription.xml"]
            for path in commonPaths {
                if let url = URL(string: "http://\(config.host):\(config.port)\(path)") {
                    if let (_, resp) = try? await URLSession.shared.data(from: url),
                       (resp as? HTTPURLResponse)?.statusCode == 200 {
                        return url
                    }
                }
            }
            throw SourceError.networkUnavailable
        }
        // No host configured — attempt SSDP auto-discovery.
        let discovered = await browser.discoverServers(timeout: 5)
        guard let first = discovered.first else {
            throw SourceError.networkUnavailable
        }
        return first
    }
}

actor CloudSourceAdapter: MusicSourceAdapter {
    let sourceID: MusicSourceID
    let provider: CloudProvider
    private var config: CloudSourceConfig

    // Cached B2 auth credentials — valid for up to 24 h per B2 docs.
    private var b2AuthToken: String?
    private var b2DownloadBase: String?     // base URL for file downloads (not apiUrl)
    private var b2ApiURL: String?
    private var b2AccountID: String?
    private var b2BucketID: String?         // set when the key only opens one bucket
    private var b2SignedInAt: Date = .distantPast
    private let session: URLSession
    private let readKey: @Sendable (String) throws -> String

    init(sourceID: MusicSourceID, config: CloudSourceConfig, session: URLSession = .shared,
         readKey: @escaping @Sendable (String) throws -> String = { try KeychainHelper.shared.read(key: $0) }) {
        self.sourceID = sourceID
        self.session = session
        self.readKey = readKey
        self.provider = config.provider
        self.config = config
    }

    func updateConfig(_ newConfig: CloudSourceConfig) {
        config = newConfig
    }

    func fetchTracks() async throws -> [Track] {
        switch config.provider {
        // iOS only lets an app see the iCloud Drive files the user picks, so an iCloud
        // source is a chosen folder (config .local) and never reaches this adapter.
        // Getting here means the source was added before folders could be chosen.
        case .iCloud:      throw SourceError.noCloudFolder
        case .backblaze:   return try await fetchBackblazeTracks()
        }
    }

    func downloadURL(for fileID: String) async throws -> URL {
        switch config.provider {
        case .iCloud:
            let url = URL(fileURLWithPath: fileID)
            try await CloudFileDownloader.ensureLocal(url)
            return url

        case .backblaze:
            // fileID is the full HTTPS download URL stored during fetchBackblazeTracks.
            // For private buckets we must include the Authorization token.
            // B2 supports passing the token as a query parameter so AVPlayer can open
            // the URL directly without custom headers.
            guard let url = Self.encodedFileURL(fileID) else { throw SourceError.fileNotFound }
            let token = try await authorizeB2().token
            guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw SourceError.fileNotFound
            }
            comps.queryItems = [URLQueryItem(name: "Authorization", value: token)]
            return comps.url ?? url
        }
    }

    func forgetSignIn() { b2SignedInAt = .distantPast }

    /// B2 file names are stored as they are ("Rock & Roll/02 Song #1.mp3"), so they must
    /// be percent-encoded before use or '#', '?' and '%' cut the address short.
    static func encodedFileURL(_ raw: String) -> URL? {
        guard let marker = raw.range(of: "/file/") else { return URL(string: raw) }
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: "\u{0}"..."\u{7F}"))
        allowed.insert(charactersIn: "-._~/")
        guard let path = raw[marker.upperBound...]
            .addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: String(raw[..<marker.upperBound]) + path)
    }

    // MARK: - Backblaze B2
    // Uses the B2 Native API: https://www.backblaze.com/b2/docs/

    /// Returns cached auth credentials or performs a fresh b2_authorize_account call.
    private func authorizeB2() async throws -> (token: String, apiURL: String, downloadBase: String) {
        // Tokens last at most 24 hours; sign in again well before that.
        if let token = b2AuthToken, let api = b2ApiURL, let dl = b2DownloadBase,
           Date().timeIntervalSince(b2SignedInAt) < 20 * 3600 {
            return (token, api, dl)
        }
        guard !config.accountID.isEmpty,
              let appKey = try? readKey(config.keychainKey) else {
            throw SourceError.authenticationFailed
        }
        let credential = Data("\(config.accountID):\(appKey)".utf8).base64EncodedString()
        var authReq = URLRequest(url: URL(string: "https://api.backblazeb2.com/b2api/v3/b2_authorize_account")!)
        authReq.setValue("Basic \(credential)", forHTTPHeaderField: "Authorization")
        let authData = try await b2Data(for: authReq)

        struct B2Auth: Decodable {
            let accountId: String
            let authorizationToken: String
            let apiInfo: APIInfo
            struct APIInfo: Decodable {
                let storageApi: StorageAPI
                struct StorageAPI: Decodable {
                    let apiUrl: String
                    let downloadUrl: String     // base URL for file downloads (differs from apiUrl)
                    let bucketId: String?
                }
            }
        }
        let auth = try JSONDecoder().decode(B2Auth.self, from: authData)
        b2AuthToken = auth.authorizationToken
        b2ApiURL    = auth.apiInfo.storageApi.apiUrl
        b2DownloadBase = auth.apiInfo.storageApi.downloadUrl
        b2AccountID = auth.accountId
        b2BucketID = auth.apiInfo.storageApi.bucketId
        b2SignedInAt = Date()
        return (auth.authorizationToken, auth.apiInfo.storageApi.apiUrl, auth.apiInfo.storageApi.downloadUrl)
    }

    private func fetchBackblazeTracks() async throws -> [Track] {
        let (authToken, apiURL, downloadBase) = try await authorizeB2()

        // 2. List buckets. B2 requires the account ID here, and a key limited to one
        // bucket must also name that bucket.
        var bucketParams: [String: Any] = ["accountId": b2AccountID ?? ""]
        if let only = b2BucketID { bucketParams["bucketId"] = only }
        let bucketsData = try await b2Post("\(apiURL)/b2api/v3/b2_list_buckets", bucketParams, token: authToken)

        struct B2Buckets: Decodable { let buckets: [B2Bucket] }
        struct B2Bucket: Decodable { let bucketId: String; let bucketName: String }
        let buckets = try JSONDecoder().decode(B2Buckets.self, from: bucketsData).buckets

        // 3. List files in each bucket, optionally scoped to rootPath prefix.
        // rootPath "/" means no prefix filter; any other value scopes to that prefix.
        let prefix = (config.rootPath == "/" || config.rootPath.isEmpty)
            ? ""
            : config.rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var tracks: [Track] = []
        for bucket in buckets {
            var startFileName: String? = nil
            repeat {
                var params: [String: Any] = ["bucketId": bucket.bucketId, "maxFileCount": 1000]
                if let start = startFileName { params["startFileName"] = start }
                if !prefix.isEmpty { params["prefix"] = prefix + "/" }
                let filesData = try await b2Post("\(apiURL)/b2api/v3/b2_list_file_names", params, token: authToken)

                struct B2FileList: Decodable { let files: [B2File]; let nextFileName: String? }
                struct B2File: Decodable { let fileId: String; let fileName: String; let contentLength: Int64 }
                let list = try JSONDecoder().decode(B2FileList.self, from: filesData)

                for file in list.files {
                    // Skip formats iOS can't decode, and Mac "._" companion files.
                    let ext = (file.fileName as NSString).pathExtension
                    guard let format = AudioFormat(fileExtension: ext),
                          !(file.fileName as NSString).lastPathComponent.hasPrefix(".") else { continue }
                    // Use downloadBase (not apiURL) for the correct B2 download endpoint.
                    let downloadURL = "\(downloadBase)/file/\(bucket.bucketName)/\(file.fileName)"
                    // Tags can't be read without downloading, so go by the folder names.
                    let meta = PathMetadata(components: file.fileName.split(separator: "/").map(String.init))
                    tracks.append(Track(
                        title:           meta.title,
                        artist:          meta.artist,
                        albumArtist:     meta.artist,
                        album:           meta.album,
                        trackNumber:     meta.trackNumber,
                        source:          sourceID,
                        uri:             .cloudFile(provider: .backblaze, fileID: downloadURL),
                        format:          format,
                        durationSeconds: 0,
                        fileSizeBytes:   Int(file.contentLength)
                    ))
                }
                startFileName = list.nextFileName
            } while startFileName != nil
        }
        return tracks
    }

    private func b2Post(_ address: String, _ params: [String: Any], token: String) async throws -> Data {
        guard let url = URL(string: address) else { throw SourceError.networkUnavailable }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: params)
        return try await b2Data(for: request)
    }

    private func b2Data(for request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200...299: return data
        case 401, 403:
            forgetSignIn()
            throw SourceError.authenticationFailed
        case let status: throw SourceError.serverError(status: status)
        }
    }
}

actor WiFiTransferService: MusicSourceAdapter {
    let sourceID: MusicSourceID
    private let config: WiFiTransferConfig
    private var httpServer: SimpleHTTPServer?

    init(sourceID: MusicSourceID, config: WiFiTransferConfig) {
        self.sourceID = sourceID
        self.config = config
    }

    func start() async {
        // Resolve upload password from Keychain if required.
        let password: String? = config.requiresPassword
            ? (try? KeychainHelper.shared.read(key: config.keychainKey))
            : nil
        httpServer = SimpleHTTPServer(port: UInt16(config.port), uploadPassword: password)
        await httpServer?.start()
    }

    func stop() async {
        await httpServer?.stop()
        httpServer = nil
    }

    func fetchTracks() async throws -> [Track] {
        // Tracks uploaded via Wi-Fi transfer are moved into the local library.
        return []
    }
}

actor SimpleHTTPServer {
    private let port: UInt16
    private let uploadPassword: String?   // nil = no auth required
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "net.mohome.kenopsia.http")

    init(port: UInt16, uploadPassword: String? = nil) {
        self.port = port
        self.uploadPassword = uploadPassword
    }

    func start() async {
        do {
            let params = NWParameters.tcp
            let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            self.listener = listener
            listener.newConnectionHandler = { conn in
                Task { await self.handleConnection(conn) }
            }
            listener.start(queue: queue)
        } catch {
            // Port conflict or permission error — silently skip
        }
    }

    func stop() async {
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection handling

    private func handleConnection(_ connection: NWConnection) async {
        connection.start(queue: queue)

        // Read until we have the complete HTTP headers (terminated by \r\n\r\n).
        // We must not convert the whole receive buffer to String because the body
        // can contain binary audio data that is not valid UTF-8, which causes
        // String(data:encoding:) to return nil and silently drops the connection.
        let headerTerminator = Data("\r\n\r\n".utf8)
        var buffer = Data()
        while !buffer.contains(headerTerminator) {
            guard let chunk = await asyncReceive(connection, min: 1, max: 65536) else {
                connection.cancel(); return
            }
            buffer.append(chunk)
            if buffer.count > 1_048_576 { connection.cancel(); return } // 1 MB header limit
        }

        guard let headerEnd = buffer.range(of: headerTerminator) else {
            connection.cancel(); return
        }
        // Parse only the header bytes as text; leave the body as raw Data
        let headerBytes = buffer[buffer.startIndex..<headerEnd.lowerBound]
        let bodyAlreadyRead = Data(buffer[headerEnd.upperBound...])
        guard let headerStr = String(data: headerBytes, encoding: .utf8) else {
            connection.cancel(); return
        }
        let requestLine = headerStr.components(separatedBy: "\r\n").first ?? ""

        if requestLine.hasPrefix("GET") {
            if !isAuthorised(headers: headerStr) {
                await sendAuthChallenge(connection); return
            }
            await sendUploadPage(connection)
        } else if requestLine.hasPrefix("POST /upload") {
            if !isAuthorised(headers: headerStr) {
                await sendAuthChallenge(connection); return
            }
            await handleUpload(connection, headers: headerStr, bodyAlreadyRead: bodyAlreadyRead)
        } else {
            connection.cancel()
        }
    }

    // MARK: - Basic Auth

    private func isAuthorised(headers: String) -> Bool {
        guard let password = uploadPassword else { return true }   // no password required
        // Parse "Authorization: Basic <base64(user:password)>"
        for line in headers.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("authorization: basic ") {
                let encoded = String(line.dropFirst("authorization: basic ".count))
                    .trimmingCharacters(in: .whitespaces)
                guard let decoded = Data(base64Encoded: encoded),
                      let credentials = String(data: decoded, encoding: .utf8) else { return false }
                // Accept any username with the correct password
                let parts = credentials.split(separator: ":", maxSplits: 1)
                return parts.count == 2 && String(parts[1]) == password
            }
        }
        return false
    }

    private func sendAuthChallenge(_ connection: NWConnection) async {
        let resp = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"Kenopsia Upload\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        await asyncSend(connection, data: Data(resp.utf8))
        connection.cancel()
    }

    // MARK: - Upload handling

    private func handleUpload(_ connection: NWConnection, headers: String, bodyAlreadyRead: Data) async {
        var contentLength = 0
        var boundary = ""
        for line in headers.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                contentLength = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
            }
            if lower.contains("boundary="), let r = line.range(of: "boundary=", options: .caseInsensitive) {
                boundary = "--" + String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard !boundary.isEmpty, contentLength > 0 else {
            await send400(connection); return
        }

        // Accumulate the body in chunks until we have all contentLength bytes.
        var body = bodyAlreadyRead
        while body.count < contentLength {
            let remaining = contentLength - body.count
            guard let chunk = await asyncReceive(connection, min: 1, max: min(remaining, 2 * 1024 * 1024)) else { break }
            body.append(chunk)
        }

        let savedFilenames = saveMultipartFiles(data: body, boundary: boundary)

        // Build a confirmation page so the user knows the upload worked.
        let count = savedFilenames.count
        let fileList: String
        if savedFilenames.isEmpty {
            fileList = "<p style='color:#ff3b30'>No supported audio files were found in the upload.</p>"
        } else {
            fileList = "<ul>" + savedFilenames.map { "<li>\($0)</li>" }.joined() + "</ul>"
        }
        let confirmHTML = """
        <!DOCTYPE html><html><head>
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Kenopsia Upload</title>
        <style>
          body{font-family:-apple-system,sans-serif;max-width:520px;margin:40px auto;padding:0 20px}
          .badge{background:#34c759;color:#fff;padding:4px 14px;border-radius:20px;display:inline-block;margin:8px 0}
          a{color:#007aff;text-decoration:none;font-size:17px}
        </style>
        </head><body>
        <h2>\(count > 0 ? "Upload complete" : "Nothing uploaded")</h2>
        \(count > 0 ? "<div class='badge'>\(count) file\(count == 1 ? "" : "s") added to library</div>" : "")
        \(fileList)
        <p><a href="/">\(count > 0 ? "Upload more" : "Try again")</a></p>
        </body></html>
        """
        let pageData = Data(confirmHTML.utf8)
        let pageHeaders = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(pageData.count)\r\nConnection: close\r\n\r\n"
        var pageResp = Data(pageHeaders.utf8)
        pageResp.append(pageData)
        await asyncSend(connection, data: pageResp)
        connection.cancel()
    }

    private func sendUploadPage(_ connection: NWConnection) async {
        let html = """
        <!DOCTYPE html><html><head>
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Kenopsia Upload</title>
        <style>body{font-family:-apple-system,sans-serif;max-width:520px;margin:40px auto;padding:0 20px}
        input[type=submit]{background:#007aff;color:#fff;border:none;padding:12px 24px;border-radius:8px;font-size:16px;cursor:pointer}</style>
        </head><body>
        <h2>Upload Audio to Kenopsia</h2>
        <form method="post" action="/upload" enctype="multipart/form-data">
          <input type="file" name="audio" accept="audio/*" multiple><br><br>
          <input type="submit" value="Upload">
        </form></body></html>
        """
        let body = Data(html.utf8)
        let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var resp = Data(headers.utf8)
        resp.append(body)
        await asyncSend(connection, data: resp)
        connection.cancel()
    }

    // MARK: - Multipart parsing

    @discardableResult
    private func saveMultipartFiles(data: Data, boundary: String) -> [String] {
        guard let boundaryData = boundary.data(using: .utf8) else { return [] }
        let parts = data.binarySplit(separator: boundaryData)
        guard parts.count > 2 else { return [] }

        // Store in Documents/WiFiTransfer so the user can see, manage, and delete
        // their files directly in the Files app (UIFileSharingEnabled = YES in Info.plist).
        // The App Group container is sandboxed and not visible to the user.
        let destinationRoot = (FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.net.mohome.kenopsia")!)
            .appendingPathComponent("WiFiTransfer")
        try? FileManager.default.createDirectory(at: destinationRoot, withIntermediateDirectories: true)

        var savedFilenames: [String] = []
        for part in parts.dropFirst().dropLast() {
            guard let headerEnd = part.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let headerData = part[part.startIndex..<headerEnd.lowerBound]
            var fileBodyData = part[headerEnd.upperBound...]
            let crlf = Data("\r\n".utf8)
            if fileBodyData.count >= 2 && fileBodyData.suffix(2) == crlf {
                fileBodyData = fileBodyData.dropLast(2)
            }
            guard let headerStr = String(data: headerData, encoding: .utf8),
                  let filenameRange = headerStr.range(of: "filename=\"") else { continue }
            // Only the name: a path such as "../x.mp3" must not leave the folder.
            let sent = String(headerStr[filenameRange.upperBound...].prefix(while: { $0 != "\"" }))
            let filename = (sent as NSString).lastPathComponent
            let ext = URL(fileURLWithPath: filename).pathExtension
            guard !filename.isEmpty,
                  AudioFormat(fileExtension: ext) != nil else { continue }
            let dest = destinationRoot.appendingPathComponent(filename)
            do {
                try Data(fileBodyData).write(to: dest)
                savedFilenames.append(filename)
            } catch {
                // File write failed — skip this part; notification won't include it
            }
        }
        // Post on the main thread so observers in @MainActor classes can use
        // their isolated properties directly.
        if !savedFilenames.isEmpty {
            let folder = destinationRoot
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .wifiTransferDidReceiveFiles, object: folder)
            }
        }
        return savedFilenames
    }

    // MARK: - Async network helpers

    private func asyncReceive(_ connection: NWConnection, min: Int, max: Int) async -> Data? {
        await withCheckedContinuation { cont in
            connection.receive(minimumIncompleteLength: min, maximumLength: max) { data, _, _, error in
                guard error == nil else { cont.resume(returning: nil); return }
                cont.resume(returning: data)
            }
        }
    }

    private func asyncSend(_ connection: NWConnection, data: Data) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            connection.send(content: data, completion: .contentProcessed { _ in cont.resume() })
        }
    }

    private func send400(_ connection: NWConnection) async {
        let resp = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n"
        await asyncSend(connection, data: Data(resp.utf8))
        connection.cancel()
    }
}

// MARK: - Notification names
extension Notification.Name {
    /// Posted by SimpleHTTPServer after audio files are saved from a Wi-Fi Transfer upload.
    /// `object` is the `URL` of the destination folder containing the new files.
    static let wifiTransferDidReceiveFiles = Notification.Name("wifiTransferDidReceiveFiles")
}

// MARK: - Data binary split helper
private extension Data {
    /// Splits `self` at every occurrence of `separator`, returning all parts including empty ones.
    func binarySplit(separator: Data) -> [Data] {
        var result: [Data] = []
        var searchStart = startIndex
        while let range = self[searchStart...].range(of: separator) {
            result.append(self[searchStart..<range.lowerBound])
            searchStart = range.upperBound
        }
        result.append(self[searchStart...])
        return result
    }
}
