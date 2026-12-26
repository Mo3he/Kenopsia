import AVFoundation
import MediaPlayer
import XCTest
@testable import Kenopsia

// MARK: - Stand-in server
/// Answers URLSession requests from a closure, so no real server is contacted.
final class StubProtocol: URLProtocol {
    static var handler: ((URLRequest, Data) -> (status: Int, mime: String, body: Data))?
    static var requests: [(request: URLRequest, body: Data)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { body.append(contentsOf: buffer[..<n]) }
        }
        Self.requests.append((request, body))
        let answer = Self.handler!(request, body)
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil,
                                       headerFields: ["Content-Type": answer.mime])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    static func session() -> URLSession {
        requests = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: config)
    }
}

final class BackblazeTests: XCTestCase {
    private func adapter(_ session: URLSession) -> CloudSourceAdapter {
        var config = CloudSourceConfig(provider: .backblaze)
        config.accountID = "key"
        config.keychainKey = "k"
        return CloudSourceAdapter(sourceID: MusicSourceID(), config: config, session: session, readKey: { _ in "app" })
    }

    /// Behaves like the real B2 API: listing buckets without the account ID is an error.
    private func serveB2(bucketID: String? = nil) {
        StubProtocol.handler = { request, body in
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            func reply(_ object: Any, _ status: Int = 200) -> (Int, String, Data) {
                (status, "application/json", try! JSONSerialization.data(withJSONObject: object))
            }
            switch request.url!.lastPathComponent {
            case "b2_authorize_account":
                var storage: [String: Any] = ["apiUrl": "https://api.test", "downloadUrl": "https://dl.test"]
                if let bucketID { storage["bucketId"] = bucketID }
                return reply(["accountId": "acct", "authorizationToken": "tok", "apiInfo": ["storageApi": storage]])
            case "b2_list_buckets":
                guard json["accountId"] as? String == "acct",
                      bucketID == nil || json["bucketId"] as? String == bucketID else { return reply(["code": "bad_request"], 400) }
                return reply(["buckets": [["bucketId": "b1", "bucketName": "music"]]])
            case "b2_list_file_names":
                return reply(["files": [
                    ["fileId": "1", "fileName": "Paper Kites/Night Bus/02 Rain & Neon #2.mp3", "contentLength": 10],
                    ["fileId": "2", "fileName": "Paper Kites/Night Bus/cover.jpg", "contentLength": 10],
                    ["fileId": "3", "fileName": "Paper Kites/Night Bus/._02 Rain.mp3", "contentLength": 10],
                ]])
            default: return reply([:], 404)
            }
        }
    }

    func testScanFindsSongs() async throws {
        serveB2()
        let tracks = try await adapter(StubProtocol.session()).fetchTracks()
        XCTAssertEqual(tracks.map(\.title), ["Rain & Neon #2"])
        XCTAssertEqual(tracks.first?.artist, "Paper Kites")
        XCTAssertEqual(tracks.first?.album, "Night Bus")
        XCTAssertEqual(tracks.first?.trackNumber, 2)
    }

    func testScanWorksWithKeyLimitedToOneBucket() async throws {
        serveB2(bucketID: "b1")
        let tracks = try await adapter(StubProtocol.session()).fetchTracks()
        XCTAssertEqual(tracks.count, 1)
    }

    func testDownloadURLIsEncodedAndSigned() async throws {
        serveB2()
        let url = try await adapter(StubProtocol.session())
            .downloadURL(for: "https://dl.test/file/music/A B/100% #1?.mp3")
        let request = RemoteFileFetcher.request(for: url)
        XCTAssertEqual(request.url?.absoluteString, "https://dl.test/file/music/A%20B/100%25%20%231%3F.mp3")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "tok")
    }

    func testRefusedKeyIsReported() async {
        StubProtocol.handler = { _, _ in (401, "application/json", Data("{}".utf8)) }
        do {
            _ = try await adapter(StubProtocol.session()).fetchTracks()
            XCTFail("expected an error")
        } catch { XCTAssertEqual(error as? SourceError, .authenticationFailed) }
    }
}

