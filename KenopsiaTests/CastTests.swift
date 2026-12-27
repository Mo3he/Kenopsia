import Combine
import XCTest
@testable import Kenopsia

/// Plays by hand: a test says when a song ends.
@MainActor
private final class PretendSpeaker: CastSpeaker {
    @Published var isCasting = false
    var isCastingPublisher: AnyPublisher<Bool, Never> { $isCasting.eraseToAnyPublisher() }
    var castPositionSeconds = 0.0
    var castDurationSeconds = 0.0
    var playingKey: String?
    var onEvent: ((CastEvent) -> Void)?

    var songs: [CastSong] = []
    var place = 0
    var loads: [(title: String, seconds: Double, url: URL)] = []
    /// How many times it isn't ready for more songs.
    var refusals = 0
    var isPaused = false
    var titles: [String] { songs.dropFirst(place).map(\.track.title) }

    func load(_ song: CastSong, startAt seconds: Double) -> Bool {
        songs = [song]
        place = 0
        castPositionSeconds = seconds
        playingKey = song.key
        loads.append((song.track.title, seconds, song.url))
        return true
    }
    func keep(_ count: Int, thenAdd new: [CastSong]) -> Bool {
        if refusals > 0 { refusals -= 1; return false }
        XCTAssertGreaterThan(count, place, "the song that is playing must stay")
        songs = songs.prefix(count) + new
        return true
    }
    func pause() { isPaused = true }
    func resume() { isPaused = false }
    func stop() {}
    func seek(to seconds: Double) { castPositionSeconds = seconds }
    func setVolume(_ volume: Float) {}

    /// Goes to the next song by itself, as a real one does. Nobody hears of it while the phone sleeps.
    func songEnds(isPhoneAsleep: Bool = false) {
        guard place + 1 < songs.count else { onEvent?(.finished); return }
        place += 1
        castPositionSeconds = 0
        playingKey = songs[place].key
        if !isPhoneAsleep { onEvent?(.song(key: songs[place].key)) }
    }
}

@MainActor
final class CastTests: XCTestCase {
    private var speaker: PretendSpeaker!
    private var service: PlaybackService!

    override func tearDown() async throws {
        service?.stop()
        service = nil
    }

    private func songs(_ count: Int, seconds: Double = 200) -> [Track] {
        let source = MusicSourceID()
        return (0..<count).map {
            Track(title: "\($0)", source: source, uri: .dlnaURL(url: URL(string: "http://nas.test/\($0).mp3")!),
                  format: .mp3, durationSeconds: seconds)
        }
    }

    private func start(_ tracks: [Track], repeating: RepeatMode = .off) async throws {
        speaker = PretendSpeaker()
        service = PlaybackService(sourceResolver: SourceResolver(), speaker: speaker)
        service.stop()
        service.setSleepTimer(nil)
        service.queue.shuffleMode = .off
        service.queue.repeatMode = repeating
        service.queue.replace(with: tracks)
        speaker.isCasting = true
        try await wait("first song") { self.speaker.loads.count == 1 && self.service.state.status == .playing }
    }

