import Foundation
import UIKit

// MARK: - ArtworkFetchService
/// Fetches album artwork from three sources in priority order:
///   1. MusicBrainz Cover Art Archive (free, no key required)
///   2. iTunes Search API (free, no key required)
///   3. Last.fm API (requires API key stored in UserDefaults)
///
/// Results are written to ArtworkCache. Never modifies audio files unless
/// the user explicitly triggers an embed operation.
actor ArtworkFetchService {
    static let shared = ArtworkFetchService()

    private let session: URLSession
    private let cache: ArtworkCache
    private let mbBaseURL  = URL(string: "https://musicbrainz.org/ws/2")!
    private let caaBaseURL = URL(string: "https://coverartarchive.org")!
    private let itunesURL  = URL(string: "https://itunes.apple.com/search")!
    private let lastfmURL  = URL(string: "https://ws.audioscrobbler.com/2.0/")!

    private var inFlight = Set<String>()   // cache keys currently being fetched
    /// Albums nobody has a cover of. Asked again after the next launch, or by the Artwork Fixer.
    private var albumsWithoutCover = Set<String>()
    /// When each service may be asked again. MusicBrainz allows one question a second, and
    /// Apple about twenty a minute.
    private var nextTurn: [String: Date] = [:]
    /// Questions someone is waiting for go before the covers of a list being scrolled.
    private var peopleWaiting = 0

    private init(cache: ArtworkCache = .shared) {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.httpAdditionalHeaders = ["User-Agent": "Kenopsia/1.0 (https://github.com/Mo3he)"]
        self.session = URLSession(configuration: config)
        self.cache = cache
    }

    // MARK: - Public API
    /// Fetch artwork for a track if not already cached. Fire-and-forget safe.
    /// Returns the cache key used (may differ from track.artworkCacheKey if generated).
    @discardableResult
    func fetchIfNeeded(for track: Track) async -> String? {
        let key = track.artworkCacheKey ?? Self.generateCacheKey(artist: track.artist, album: track.album)
        guard !key.isEmpty else { return nil }
        guard !cache.hasArtwork(forKey: key) else { return key }
        guard !inFlight.contains(key)        else { return key }
        inFlight.insert(key)
        defer { inFlight.remove(key) }

        // DLNA tracks embed the artwork URL in the cache key ("dlna_art_<url>").
        // Download directly from the NAS rather than via MusicBrainz/iTunes/Last.fm.
        if key.hasPrefix("dlna_art_") {
            let urlStr = String(key.dropFirst("dlna_art_".count))
            if let artURL = URL(string: urlStr),
               let (data, response) = try? await session.data(from: artURL),
               (response as? HTTPURLResponse)?.statusCode == 200 {
                cache.store(imageData: data, forKey: key)
                return key
            }
            // Fall through to online lookup if the direct URL fetch failed.
        }

        // Music servers have their own cover for the album ("subsonic_<source>_<id>").
        // An online search by name can find a different album.
        if let data = await serverCover(source: track.source, key: key) {
            cache.store(imageData: data, forKey: key)
            return key
        }

        await fetch(artist: track.albumArtist.isEmpty ? track.artist : track.albumArtist, album: track.album, cacheKey: key)
        return cache.hasArtwork(forKey: key) ? key : nil
    }

    private func serverCover(source: MusicSourceID, key: String) async -> Data? {
        let prefix = "subsonic_\(source.rawValue)_"
        guard key.hasPrefix(prefix) else { return nil }
        // The first covers are asked for before the app has set up its servers.
        var adapter = await SourceResolver.shared.adapter(for: source)
        for _ in 0..<20 where adapter == nil {
            try? await Task.sleep(for: .milliseconds(250))
            adapter = await SourceResolver.shared.adapter(for: source)
        }
        guard let adapter = adapter as? any MusicServerAdapter else { return nil }
        return await adapter.coverArt(id: String(key.dropFirst(prefix.count)))
    }

    /// Generate a stable cache key from artist + album when no embedded key exists.
    static func generateCacheKey(artist: String, album: String) -> String {
        let combined = "\(artist.lowercased()):\(album.lowercased())"
        return combined.data(using: .utf8)
            .map { Data($0).base64EncodedString() }
            ?? ""
    }

    /// Fetch album artwork by artist + album when the caller doesn't have a
    /// Track in hand (e.g. the library album grid cells). Idempotent and
    /// deduplicated via the inFlight set, so calling it for every visible cell
    /// on first appearance is safe.
    @discardableResult
    func fetchAlbumArtIfNeeded(artist: String, album: String) async -> String? {
        let key = Self.generateCacheKey(artist: artist, album: album)
        guard !key.isEmpty else { return nil }
        guard !cache.hasArtwork(forKey: key) else { return key }
        guard !inFlight.contains(key)        else { return key }
        inFlight.insert(key)
        defer { inFlight.remove(key) }
        await fetch(artist: artist, album: album, cacheKey: key)
        return cache.hasArtwork(forKey: key) ? key : nil
    }

    enum Outcome { case found, notFound, unavailable }

    /// Fetch artwork for an album. Used by the bulk fixer and album detail view.
    /// - Parameters:
    ///   - isUrgent: someone is waiting for it.
    ///   - minimumWidth: only take a picture wider than this, to replace a small one.
    ///   - source: where the songs are. A music server is asked first.
    @discardableResult
    func fetch(artist: String, album: String, cacheKey: String, isUrgent: Bool = false,
               minimumWidth: CGFloat = 0, source: MusicSourceID? = nil) async -> Outcome {
        if let source, let data = await serverCover(source: source, key: cacheKey), store(data, cacheKey, minimumWidth) {
            return .found
        }
        // Navidrome calls songs without an album "[Unknown Album]". A search finds anything.
        guard !album.isEmpty, album != "[Unknown Album]" else { return .notFound }
        guard isUrgent || !albumsWithoutCover.contains(cacheKey) else { return .notFound }
        if isUrgent { peopleWaiting += 1 }
        defer { if isUrgent { peopleWaiting -= 1 } }
        var searches = [fetchFromMusicBrainz, fetchFromItunes, fetchFromLastFm]
        // The ones that were too busy to answer are asked once more, after the others.
        for _ in 1...2 where !searches.isEmpty {
            var unanswered: [(String, String, Bool) async throws -> Data?] = []
            for search in searches {
                do {
                    if let data = try await search(artist, album, isUrgent), store(data, cacheKey, minimumWidth) {
                        return .found
                    }
                } catch {
                    unanswered.append(search)
                }
            }
            searches = unanswered
        }
        guard searches.isEmpty else { return .unavailable }
        albumsWithoutCover.insert(cacheKey)
        return .notFound
    }

    private func store(_ data: Data, _ key: String, _ minimumWidth: CGFloat) -> Bool {
        guard let image = UIImage(data: data), image.size.width * image.scale > minimumWidth else { return false }
        cache.store(imageData: data, forKey: key)
        albumsWithoutCover.remove(key)
        return true
    }

    /// Waits for this service's turn, and asks. Nil when it has nothing there, an error when
    /// it doesn't answer.
    private func ask(_ url: URL, every seconds: TimeInterval = 0, isUrgent: Bool) async throws -> Data? {
        let host = url.host() ?? ""
        // The others wait a little, not until a long Fix All is done.
        let patience = Date.now + 5
        while true {
            let wait = (nextTurn[host] ?? .distantPast).timeIntervalSinceNow
            if wait <= 0, isUrgent || peopleWaiting == 0 || patience < .now { break }
            try await Task.sleep(for: .seconds(max(wait, 0.2)))
        }
        nextTurn[host] = .now + seconds
        let (data, response) = try await session.data(from: url)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return data
        case 400, 404: return nil
        default:
            nextTurn[host] = .now + max(seconds * 2, 1)
            throw URLError(.resourceUnavailable)
        }
    }

    // MARK: - MusicBrainz / Cover Art Archive
    /// Looks for the album as such ("release group"), not for one of its editions, as any
    /// edition's cover will do. Finds nicknames too.
    private func fetchFromMusicBrainz(artist: String, album: String, isUrgent: Bool) async throws -> Data? {
        guard !artist.isEmpty else { return nil }
        let title = AlbumTitle(album)
        let names = [title.name, title.nickname].compactMap { $0?.escapedForLucene }
            .flatMap { name in ["releasegroup", "release", "alias"].map { #"\#($0):"\#(name)""# } }
            .joined(separator: " OR ")
        var comps = URLComponents(url: mbBaseURL.appendingPathComponent("release-group"), resolvingAgainstBaseURL: true)!
        comps.queryItems = [
            URLQueryItem(name: "query", value: #"(\#(names)) AND artist:"\#(AlbumMatch.mainArtist(artist).escapedForLucene)""#),
            URLQueryItem(name: "limit", value: "25"),
            URLQueryItem(name: "fmt", value: "json")
        ]
        guard let url = comps.url,
              let data = try await ask(url, every: 1.1, isUrgent: isUrgent) else { return nil }
        let groups = try JSONDecoder().decode(MBGroupSearchResult.self, from: data).releaseGroups
        let matches = groups.enumerated().compactMap { index, group -> (group: MBGroupSearchResult.Group, rank: Int)? in
            let best = group.names.compactMap {
                AlbumMatch.score(artist: artist, album: album, foundArtist: group.artistName, foundAlbum: $0)
            }.max()
            // The album itself before a live or compilation album of the same name.
            return best.map { (group, $0 * 1000 + (group.isPlainAlbum ? 500 : 0) - index) }
        }.sorted { $0.rank > $1.rank }

        for match in matches.prefix(3) {
            let cover = caaBaseURL.appendingPathComponent("release-group/\(match.group.id)/front-1200")
            if let data = try await ask(cover, isUrgent: isUrgent) { return data }
        }
        return nil
    }

    // MARK: - iTunes Search API
    private func fetchFromItunes(artist: String, album: String, isUrgent: Bool) async throws -> Data? {
        let title = AlbumTitle(album)
        let performer = AlbumMatch.isRealArtist(artist) ? AlbumMatch.mainArtist(artist) : ""
        let words = [performer, title.name, title.nickname ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
        // The search always returns something, so check it's really this album.
        let match = try await searchItunes(words, isUrgent: isUrgent)
            .compactMap { found in
                AlbumMatch.score(artist: artist, album: album, foundArtist: found.artist, foundAlbum: found.title)
                    .map { (found, $0) }
            }
            // The first of the best ones: Apple puts the likeliest on top.
            .reduce(nil as (CoverChoice, Int)?) { best, next in best.map { $0.1 >= next.1 } == true ? best : next }
        guard let match else { return nil }
        return try await ask(match.0.fullSize, isUrgent: isUrgent)
    }

    /// Covers for any words, for people to choose from.
    func covers(for words: String) async throws -> [CoverChoice] {
        peopleWaiting += 1
        defer { peopleWaiting -= 1 }
        return try await searchItunes(words, isUrgent: true)
    }

    func download(_ cover: CoverChoice) async throws -> Data? {
        try await ask(cover.fullSize, isUrgent: true)
    }

    private func searchItunes(_ words: String, isUrgent: Bool) async throws -> [CoverChoice] {
        var comps = URLComponents(url: itunesURL, resolvingAgainstBaseURL: true)!
        comps.queryItems = [
            URLQueryItem(name: "term", value: words),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "album"),
            URLQueryItem(name: "limit", value: "25")
        ]
        guard let url = comps.url,
              let data = try await ask(url, every: 3, isUrgent: isUrgent) else { return [] }
        return try JSONDecoder().decode(ItunesSearchResult.self, from: data).results.compactMap(\.choice)
    }

    // MARK: - Last.fm
    /// Requires Last.fm API key saved in UserDefaults under "lastFmAPIKey".
    private func fetchFromLastFm(artist: String, album: String, isUrgent: Bool) async throws -> Data? {
        guard let apiKey = UserDefaults.standard.string(forKey: "lastFmAPIKey"),
              !apiKey.isEmpty else { return nil }

        var comps = URLComponents(url: lastfmURL, resolvingAgainstBaseURL: true)!
        comps.queryItems = [
            URLQueryItem(name: "method",  value: "album.getinfo"),
            URLQueryItem(name: "artist",  value: AlbumMatch.mainArtist(artist)),
            URLQueryItem(name: "album",   value: AlbumTitle(album).name),
            URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "format",  value: "json")
        ]
        // For an album it doesn't know, the answer has no album in it.
        guard let url = comps.url, let data = try await ask(url, isUrgent: isUrgent),
              let result = try? JSONDecoder().decode(LastFmAlbumResult.self, from: data),
              // Pick the largest image (Last.fm returns multiple sizes; "mega" is biggest)
              let address = result.album.image.last(where: { $0.size == "mega" || $0.size == "extralarge" })?.text,
              // Its star-shaped stand-in.
              !address.contains("2a96cbd8b46e442fc41c2b86b821562f"),
              let imageURL = URL(string: address) else { return nil }
        return try await ask(imageURL, isUrgent: isUrgent)
    }

    // MARK: - Artist photos

    /// Stable cache key for artist photos — kept separate from album art keys.
    static func generateArtistPhotoKey(name: String) -> String {
        let k = "artist_photo:\(name.lowercased())"
        return k.data(using: .utf8)
            .map { Data($0).base64EncodedString() }
            ?? ""
    }

    /// Artists nobody has a picture of. Asked again after the next launch.
    private var artistsWithoutPhoto = Set<String>()

    // MARK: Lidarr
    /// The artists Lidarr has a picture of, asked for once an hour. When Lidarr is out of
    /// reach, the other pictures don't wait for it each time.
    private var lidarrArtists: (list: [Lidarr.Artist], until: Date)?
    private var lidarrSearch: Task<[Lidarr.Artist]?, Never>?

    private func fetchArtistPhotoFromLidarr(name: String) async -> Data? {
        guard let lidarr = Lidarr.saved(session: session) else { return nil }
        if lidarrArtists == nil || lidarrArtists!.until < .now {
            let search = lidarrSearch ?? Task { try? await lidarr.artists().filter(\.hasPicture) }
            lidarrSearch = search
            let list = await search.value
            lidarrSearch = nil
            lidarrArtists = (list ?? [], .now + (list == nil ? 300 : 3600))
        }
        guard let artist = lidarrArtists?.list.first(where: { AlbumMatch.isSameArtist($0.artistName, name) }),
              let data = try? await lidarr.picture(of: artist) else { return nil }
        return WikimediaPhotos.square(data)
    }

    /// Checks the connection, keeps it, and makes room for the pictures from Lidarr.
    /// Returns how many artists it has a picture of.
    func connect(_ lidarr: Lidarr) async throws -> Int {
        let list = try await lidarr.artists().filter(\.hasPicture)
        try lidarr.save()
        lidarrArtists = (list, .now + 3600)
        artistsWithoutPhoto = []
        for artist in list {
            let key = Self.generateArtistPhotoKey(name: artist.artistName)
            // Only the ones from Wikimedia Commons have a credit.
            if PhotoCredit.stored(forKey: key) != nil {
                PhotoCredit.remove(forKey: key)
                cache.remove(forKey: key)
            }
        }
        return list.count
    }

    func disconnectLidarr() {
        Lidarr.disconnect()
        lidarrArtists = nil
    }

    /// Fetch an artist photo if not already cached. Tries the user's own Lidarr first, then
    /// Wikimedia Commons (no key needed), then Last.fm. Fire-and-forget safe.
    @discardableResult
    func fetchArtistPhotoIfNeeded(name: String) async -> String? {
        let key = Self.generateArtistPhotoKey(name: name)
        guard !key.isEmpty, AlbumMatch.isRealArtist(name) else { return nil }
        guard !cache.hasArtwork(forKey: key) else { return key }
        guard !artistsWithoutPhoto.contains(key), !inFlight.contains(key) else { return nil }
        inFlight.insert(key)
        defer { inFlight.remove(key) }
        var answered = true
        if let photo = await fetchArtistPhotoFromLidarr(name: name) {
            PhotoCredit.remove(forKey: key)
            cache.store(imageData: photo, forKey: key)
            return key
        }
        do {
            if let photo = try await WikimediaPhotos(session: session).photo(of: name) {
                photo.credit.store(forKey: key)
                cache.store(imageData: photo.data, forKey: key)
                return key
            }
        } catch {
            // Without a connection it isn't the artist's fault.
            answered = false
        }
        if let photo = await fetchArtistPhotoFromLastFm(name: name), UIImage(data: photo) != nil {
            cache.store(imageData: photo, forKey: key)
            return key
        }
        if answered { artistsWithoutPhoto.insert(key) }
        return nil
    }

    /// Last.fm artist.getInfo fallback. Requires the same `lastFmAPIKey` that
    /// album-art lookups already use. Last.fm's `image` field still serves
    /// historical artist photos for established artists; for newer artists the
    /// images are often the "star" placeholder and we drop those.
    private func fetchArtistPhotoFromLastFm(name: String) async -> Data? {
        guard let apiKey = UserDefaults.standard.string(forKey: "lastFmAPIKey"),
              !apiKey.isEmpty else { return nil }
        var comps = URLComponents(url: lastfmURL, resolvingAgainstBaseURL: true)!
        comps.queryItems = [
            URLQueryItem(name: "method",  value: "artist.getinfo"),
            URLQueryItem(name: "artist",  value: name),
            URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "format",  value: "json")
        ]
        guard let url = comps.url else { return nil }
        do {
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            let result = try JSONDecoder().decode(LastFmArtistResult.self, from: data)
            let urlString = result.artist.image
                .last(where: { $0.size == "mega" || $0.size == "extralarge" })?
                .text
            guard let urlString,
                  !urlString.isEmpty,
                  // Last.fm returns a star-shaped placeholder when no photo exists.
                  !urlString.contains("2a96cbd8b46e442fc41c2b86b821562f"),
                  let imageURL = URL(string: urlString) else { return nil }
            let (imageData, _) = try await session.data(from: imageURL)
            return imageData
        } catch {
            return nil
        }
    }
}