final class RemoteFileFetcherTests: XCTestCase {
    func testSmallerFilesAreSavedAsMP3() {
        let url = URL(string: "https://nas.test/rest/stream.view?id=1&maxBitRate=192&format=mp3")!
        XCTAssertEqual(RemoteFileFetcher.fileExtension(for: url, format: .flac), "mp3")
        let raw = URL(string: "https://nas.test/rest/stream.view?id=1&maxBitRate=0&format=raw")!
        XCTAssertEqual(RemoteFileFetcher.fileExtension(for: raw, format: .flac), "flac")
    }

    private let destination = FileManager.default.temporaryDirectory.appendingPathComponent("fetch-test.mp3")
    override func tearDown() { try? FileManager.default.removeItem(at: destination) }

    private func fetch(_ status: Int, _ mime: String, _ body: String) async -> SourceError? {
        StubProtocol.handler = { _, _ in (status, mime, Data(body.utf8)) }
        do {
            try await RemoteFileFetcher.download(from: URL(string: "https://s.test/a.mp3")!,
                                                 session: StubProtocol.session(), to: destination)
            return nil
        } catch { return error as? SourceError }
    }

    func testAudioIsKept() async throws {
        let error = await fetch(200, "audio/mpeg", "sound")
        XCTAssertNil(error)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "sound")
    }

    func testErrorRepliesAreNeverSaved() async {
        let cases: [(Int, String, String, SourceError)] = [
            (404, "text/html", "<h1>no</h1>", .fileNotFound),
            (403, "text/html", "no", .authenticationFailed),
            (500, "text/html", "oops", .serverError(status: 500)),
            (200, "application/json", #"{"subsonic-response":{"status":"failed","error":{"code":70}}}"#, .fileNotFound),
            (200, "text/xml", #"<subsonic-response status="failed"><error code="40"/></subsonic-response>"#, .authenticationFailed),
            (200, "text/html", "<h1>Log in</h1>", .notAudio),
            (200, "audio/mpeg", "", .notAudio),
        ]
        for (status, mime, body, expected) in cases {
            let error = await fetch(status, mime, body)
            XCTAssertEqual(error, expected, "\(status) \(mime)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        }
    }

    func testExtensionIgnoresSubsonicEndpointName() {
        let url = URL(string: "https://s.test/rest/stream.view?id=1")!
        XCTAssertEqual(RemoteFileFetcher.fileExtension(for: url, format: .flac), "flac")
        XCTAssertEqual(RemoteFileFetcher.fileExtension(for: URL(string: "https://s.test/a.m4a")!, format: .mp3), "m4a")
    }
}

final class CloudFileTests: XCTestCase {
    func testPlaceholderNames() {
        let folder = URL(fileURLWithPath: "/m/Album")
        func real(_ name: String) -> String? {
            CloudFileDownloader.realFileURL(for: folder.appendingPathComponent(name))?.lastPathComponent
        }
        XCTAssertEqual(real("Song.mp3"), "Song.mp3")
        XCTAssertEqual(real(".Song.mp3.icloud"), "Song.mp3")
        XCTAssertNil(real("._Song.mp3"))
        XCTAssertNil(real(".Trash"))
    }

    func testPathMetadata() {
        let root = URL(fileURLWithPath: "/m")
        let full = PathMetadata(url: URL(fileURLWithPath: "/m/Paper Kites/Night Bus/02 - Rain.mp3"), root: root)
        XCTAssertEqual(full.title, "Rain")
        XCTAssertEqual(full.artist, "Paper Kites")
        XCTAssertEqual(full.album, "Night Bus")
        XCTAssertEqual(full.trackNumber, 2)
        // A song right in the chosen folder must not take the folders above it as artist.
        let loose = PathMetadata(url: URL(fileURLWithPath: "/m/99 Balloons.mp3"), root: root)
        XCTAssertEqual(loose.title, "99 Balloons")
        XCTAssertEqual(loose.artist, "")
        XCTAssertEqual(loose.album, "")
    }

    /// A scan lists songs that are still in iCloud, without downloading them.
    @MainActor
    func testScanListsSongsStillInTheCloud() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let album = root.appendingPathComponent("Paper Kites/Night Bus")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("x".utf8).write(to: album.appendingPathComponent(".01 First Stop.mp3.icloud"))
        try Data("x".utf8).write(to: album.appendingPathComponent("._01 First Stop.mp3"))

        let source = MusicSource(kind: .cloud, displayName: "T", config: .local(LocalSourceConfig()))
        defer { LibraryStore.shared.removeTracks(from: source.id) }
        let tracks = await LibraryScanner(store: .shared).scan(source: source, urls: [root])
        XCTAssertEqual(tracks.map(\.title), ["First Stop"])
        XCTAssertEqual(tracks.first?.artist, "Paper Kites")
    }

    func testMissingFileIsReported() async {
        do {
            try await CloudFileDownloader.ensureLocal(URL(fileURLWithPath: "/nope/song.mp3"))
            XCTFail("expected an error")
        } catch { XCTAssertEqual(error as? SourceError, .fileNotFound) }
    }

    /// Rescanning a cloud folder must not undo what was learned by playing the song.
    @MainActor
    func testRescanKeepsRealTagsAndRating() {
        let store = LibraryStore.shared
        let source = MusicSourceID()
        defer { store.removeTracks(from: source) }
        let uri = TrackURI.cloudFile(provider: .backblaze, fileID: "https://dl.test/file/m/a.mp3")
        let real = Track(title: "Real Title", source: source, uri: uri, format: .mp3, durationSeconds: 40,
                         artworkCacheKey: "art", rating: 4)
        store.merge(tracks: [real], from: source)
        store.merge(tracks: [Track(title: "a", source: source, uri: uri, format: .mp3, durationSeconds: 0)], from: source)
        XCTAssertEqual(store.tracks[real.id]?.title, "Real Title")
        store.merge(tracks: [Track(title: "New", source: source, uri: uri, format: .mp3, durationSeconds: 41)], from: source)
        XCTAssertEqual(store.tracks[real.id]?.title, "New")
        XCTAssertEqual(store.tracks[real.id]?.rating, 4)
        XCTAssertEqual(store.tracks[real.id]?.artworkCacheKey, "art")
    }
}

final class DLNAAddressTests: XCTestCase {
    private func control(_ address: String) throws -> String {
        let xml = "<root><service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType><controlURL>\(address)</controlURL></service></root>"
        return try DLNADescriptionParser().parseControlURL(
            data: Data(xml.utf8), baseURL: URL(string: "http://10.0.0.5:8200/desc/root.xml")!).absoluteString
    }

    func testControlAddressForms() throws {
        XCTAssertEqual(try control("/ctl/ContentDir"), "http://10.0.0.5:8200/ctl/ContentDir")
        XCTAssertEqual(try control("/ctl?id=1&amp;x=2"), "http://10.0.0.5:8200/ctl?id=1&x=2")
        XCTAssertEqual(try control("ctl"), "http://10.0.0.5:8200/desc/ctl")
        XCTAssertEqual(try control("http://10.0.0.5:9000/c"), "http://10.0.0.5:9000/c")
    }
}

final class OfflineIndexTests: XCTestCase {
    /// Unpinning one source used to forget the saved songs of every other source.
    func testIndexIsReadFromAllSourceFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = [UUID(), UUID()]
        for id in ids {
            let folder = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("\(id.uuidString).mp3"))
        }
        XCTAssertEqual(OfflineCacheService.trackIDsOnDisk(cacheRoot: root), Set(ids))
    }
}

