import XCTest
@testable import Kenopsia

final class JellyfinTests: XCTestCase {
    func testSong() throws {
        let page = try JSONDecoder().decode(JellyfinSongs.self, from: Data("""
        {"TotalRecordCount":2,"StartIndex":0,"Items":[
          {"Name":"One","Id":"a1","DateCreated":"2011-11-19T16:16:30.1234567Z","Container":"mov,mp4,m4a",
           "MediaSources":[{"Path":"/m/One.m4a","Container":"mov,mp4,m4a","Size":100,"Bitrate":320108,
             "MediaStreams":[{"Type":"EmbeddedImage"},{"Type":"Audio","BitRate":900000,"BitDepth":16,"Channels":2,"SampleRate":44100}]}],
           "Genres":["Rock","Pop"],"RunTimeTicks":3215291000,"ProductionYear":1994,"IndexNumber":2,"ParentIndexNumber":1,
           "Artists":["Ann","Bob"],"Album":"Al","AlbumId":"b2","AlbumPrimaryImageTag":"t","AlbumArtist":"Ann",
           "NormalizationGain":-4.5,"ImageTags":{}},
          {"Name":"Bare","Id":"a2","MediaSources":[{"Container":"flac"}],"ImageTags":{"Primary":"x"}}]}
        """.utf8))
        let source = MusicSourceID()
        let song = page.Items[0].track(sourceID: source)
        XCTAssertEqual(song.artist, "Ann, Bob")
        XCTAssertEqual(song.albumArtist, "Ann")
        XCTAssertEqual(song.format, AudioFormat(fileExtension: "m4a"))
        XCTAssertEqual(song.durationSeconds, 321.5291, accuracy: 0.001)
        XCTAssertEqual(song.bitrateBps, 900_000)
        XCTAssertEqual(song.replayGainTrack, -4.5)
        XCTAssertEqual(song.artworkCacheKey, "subsonic_\(source.rawValue)_b2")
        XCTAssertEqual(song.dateAdded, Date(timeIntervalSince1970: 1_321_719_390))
        let bare = page.Items[1].track(sourceID: source)
        XCTAssertEqual(bare.format, .flac)
        XCTAssertEqual(bare.artworkCacheKey, "subsonic_\(source.rawValue)_a2")
    }