// MARK: - Missing covers
/// Every screen that shows a cover asks for it here when it isn't on the device yet.
extension Album {
    /// The name the album's cover is kept under.
    var coverKey: String { artworkCacheKey ?? ArtworkFetchService.generateCacheKey(artist: artist, album: title) }

    @MainActor func fetchMissingCover() {
        // A server album has its own cover, kept under the key of one of its songs.
        let owner = artworkCacheKey.flatMap { key in
            trackIDs.lazy.compactMap { LibraryStore.shared.tracks[$0] }.first { $0.artworkCacheKey == key }
        }
        Task {
            if let owner {
                await ArtworkFetchService.shared.fetchIfNeeded(for: owner)
            } else {
                await ArtworkFetchService.shared.fetchAlbumArtIfNeeded(artist: artist, album: title)
            }
        }
    }
}

extension ArtworkFetchService {
    /// For rows that only know the key.
    @MainActor static func fetchMissingCover(forKey key: String) {
        guard let owner = LibraryStore.shared.tracks.values.first(where: { $0.artworkCacheKey == key }) else { return }
        Task { await shared.fetchIfNeeded(for: owner) }
    }
}

// MARK: - CoverChoice
struct CoverChoice: Identifiable, Hashable, Sendable {
    let title: String
    let artist: String
    let thumbnail: URL
    let fullSize: URL
    var id: URL { fullSize }
}