final class QueueOrderTests: XCTestCase {
    private func track(_ title: String) -> Track {
        Track(title: title, source: MusicSourceID(), uri: .localFile(path: "/\(title)"), format: .mp3, durationSeconds: 1)
    }

    func testNextButtonLeavesRepeatOne() {
        let queue = Queue()
        queue.replace(with: [track("a"), track("b")])
        queue.repeatMode = .one
        XCTAssertEqual(queue.nextIndex, 0)
        XCTAssertEqual(queue.skipIndex, 1)
    }

    func testRepeatOneWinsOverShuffle() {
        let queue = Queue()
        queue.replace(with: [track("a"), track("b"), track("c")])
        queue.toggleShuffle()
        queue.repeatMode = .one
        XCTAssertEqual(queue.nextIndex, queue.currentIndex)
    }

    func testPlayNextWorksWithShuffle() {
        let queue = Queue()
        queue.replace(with: (0..<8).map { track("\($0)") })
        queue.toggleShuffle()
        queue.enqueue(track("wanted"))
        XCTAssertEqual(queue.nextTrack?.title, "wanted")
        // Every song is still played exactly once.
        var seen = [queue.currentTrack!.title]
        while queue.nextIndex != nil { queue.moveToNext(); seen.append(queue.currentTrack!.title) }
        XCTAssertEqual(Set(seen).count, 9)
        XCTAssertEqual(seen.count, 9)
    }