    func testLyrics() throws {
        func lines(_ json: String) throws -> [LyricsLine]? {
            try JSONDecoder().decode(JellyfinLyrics.self, from: Data(json.utf8)).timedLines
        }
        XCTAssertEqual(try lines(#"{"Metadata":{},"Lyrics":[{"Text":"Hi","Start":15000000}]}"#)?.first?.timestampSeconds, 1.5)
        XCTAssertNil(try lines(#"{"Metadata":{},"Lyrics":[{"Text":"Hi"}]}"#))
    }

    func testAddresses() async throws {
        let server = JellyfinSourceAdapter(sourceID: MusicSourceID(), config: SubsonicSourceConfig(
            serverURL: "https://example.com/jelly/", username: "u", keychainKey: ""))
        let original = try await server.streamURL(for: "a1", maxBitrate: nil)
        XCTAssertEqual(original.absoluteString, "https://example.com/jelly/Audio/a1/stream?static=true")
        let smaller = try await server.streamURL(for: "a1", maxBitrate: 192)
        XCTAssertEqual(RemoteFileFetcher.fileExtension(for: smaller, format: .flac), "mp3")
    }

    /// Talks to a real server with a made-up user "tester". Runs only when
    /// TEST_RUNNER_JELLYFIN_URL and TEST_RUNNER_JELLYFIN_PASSWORD are set.
    func testRealServer() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["JELLYFIN_URL"], let password = environment["JELLYFIN_PASSWORD"] else {
            throw XCTSkip("No Jellyfin server given")
        }
        let config = SubsonicSourceConfig(serverURL: address, username: "tester", keychainKey: "")
        let server = JellyfinSourceAdapter(sourceID: MusicSourceID(), config: config, password: password)

        let songs = try await server.fetchTracks()
        let count = try await server.testSignIn()
        XCTAssertEqual(songs.count, count)
        XCTAssertTrue(songs.allSatisfy { !$0.title.isEmpty && $0.durationSeconds > 0 })
        let ids = songs.prefix(3).map { track -> String in
            guard case .subsonicID(_, let id) = track.uri else { return "" }
            return id
        }

        for bitrate in [nil, 192] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try await RemoteFileFetcher.download(from: server.streamURL(for: ids[0], maxBitrate: bitrate),
                                                 session: server.session, to: file)
            let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int
            bitrate == nil ? XCTAssertEqual(size, songs[0].fileSizeBytes) : XCTAssertGreaterThan(size ?? 0, 100_000)
        }

        try await server.setStarred(true, songs: [ids[1]])
        let hearts = try await server.starredSongs()
        XCTAssertEqual(hearts, [ids[1]])
        try await server.setStarred(false, songs: [ids[1]])

        let id = try await server.createPlaylist(name: "Test \(UUID())", songs: Array(ids[0...1]))
        func playlist() async throws -> ServerPlaylist? { try await server.playlists().first { $0.id == id } }
        let made = try await playlist(), newName = "Renamed \(UUID())"
        // Jellyfin is still busy with a new playlist for a moment, and can lose changes then.
        try await Task.sleep(for: .seconds(2))
        try await server.editPlaylist(id: id, name: newName, removing: [0], adding: [ids[2]])
        let edited = try await playlist()
        XCTAssertEqual(edited?.name, newName)
        XCTAssertNotEqual(made?.changed, edited?.changed)
        XCTAssertEqual(edited?.isReadOnly, false)
        let left = try await server.songs(inPlaylist: id)
        XCTAssertEqual(left, [ids[1], ids[2]])
        do {
            try await server.deletePlaylist(id: ids[0])
            XCTFail("A song was taken for a playlist")
        } catch { XCTAssertEqual(error as? SourceError, .notAllowed) }
        try await server.deletePlaylist(id: id)
        let gone = try await playlist()
        XCTAssertNil(gone)

        do {
            _ = try await JellyfinSourceAdapter(sourceID: MusicSourceID(), config: config, password: "wrong").testSignIn()
            XCTFail("Signed in with a wrong password")
        } catch { XCTAssertEqual(error as? SourceError, .authenticationFailed) }
    }
}

// MARK: - Home and away address
/// A server that never answers.
private final class SilentHome: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "home.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

final class ServerAddressTests: XCTestCase {
    private let id = MusicSourceID()
    private var config = SubsonicSourceConfig(serverURL: "http://home.test:4533/", username: "u", keychainKey: "",
                                              awayURL: " https://away.test/music ")

    /// `up` are the hosts where the server answers. Others show some other page.
    private func address(up: Set<String>) -> ServerAddress {
        let session = StubProtocol.session()
        StubProtocol.handler = { request, _ in
            let host = request.url!.host!
            return (200, "application/json", Data((up.contains(host) ? #"{"subsonic-response":{"status":"failed"}}"# : "<html>Hotel Wi-Fi</html>").utf8))
        }
        return ServerAddress(config: config, session: session, check: .subsonic)
    }

    func testPicksTheOneThatAnswers() async {
        var found = await address(up: ["home.test", "away.test"]).current()
        XCTAssertEqual(found, "http://home.test:4533/")
        found = await address(up: ["away.test"]).current()
        XCTAssertEqual(found, "https://away.test/music")
        found = await address(up: []).current()
        XCTAssertEqual(found, "http://home.test:4533/")
        XCTAssertTrue(StubProtocol.requests.allSatisfy { !$0.request.url!.absoluteString.contains("u=") }, "Tells nobody who you are")
    }

    func testSlowHomeDoesntHoldThingsUp() async {
        let start = Date.now
        StubProtocol.handler = { _, _ in (200, "application/json", Data("subsonic-response".utf8)) }
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [SilentHome.self, StubProtocol.self]
        let found = await ServerAddress(config: config, session: URLSession(configuration: session), check: .subsonic).current()
        XCTAssertEqual(found, "https://away.test/music")
        XCTAssertLessThan(Date.now.timeIntervalSince(start), 4)
    }

    func testOneAddressNeedsNoSearch() async {
        config.awayURL = "  "
        let found = await address(up: []).current()
        XCTAssertEqual(found, "http://home.test:4533/")
        XCTAssertTrue(StubProtocol.requests.isEmpty)
    }

    func testRemembersAndMoves() async {
        let server = address(up: ["home.test"])
        async let one = server.current(), two = server.current()
        _ = await (one, two)
        XCTAssertLessThanOrEqual(StubProtocol.requests.count, 2, "One search for both")
        let song = URL(string: "http://home.test:4533/rest/stream.view?id=1&t=a%2Bb")!
        let before = StubProtocol.requests.count
        let same = await server.moved(song)
        XCTAssertEqual(same, song)
        XCTAssertEqual(StubProtocol.requests.count, before)

        StubProtocol.handler = { request, _ in
            request.url!.host == "home.test" ? (502, "text/html", Data()) : (200, "application/json", Data(#"{"subsonic-response":{}}"#.utf8))
        }
        await server.forget()
        let moved = await server.moved(song)
        XCTAssertEqual(moved.absoluteString, "https://away.test/music/rest/stream.view?id=1&t=a%2Bb")
        let other = URL(string: "http://home.test:45/x")!
        let untouched = await server.moved(other)
        XCTAssertEqual(untouched, other)
    }

    func testAccountStaysTheSame() async {
        let server = SubsonicSourceAdapter(sourceID: id, config: config, session: StubProtocol.session())
        let account = await server.account
        XCTAssertEqual(account, "u@http://home.test:4533/", "Or syncing would start afresh away from home")
    }
}

@MainActor
final class RemovedSourceTests: XCTestCase {
    func testQueueForgetsSource() {
        let player = PlaybackService.shared
        let before = player.queue.tracks, place = player.queue.currentIndex
        defer { player.queue.replace(with: before, startAt: place) }
        let gone = MusicSourceID(), kept = MusicSourceID()
        func song(_ title: String, _ source: MusicSourceID) -> Track {
            Track(title: title, artist: "A", source: source, uri: .subsonicID(serverID: source.rawValue, trackID: title), format: .mp3, durationSeconds: 1)
        }
        player.queue.replace(with: [song("1", gone), song("2", kept), song("3", gone), song("4", kept)], startAt: 3)
        player.removeFromQueue(sourceID: gone)
        XCTAssertEqual(player.queue.tracks.map(\.title), ["2", "4"])
        XCTAssertEqual(player.queue.currentTrack?.title, "4")
    }
}