// MARK: - MusicBrainz response models
private struct MBGroupSearchResult: Decodable {
    let releaseGroups: [Group]
    enum CodingKeys: String, CodingKey { case releaseGroups = "release-groups" }

    struct Group: Decodable {
        let id: String
        let title: String
        let disambiguation: String?
        let primaryType: String?
        let secondaryTypes: [String]?
        let artistCredit: [Credit]?
        let releases: [Release]?

        var artistName: String {
            (artistCredit ?? []).map { $0.name + ($0.joinphrase ?? "") }.joined()
        }
        /// "Weezer" with the note "Blue Album" goes by both.
        var names: [String] {
            let own = disambiguation.flatMap { $0.isEmpty ? nil : "\(title) (\($0))" } ?? title
            return [own] + (releases ?? []).map(\.title)
        }
        var isPlainAlbum: Bool { primaryType == "Album" && (secondaryTypes ?? []).isEmpty }

        struct Release: Decodable { let title: String }
        struct Credit: Decodable {
            let name: String
            let joinphrase: String?
        }
        enum CodingKeys: String, CodingKey {
            case id, title, disambiguation, releases
            case primaryType = "primary-type", secondaryTypes = "secondary-types", artistCredit = "artist-credit"
        }
    }
}

// MARK: - iTunes response models
private struct ItunesSearchResult: Decodable {
    let results: [ItunesAlbum]
    struct ItunesAlbum: Decodable {
        let artistName: String?
        let collectionName: String?
        let artworkUrl100: String?