    /// Clear Queue with shuffle on used to crash.
    func testClearingAShuffledQueue() {
        let queue = Queue()
        queue.replace(with: [track("a"), track("b")])
        queue.toggleShuffle()
        queue.replace(with: [])
        XCTAssertNil(queue.currentTrack)
        XCTAssertNil(queue.nextIndex)
    }
}

// MARK: - Covers found online

final class AlbumMatchTests: XCTestCase {
    private func same(_ artist: String, _ album: String, _ foundArtist: String, _ foundAlbum: String) -> Bool {
        AlbumMatch.isSame(artist: artist, album: album, foundArtist: foundArtist, foundAlbum: foundAlbum)
    }

    func testRejectsAnotherAlbum() {
        XCTAssertFalse(same("Sky Letters", "Far Shore", "Boris Christoff", "The Very Best of Boris Christoff"))
        XCTAssertFalse(same("Paper Kites", "Night Bus", "Night Sky & Dallas Wilde", "Paper Kites"))
        XCTAssertFalse(same("Air", "Live", "Airbourne", "Live"))
        XCTAssertFalse(same("", "Greatest Hits", "Queen", "Greatest Hits"))
    }

    func testAcceptsEditionsAndSpelling() {
        XCTAssertTrue(same("The Beatles", "Abbey Road", "Beatles", "Abbey Road (Remastered)"))
        XCTAssertTrue(same("Sigur Ros", "Takk", "Sigur Rós", "Takk..."))
        XCTAssertTrue(same("Simon and Garfunkel", "Bookends", "Simon & Garfunkel", "Bookends"))
        XCTAssertTrue(same("Prince", "1999", "Prince & The Revolution", "1999 [Deluxe]"))
        XCTAssertTrue(same("Peter Gabriel", "(3)", "Peter Gabriel", "(3)"))
    }

    func testFindsTheWhiteAlbumByAnyOfItsNames() {
        for name in ["The White Album", "White Album", "The Beatles (The White Album)", "The Beatles [White Album] (Disc 1)",
                     "The Beatles (The White Album) (Disc Two)", "The Beatles Disc 1 (2009 Stereo Remaster)", "The Beatles"] {
            XCTAssertTrue(same("The Beatles", name, "The Beatles", "The Beatles (White Album)"), name)
        }
        for other in ["Abbey Road", "The White Album Recording Sessions Chronology", "1967-1970 (Blue Album)"] {
            XCTAssertFalse(same("The Beatles", "The White Album", "The Beatles", other), other)
        }
    }

    func testKeepsNicknamesApart() {
        XCTAssertFalse(same("Weezer", "Weezer (Blue Album)", "Weezer", "Weezer (Green Album)"))
        XCTAssertTrue(same("Weezer", "Weezer (Blue Album)", "Weezer", "Weezer (Blue Album) [Deluxe Edition]"))
        let exact = AlbumMatch.score(artist: "Weezer", album: "Weezer (Blue Album)", foundArtist: "Weezer", foundAlbum: "Weezer (Blue Album)")
        let plain = AlbumMatch.score(artist: "Weezer", album: "Weezer (Blue Album)", foundArtist: "Weezer", foundAlbum: "Weezer")
        XCTAssertGreaterThan(exact ?? 0, plain ?? 0)
    }