    private func wait(_ what: String, seconds: Double = 5, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private var title: String { service.state.nowPlayingTitle }

    func testSpeakerGoesOnWithoutThePhone() async throws {
        try await start(songs(60))
        try await wait("next songs") { self.speaker.titles.count == 51 }
        speaker.songEnds()
        XCTAssertEqual(title, "1")
        XCTAssertEqual(service.queue.currentIndex, 1)
        XCTAssertEqual(service.state.status, .playing)
        // Three songs end in someone's pocket.
        speaker.songEnds(isPhoneAsleep: true)
        speaker.songEnds(isPhoneAsleep: true)
        speaker.songEnds()
        XCTAssertEqual(title, "4")
        XCTAssertEqual(service.queue.currentIndex, 4)
        try await wait("more songs") { self.speaker.titles.count == 51 }
        XCTAssertEqual(speaker.titles, (4...54).map(String.init))
        XCTAssertEqual(speaker.loads.count, 1, "nothing had to start again")
    }

    func testEndOfTheQueue() async throws {
        try await start(songs(2))
        try await wait("next song") { self.speaker.titles == ["0", "1"] }
        speaker.songEnds()
        speaker.songEnds()
        XCTAssertEqual(service.state.status, .stopped)
        XCTAssertEqual(speaker.loads.count, 1)
    }

    /// If the next songs never got there, the app still goes on by itself.
    func testGoesOnWhenTheSpeakerHasNothingLeft() async throws {
        let tracks = songs(3)
        speaker = nil
        try await start(tracks)
        speaker.songs = Array(speaker.songs.prefix(1))
        speaker.onEvent?(.finished)
        try await wait("second song") { self.speaker.loads.last?.title == "1" }
        XCTAssertEqual(service.queue.currentIndex, 1)
    }

    func testChangesToTheQueueReachTheSpeaker() async throws {
        let tracks = songs(5)
        try await start(tracks)
        try await wait("next songs") { self.speaker.titles.count == 5 }
        speaker.refusals = 2
        service.queue.move(fromOffsets: [4], toOffset: 1)
        try await wait("moved") { self.speaker.titles == ["0", "4", "1", "2", "3"] }
        service.queue.remove(at: [2])
        try await wait("removed") { self.speaker.titles == ["0", "4", "2", "3"] }
        service.queue.repeatMode = .one
        try await wait("repeat one") { self.speaker.titles.prefix(3) == ["0", "0", "0"] }
        speaker.songEnds()
        XCTAssertEqual(title, "0")
        XCTAssertEqual(service.queue.currentIndex, 0)
        service.queue.repeatMode = .all
        try await wait("repeat all") { self.speaker.titles.prefix(6) == ["0", "4", "2", "3", "0", "4"] }
        for _ in 0..<4 { speaker.songEnds() }
        XCTAssertEqual(service.queue.currentIndex, 0)
        XCTAssertEqual(speaker.loads.count, 1)
    }

    func testShuffleOrderIsTheSame() async throws {
        try await start(songs(8), repeating: .all)
        service.queue.toggleShuffle()
        let expected = service.queue.tracksAhead(20).map(\.title)
        XCTAssertEqual(expected.count, 20)
        try await wait("shuffled") { self.speaker.titles.dropFirst().prefix(20) == expected[...] }
        for next in expected {
            speaker.songEnds()
            XCTAssertEqual(title, next)
            XCTAssertEqual(service.queue.currentTrack?.title, next)
        }
    }

    func testSleepTimer() async throws {
        try await start(songs(9))
        try await wait("next songs") { self.speaker.titles.count == 9 }
        // 500 seconds: this song, the next, and the one that is on by then.
        service.setSleepTimer(.at(Date().addingTimeInterval(500)))
        try await wait("fewer songs") { self.speaker.titles == ["0", "1", "2"] }
        service.setSleepTimer(.endOfSong)
        try await wait("only this one") { self.speaker.titles == ["0"] }
        speaker.songEnds()
        XCTAssertEqual(service.state.status, .paused)
        XCTAssertEqual(title, "1")
        XCTAssertNil(service.sleepTimer)
    }

    func testPauseAtTheSpeaker() async throws {
        try await start(songs(2))
        speaker.onEvent?(.paused)
        XCTAssertEqual(service.state.status, .paused)
        speaker.onEvent?(.playing)
        XCTAssertEqual(service.state.status, .playing)
    }

    /// The app was closed, and the speaker went on.
    func testFindsTheSongTheSpeakerIsAt() async throws {
        let tracks = songs(6)
        speaker = PretendSpeaker()
        service = PlaybackService(sourceResolver: SourceResolver(), speaker: speaker)
        service.stop()
        service.queue.shuffleMode = .off
        service.queue.replace(with: tracks)
        speaker.playingKey = CastSong(track: tracks[3], url: URL(string: "http://nas.test/3.mp3")!).key
        speaker.castPositionSeconds = 42
        speaker.isCasting = true
        try await wait("song") { self.speaker.loads.count == 1 }
        XCTAssertEqual(speaker.loads[0].title, "3")
        XCTAssertEqual(speaker.loads[0].seconds, 42)
        XCTAssertEqual(service.queue.currentIndex, 3)
    }

    func testSongThatCantBePlayedSaysSo() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cast.wav")
        try Data([1]).write(to: file)
        try await start([Track(title: "A", source: MusicSourceID(), uri: .localFile(path: file.path), format: .wav, durationSeconds: 9)])
        speaker.onEvent?(.failed)
        XCTAssertEqual(service.state.status, .paused)
        XCTAssertNotNil(service.playbackError)
        service.togglePlayPause()
        try await wait("again") { self.speaker.loads.count == 2 && self.service.state.status == .playing }
        XCTAssertNil(service.playbackError)
    }

    /// A display needs an address for the cover, and the phone has to answer there.
    func testCoverAndSongFromThePhone() async throws {
        let key = "cast-test-cover"
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 50, height: 50)).image { $0.fill(CGRect(x: 0, y: 0, width: 50, height: 50)) }
        ArtworkCache.shared.store(imageData: picture.pngData()!, forKey: key)
        defer { ArtworkCache.shared.remove(forKey: key) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cast.wav")
        try Data(repeating: 7, count: 5000).write(to: file)
        var tracks = (0..<6).map { Track(title: "\($0)", source: MusicSourceID(), uri: .localFile(path: file.path), format: .wav, durationSeconds: 9) }
        tracks[0].artworkCacheKey = key
        try await start(tracks)
        try await wait("next songs") { self.speaker.titles == ["0", "1", "2", "3"] }
        /// A Mac's firewall can block the address on the network.
        func inside(_ url: URL) -> URL {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            parts.host = "127.0.0.1"
            return parts.url!
        }
        let cover = inside(try XCTUnwrap(speaker.songs[0].cover))
        let (data, response) = try await URLSession.shared.data(from: cover)
        XCTAssertEqual(response.mimeType, "image/jpeg")
        XCTAssertNotNil(UIImage(data: data))
        // The first song can still be fetched when the next ones are ready.
        for song in speaker.songs {
            let (data, _) = try await URLSession.shared.data(from: inside(song.url))
            XCTAssertEqual(data.count, 5000)
        }
    }
}