        var choice: CoverChoice? {
            guard let address = artworkUrl100, let small = URL(string: sized(address, 300)),
                  let full = URL(string: sized(address, 1200)) else { return nil }
            return CoverChoice(title: collectionName ?? "", artist: artistName ?? "", thumbnail: small, fullSize: full)
        }
        private func sized(_ address: String, _ size: Int) -> String {
            address.replacingOccurrences(of: "100x100bb", with: "\(size)x\(size)bb")
        }
    }
}

// MARK: - Last.fm response models
private struct LastFmAlbumResult: Decodable {
    let album: LastFmAlbum
    struct LastFmAlbum: Decodable {
        let image: [LastFmImage]
    }
    struct LastFmImage: Decodable {
        let text: String
        let size: String
        enum CodingKeys: String, CodingKey { case text = "#text"; case size }
    }
}

// MARK: - Last.fm artist response model
private struct LastFmArtistResult: Decodable {
    let artist: LastFmArtist
    struct LastFmArtist: Decodable {
        let image: [LastFmImage]
    }
    struct LastFmImage: Decodable {
        let text: String
        let size: String
        enum CodingKeys: String, CodingKey { case text = "#text"; case size }
    }
}
private extension String {
    /// Escapes special Lucene query characters for MusicBrainz search.
    var escapedForLucene: String {
        let special = #"+-&|!(){}[]^"~*?:\/"#
        return unicodeScalars.map { scalar -> String in
            let char = Character(scalar)
            return special.contains(char) ? "\\\(char)" : String(char)
        }.joined()
    }
}