    func testDropsWhatTaggersAdd() {
        XCTAssertTrue(same("Herbie Hancock", "Death Wish - Original Soundtrack Album", "Herbie Hancock", "Death Wish"))
        XCTAssertTrue(same("The Moody Blues", "Aquestion Of Balance", "The Moody Blues", "A Question of Balance"))
        XCTAssertTrue(same("Westlife", "Westlife-Special edition", "Westlife", "Westlife"))
        XCTAssertTrue(same("Queen feat. David Bowie", "Hot Space", "Queen", "Hot Space"))
        XCTAssertTrue(same("Beck", "2002 - Sea Change", "Beck", "Sea Change"))
        XCTAssertEqual(AlbumTitle("1967-1970 (Blue Album)").name, "1967-1970")
        XCTAssertEqual(AlbumTitle("Soundtrack").name, "Soundtrack")
        XCTAssertTrue(same("The Beatles", "1962-1966 (Red Album)", "The Beatles", "The Beatles 1962 - 1966 (The Red Album)"))
        XCTAssertTrue(same("Red Hot Chilli Peppers", "Stadium Arcadium", "Red Hot Chili Peppers", "Stadium Arcadium"))
        XCTAssertFalse(same("Guns N' Roses", "Use Your Illusion I", "Guns N' Roses", "Use Your Illusion II"))
        XCTAssertTrue(same("Queen", "Greatest Hits, Vol. 2", "Queen", "Greatest Hits II"))
        XCTAssertFalse(same("Queen", "Greatest Hits, Vol. 2", "Queen", "Greatest Hits"))
        XCTAssertTrue(same("Radiohead", "My Iron Lung Ep", "Radiohead", "My Iron Lung"))
        XCTAssertFalse(same("Various Artists", "The Hits 13", "Various Artists", "The Hits 12"))
        XCTAssertEqual(AlbumTitle("Disc 1").name, "Disc 1")
    }
}

// MARK: - Searching

final class SearchTextTests: XCTestCase {
    func testTypingDoesntHaveToBeExact() {
        func finds(_ typed: String, _ name: String) -> Bool { name.searchable.contains(typed.searchable) }
        for typed in ["dont stop", "Don't Stop", "don’t stop"] {
            XCTAssertTrue(finds(typed, "Don’t Stop Me Now"), typed)
            XCTAssertTrue(finds(typed, "Don't Stop Me Now"), typed)
        }
        XCTAssertTrue(finds("sigur ros", "Sigur Rós"))
        XCTAssertTrue(finds("beyoncé", "Beyonce"))
        XCTAssertTrue(finds("old fashioned", "Good Old‐Fashioned Lover Boy"))
        XCTAssertTrue(finds("come back... be", "Come Back… Be Here"))
        XCTAssertFalse(finds("stop", "Start Me Up"))
    }
}

// MARK: - Track order

final class TrackOrderTests: XCTestCase {
    func testAlbumOrderFollowsDiscAndTrackNumbers() {
        func track(_ title: String, _ album: String, disc: Int?, number: Int?) -> Track {
            Track(title: title, artist: "A", albumArtist: "A", album: album, trackNumber: number, discNumber: disc,
                  source: MusicSourceID(), uri: .localFile(path: "/\(title)"), format: .mp3, durationSeconds: 1)
        }
        let tracks = [track("d", "B", disc: nil, number: 1), track("c", "A", disc: 2, number: 1),
                      track("a", "A", disc: 1, number: 10), track("b", "A", disc: nil, number: 2)]
        XCTAssertEqual(tracks.sorted(by: .album).map(\.title), ["b", "a", "c", "d"])
    }
}

// MARK: - Fetching the next server song early
@MainActor
final class NextSongFetchTests: XCTestCase {
    private var service: PlaybackService!
    private var engine: AudioEngine!
    private var tracks: [Track] = []
    /// Seconds the server waits before it sends each song, by file name.
    private var delays: [String: Double] = [:]
    private let savedCrossfade = UserDefaults.standard.object(forKey: "crossfadeDuration")

    override func setUp() async throws {
        URLProtocol.registerClass(StubProtocol.self)
        StubProtocol.requests = []
        delays = [:]
    }

    override func tearDown() async throws {
        service?.stop()
        service = nil
        URLProtocol.unregisterClass(StubProtocol.self)
        UserDefaults.standard.set(savedCrossfade, forKey: "crossfadeDuration")
    }

    private func start(songs: Int, seconds: Int = 4, crossfade: Double) {
        UserDefaults.standard.set(crossfade, forKey: "crossfadeDuration")
        let audio = TestAudio.wav(seconds: seconds)
        let delays = delays
        StubProtocol.handler = { request, _ in
            guard let url = request.url, url.host == "nas.test" else { return (404, "text/plain", Data()) }
            if let delay = delays[url.lastPathComponent] { Thread.sleep(forTimeInterval: delay) }
            return (200, "audio/wav", audio)
        }
        let source = MusicSourceID()
        tracks = (0..<songs).map {
            Track(title: "Song \($0)", source: source, uri: .dlnaURL(url: URL(string: "http://nas.test/\($0).wav")!),
                  format: .wav, durationSeconds: Double(seconds))
        }
        engine = AudioEngine()
        service = PlaybackService(engine: engine, sourceResolver: SourceResolver())
        service.queue.repeatMode = .off
        service.queue.shuffleMode = .off
        service.replace(with: tracks)
        service.play()
    }

    private func requested(_ index: Int) -> Int {
        StubProtocol.requests.filter { $0.request.url?.absoluteString == "http://nas.test/\(index).wav" }.count
    }

    private func wait(_ what: String, seconds: Double = 12, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    private func tempFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
            .filter { $0.hasPrefix("kenopsia_stream_") }
    }

    func testNextSongFollowsWithoutLoadingAgain() async throws {
        start(songs: 4, crossfade: 0)
        try await wait("first song") { service.state.status == .playing }
        try await wait("early fetch", seconds: 2) { requested(1) == 1 }
        XCTAssertEqual(service.state.currentTrackID, tracks[0].id)

        var statuses: [PlaybackStatus] = []
        let watch = service.$state.sink { statuses.append($0.status) }
        try await wait("last song", seconds: 25) { service.state.currentTrackID == tracks[3].id }
        watch.cancel()
        XCTAssertFalse(statuses.contains(.buffering), "a song had to load after the one before it ended")
        XCTAssertEqual((0..<4).map(requested), [1, 1, 1, 1])
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertLessThanOrEqual(tempFiles().count, 2, "played songs should be deleted")
    }

    /// iOS can stop the engine while it isn't used, for instance while casting. Songs then have to
    /// go through it again: the backup player has no visualizer, equalizer or gapless.
    func testUsesTheEngineAgainAfterTheSystemStoppedIt() async throws {
        start(songs: 3, seconds: 6, crossfade: 0)
        try await wait("first song") { service.state.status == .playing }
        service.pause()
        try XCTUnwrap(engine.activePlayer.engine).stop()

        service.next()
        try await wait("next song") { service.state.status == .playing && service.state.currentTrackID == tracks[1].id }
        XCTAssertEqual(engine.activePlayer.engine?.isRunning, true)
        XCTAssertTrue(engine.activePlayer.isPlaying, "the song plays through the backup player")

        engine.meter.startWatching()
        defer { engine.meter.stopWatching() }
        try await wait("visualizer", seconds: 3) { engine.meter.levels(at: CACurrentMediaTime()).contains { $0 > 0 } }
    }

    /// The visualizer has to move whenever a song plays, whatever happened before.
    func testVisualizerKeepsMoving() async throws {
        start(songs: 6, seconds: 20, crossfade: 0)
        engine.meter.startWatching()
        defer { engine.meter.stopWatching() }
        try await wait("first song") { service.state.status == .playing }
        let system = try XCTUnwrap(engine.activePlayer.engine)
        func moves(_ when: String) async throws {
            try await wait("playing \(when)", seconds: 5) { service.state.status == .playing }
            // Leave out what was measured before.
            engine.meter.reset()
            try await wait("visualizer \(when)", seconds: 5) { engine.meter.levels(at: CACurrentMediaTime()).contains { $0 > 0 } }
            let position = service.state.positionSeconds
            try await wait("song goes on \(when)", seconds: 3) { service.state.positionSeconds > position }
            XCTAssertTrue(service.canShowSpectrum, when)
        }
        try await moves("at the start")

        service.pause(); try await Task.sleep(for: .milliseconds(300)); service.togglePlayPause()
        try await moves("after a pause")

        service.seek(to: 8)
        try await moves("after skipping within the song")

        service.next()
        try await moves("in the next song")

        // Headphones plugged in: iOS stops the engine and says so.
        system.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: system)
        try await moves("after changing speakers")

        // A phone call, or a long pause: iOS stops the engine and says nothing.
        service.pause(); system.stop(); service.togglePlayPause()
        try await moves("after a long pause")

        service.stop(); system.stop(); service.play()
        try await moves("after stopping")

        // The feed itself is lost.
        system.mainMixerNode.removeTap(onBus: 0)
        try await moves("after losing the feed")
    }

    /// A Bluetooth speaker is switched off: the music pauses, and the Lock Screen knows it. iOS
    /// reports the lost speaker and the stopped engine in either order.
    func testPausesWhenTheSpeakerIsSwitchedOff() async throws {
        start(songs: 3, seconds: 20, crossfade: 0)
        try await wait("first song") { service.state.status == .playing && service.state.positionSeconds > 0.5 }
        let system = try XCTUnwrap(engine.activePlayer.engine)
        let speakerLost = {
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        }
        let engineStopped = {
            system.stop()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: system)
        }
        for order in [[speakerLost, engineStopped], [engineStopped, speakerLost]] {
            order.forEach { $0() }
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(service.state.status, .paused)
            XCTAssertFalse(system.isRunning, "iOS shows a pause button while the engine runs")
            let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
            XCTAssertEqual((info?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue, 0)
            let position = service.state.positionSeconds
            XCTAssertGreaterThan(position, 0.4)

            service.togglePlayPause()
            try await wait("goes on") { service.state.status == .playing && service.state.positionSeconds > position + 0.3 }
            XCTAssertLessThan(service.state.positionSeconds, position + 2, "goes on where it was")
            XCTAssertTrue(service.canShowSpectrum)
            XCTAssertTrue(engine.activePlayer.isPlaying)
        }
        speakerLost()
        service.next()
        try await wait("next song") { service.state.status == .playing && service.state.currentTrackID == tracks[1].id }
        XCTAssertTrue(engine.activePlayer.isPlaying)
    }

    /// The same in a later song, which was lined up while the one before it played.
    func testSpeakerSwitchedOffInALaterSong() async throws {
        for crossfade in [0.0, 1.0] {
            start(songs: 4, seconds: 5, crossfade: crossfade)
            try await wait("second song") { service.state.currentTrackID == tracks[1].id && service.state.positionSeconds > 1.5 }
            let system = try XCTUnwrap(engine.activePlayer.engine)
            system.stop()
            try await Task.sleep(for: .milliseconds(100))
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: system)
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(service.state.status, .paused, "crossfade \(crossfade)")
            XCTAssertEqual(service.state.currentTrackID, tracks[1].id, "skipped, crossfade \(crossfade)")
            XCTAssertFalse(system.isRunning)
            service.togglePlayPause()
            try await wait("the third song follows") { service.state.status == .playing && service.state.currentTrackID == tracks[2].id }
            service.stop()
        }
    }

    /// iOS stops the engine while a song plays, and says nothing.
    func testGoesOnWithTheSameSongAfterASilentStop() async throws {
        start(songs: 3, seconds: 20, crossfade: 0)
        try await wait("first song") { service.state.status == .playing && service.state.positionSeconds > 1 }
        try XCTUnwrap(engine.activePlayer.engine).stop()
        let position = service.state.positionSeconds
        try await wait("goes on") { service.state.positionSeconds > position + 0.5 }
        XCTAssertEqual(service.state.currentTrackID, tracks[0].id)
        XCTAssertEqual(service.state.status, .playing)
        XCTAssertTrue(engine.activePlayer.isPlaying)
    }

    func testBarsWaitForALateSpeaker() {
        let meter = SpectrumMeter()
        meter.startWatching()
        meter.setSoundDelay(2)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410)!
        buffer.frameLength = 4410
        for i in 0..<4410 { buffer.floatChannelData![0][i] = sin(Float(i) * 0.06) * 0.5 }
        let now = CACurrentMediaTime()
        meter.add(buffer)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(meter.levels(at: now + 0.1).contains { $0 > 0 })
        XCTAssertTrue(meter.levels(at: now + 2.05).contains { $0 > 0 })
    }

    func testCrossfadeStartsBeforeTheSongEnds() async throws {
        start(songs: 3, seconds: 6, crossfade: 2)
        try await wait("first song") { service.state.status == .playing }
        let began = Date()
        try await wait("second song") { service.state.currentTrackID == tracks[1].id }
        XCTAssertLessThan(Date().timeIntervalSince(began), 5.4)
        XCTAssertEqual(service.state.status, .playing)
        try await wait("third song") { service.state.currentTrackID == tracks[2].id }
    }

    func testSlowDownloadDoesNotCutTheSongShort() async throws {
        delays = ["1.wav": 7]
        start(songs: 2, crossfade: 2)
        try await wait("first song") { service.state.status == .playing }
        let began = Date()
        try await wait("second song") { service.queue.currentIndex == 1 }
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 3.5)
        try await wait("second song plays") { service.state.currentTrackID == tracks[1].id && service.state.status == .playing }
        XCTAssertEqual(requested(1), 1, "the running download should be shared")
    }

    func testStoppingWhileTheNextSongDownloads() async throws {
        delays = ["1.wav": 2]
        start(songs: 2, crossfade: 0)
        try await wait("early fetch") { requested(1) == 1 }
        service.stop()
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(service.state.status, .stopped)
        XCTAssertFalse(engine.stagingIsReady)
    }

    func testSleepTimerAtEndOfSong() async throws {
        start(songs: 2, crossfade: 0)
        try await wait("first song") { service.state.status == .playing }
        try await wait("next song ready") { engine.stagingIsReady }
        service.setSleepTimer(.endOfSong)
        XCTAssertFalse(engine.stagingIsReady)
        try await wait("paused") { service.state.status == .paused }
        XCTAssertEqual(service.state.currentTrackID, tracks[1].id)
        XCTAssertNil(service.sleepTimer)
        service.togglePlayPause()
        try await wait("plays on") { service.state.status == .playing && service.state.positionSeconds > 0.3 }
        XCTAssertEqual(service.queue.currentIndex, 1)
    }

    func testSleepTimerFadesAndPauses() async throws {
        start(songs: 1, seconds: 12, crossfade: 0)
        try await wait("first song") { service.state.status == .playing }
        service.setSleepTimer(.at(.now.addingTimeInterval(0.5)))
        try await wait("paused", seconds: 9) { service.state.status == .paused }
        XCTAssertEqual(engine.volume, service.state.volume)
        XCTAssertNil(service.sleepTimer)
    }

    func testCarriesOnAfterRestart() async throws {
        start(songs: 3, seconds: 12, crossfade: 0)
        try await wait("first song") { service.state.status == .playing }
        service.skipTo(index: 1)
        try await wait("second song") { service.state.currentTrackID == tracks[1].id }
        service.seek(to: 6)
        service.pause()
        try await Task.sleep(for: .seconds(1))   // the queue and position are saved shortly after

        let restarted = PlaybackService(sourceResolver: SourceResolver())
        XCTAssertEqual(restarted.state.status, .paused)
        XCTAssertEqual(restarted.state.nowPlayingTitle, "Song 1")
        XCTAssertEqual(restarted.state.positionSeconds, 6, accuracy: 0.5)
        restarted.togglePlayPause()
        try await wait("plays on from there") { restarted.state.status == .playing && restarted.state.positionSeconds > 6.3 }
        restarted.stop()
    }
}
