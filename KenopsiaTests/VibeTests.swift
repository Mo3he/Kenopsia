import AVFoundation
import SwiftUI
import XCTest
@testable import Kenopsia

final class VibeTests: XCTestCase {
    private let source = MusicSourceID()
    private let now = Date.now

    private func song(_ title: String, by artist: String = "", _ genres: String..., album: String = "", seconds: Double = 200,
                      plays: Int = 0, daysAgo: Double? = nil, added: Double = 0, number: Int? = nil, heart: Bool = false, bpm: Double? = nil) -> Track {
        Track(title: title, artist: artist.isEmpty ? title : artist, albumArtist: artist, album: album, genre: genres.first ?? "",
              moreGenres: Array(genres.dropFirst()), trackNumber: number, source: source, uri: .localFile(path: "/\(UUID())"),
              format: .mp3, durationSeconds: seconds, playCount: plays,
              lastPlayedAt: daysAgo.map { now.addingTimeInterval(-$0 * 86_400) },
              dateAdded: now.addingTimeInterval(-added * 86_400), isFavourited: heart, bpm: bpm)
    }

    private func titles(_ mood: Mood, _ library: [Track]) -> Set<String> {
        Set(VibePicker.mix(mood, from: library).map(\.title))
    }

    func testGenreNamesAreReadHoweverTheyAreWritten() {
        XCTAssertEqual(GenreFeel.known(in: "Hip-Hop/Rap"), ["hip hop", "rap"])
        XCTAssertEqual(GenreFeel.known(in: "Hard Bop"), ["hard bop"])
        XCTAssertEqual(GenreFeel.known(in: "Swedish Indie Folk"), ["indie", "folk"])
        XCTAssertEqual(GenreFeel.known(in: ""), [])
        XCTAssertNil(GenreFeel.of(["Unknown", "genre"]))
        XCTAssertEqual(song("a", "Rock; Pop", "Soft Rock").allGenres, ["Rock", "Pop", "Soft Rock"])
    }

    func testAllGenresOfASongDecide() {
        let library = [song("soft", "Rock", "Soft Rock", "Folk"), song("loud", "Rock", "Heavy Metal"), song("plain", "Rock"),
                       song("house", "Electronic", "House"), song("jazz", "Jazz", "Hard Bop"), song("reggae", "Reggae"),
                       song("trip", "Electronic", "Trip Hop"), song("none")]
        XCTAssertTrue(titles(.energy, library).isSuperset(of: ["loud", "plain"]))
        XCTAssertTrue(titles(.energy, library).isDisjoint(with: ["soft", "jazz", "trip", "reggae"]))
        XCTAssertEqual(titles(.party, library), ["house"])
        XCTAssertEqual(titles(.focus, library), ["jazz"])
        XCTAssertEqual(titles(.feelGood, library), ["reggae", "house"])
        XCTAssertTrue(titles(.chill, library).isSuperset(of: ["soft", "jazz"]))
        XCTAssertTrue(titles(.lateNight, library).isSuperset(of: ["trip", "jazz"]))
        for mood in Mood.allCases {
            XCTAssertTrue(titles(mood, library).isDisjoint(with: ["none"]), "\(mood) was filled up")
            XCTAssertEqual(VibePicker.mix(mood, from: []), [])
        }
        XCTAssertTrue(titles(.chill, library).isDisjoint(with: ["loud", "house"]))
    }

    /// Plain "Rock" and "Pop" are a mix when there is nothing better, and stay out when there is.
    func testWideGenresAreOnlyForSmallLibraries() {
        let rock = (0..<30).map { song("rock \($0)", "Rock") }, pop = (0..<30).map { song("pop \($0)", "Pop") }
        XCTAssertGreaterThanOrEqual(VibePicker.mix(.energy, from: rock).count, 20)
        XCTAssertGreaterThanOrEqual(VibePicker.mix(.party, from: pop).count, 20)
        XCTAssertGreaterThanOrEqual(VibePicker.mix(.feelGood, from: pop).count, 20)
        let metal = (0..<100).map { song("metal \($0)", "Heavy Metal") }
        XCTAssertTrue(titles(.energy, rock + metal).allSatisfy { $0.hasPrefix("metal") })
    }

    func testUnclearSongsTakeAfterTheirAlbumOrArtist() {
        let library = [song("a", by: "Band", "Metal", album: "One"), song("b", by: "Band", album: "One"), song("c", by: "Band", "Rock", album: "Two")]
        XCTAssertEqual(titles(.energy, library), ["a", "b", "c"])
    }

    func testAWrongTagIsOutvotedByTheArtist() {
        let library = (0..<6).map { song("m\($0)", by: "Band", "Metal", "Thrash Metal") } + [song("odd", by: "Band", "Easy Listening")]
        XCTAssertFalse(titles(.chill, library).contains("odd"))
    }

    func testMixesAreVariedAndDoNotRepeat() {
        let library = (0..<30).flatMap { a in (0..<20).map { song("\(a)-\($0)", by: "Artist \(a)", "House") } }
        let first = VibePicker.mix(.party, from: library)
        XCTAssertEqual(first.count, 40)
        XCTAssertLessThanOrEqual(Dictionary(grouping: first, by: \.artist).values.map(\.count).max()!, 3)
        XCTAssertFalse(zip(first, first.dropFirst()).contains { $0.artist == $1.artist })
        let second = VibePicker.mix(.party, from: library, recent: Set(first.map(\.id)))
        XCTAssertLessThan(Set(first.map(\.id)).intersection(second.map(\.id)).count, 8)

        // One artist only is still a mix, and the same song from two albums comes once.
        XCTAssertGreaterThanOrEqual(VibePicker.mix(.party, from: Array(library.prefix(20))).count, 20)
        XCTAssertEqual(VibePicker.mix(.party, from: [song("x", by: "A", "House"), song("X", by: "a", "House")]).count, 1)
    }

    func testRadioAndTalkingStayOut() {
        let radio = Track(title: "Radio", source: source, uri: .webRadio(streamURL: URL(string: "https://example.com")!), format: .mp3, durationSeconds: 0)
        let library = [radio, song("talk", "Interview"), song("intro", "House", seconds: 20), song("song", "House")]
        XCTAssertEqual(VibePicker.anything(from: library).map(\.title), ["song"])
    }

    func testFavouritesForgottenAndNewest() {
        let library = [
            song("heart", album: "Old", daysAgo: 90, added: 100, heart: true), song("often", album: "Old", plays: 9, daysAgo: 70, added: 100),
            song("lately", album: "Old", plays: 9, daysAgo: 5, added: 100), song("never", album: "Old", added: 100),
            song("two", by: "N", album: "New", added: 1, number: 2), song("one", by: "N", album: "New", added: 1.1, number: 1),
        ]
        XCTAssertEqual(VibePicker.favourites(from: library).map(\.title), ["heart"])
        XCTAssertEqual(Set(VibePicker.forgotten(from: library).map(\.title)), ["heart", "often"])
        XCTAssertEqual(VibePicker.newest(from: library).prefix(2).map(\.title), ["one", "two"])
        XCTAssertEqual(VibePicker.newest(from: library, limit: 3).count, 3)
    }

    @MainActor func testLargeLibraryIsQuick() {
        let genres = ["Rock", "House", "Jazz", "Reggae", "Metal", "", "Folk", "Pop"]
        let library = (0..<20_000).map { song("\($0)", by: "Artist \($0 % 700)", genres[$0 % 8], "Pop Rock") }
        let start = Date.now
        XCTAssertEqual(LibraryVibe.all[0].generate(from: library).count, 40)
        XCTAssertLessThan(Date.now.timeIntervalSince(start), 3)
    }

    // MARK: - Reading and keeping genres
    func testLibrariesFromBeforeStillOpen() throws {
        var saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(song("a", "Rock", "Folk"))) as! [String: Any]
        XCTAssertEqual(saved["moreGenres"] as? [String], ["Folk"])
        saved["moreGenres"] = nil
        var old = try JSONDecoder().decode(Track.self, from: JSONSerialization.data(withJSONObject: saved))
        XCTAssertEqual(old.allGenres, ["Rock"])
        old.moreGenres = ["Folk"]
        old.genre = "Metal"
        XCTAssertEqual(old.allGenres, ["Metal"], "A genre set by hand should replace the old ones")
    }

    func testServersGiveAllGenres() throws {
        let subsonic = try JSONDecoder().decode(SubsonicSong.self, from: Data(
            #"{"id":"1","title":"T","genre":"Rock","genres":[{"name":"Rock"},{"name":"Soft Rock"}]}"#.utf8))
        XCTAssertEqual(subsonic.track(albumArtist: nil, sourceID: source).allGenres, ["Rock", "Soft Rock"])
        let older = try JSONDecoder().decode(SubsonicSong.self, from: Data(#"{"id":"1","title":"T","genre":"Rock"}"#.utf8))
        XCTAssertEqual(older.track(albumArtist: nil, sourceID: source).allGenres, ["Rock"])
        let jellyfin = try JSONDecoder().decode(JellyfinSongs.self, from: Data(
            #"{"TotalRecordCount":1,"Items":[{"Name":"T","Id":"1","Genres":["Rock","Folk"]}]}"#.utf8))
        XCTAssertEqual(jellyfin.Items[0].track(sourceID: source).allGenres, ["Rock", "Folk"])
    }

    func testFLACTagsAreRead() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).flac")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        do {
            let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1])
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
            buffer.frameLength = 44_100
            try file.write(from: buffer)
        }
        func number(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
        let tags = ["TITLE=T", "Genre=Rock", "GENRE=Folk", "ALBUMARTIST=AA", "TRACKNUMBER=3/9", "DISCNUMBER=2", "DATE=1999-01-02", "BPM=99"]
        let block = number(0) + number(tags.count) + tags.reduce(into: Data()) { $0 += number($1.utf8.count) + Data($1.utf8) }
        // Put the tags right after the first block, and drop those the encoder wrote.
        let old = [UInt8](try Data(contentsOf: url))
        var out = Data(old[0..<4]), at = 4, last = false
        while !last {
            let kind = old[at] & 127, size = Int(old[at + 1]) << 16 | Int(old[at + 2]) << 8 | Int(old[at + 3])
            last = old[at] & 128 != 0
            if kind == 0 { out += [0] + old[(at + 1)..<(at + 4 + size)] }
            at += 4 + size
        }
        out += [0x84, UInt8(block.count >> 16 & 255), UInt8(block.count >> 8 & 255), UInt8(block.count & 255)]
        try (out + block + old[at...]).write(to: url)

        let meta = await MetadataReader().read(url: url)
        XCTAssertEqual(meta.genres, ["Rock", "Folk"])
        XCTAssertEqual(meta.albumArtist, "AA")
        XCTAssertEqual(meta.trackNumber, 3)
        XCTAssertEqual(meta.discNumber, 2)
        XCTAssertEqual(meta.year, 1999)
        XCTAssertEqual(meta.bpm, 99)
    }
}

final class ArtistPageTests: XCTestCase {
    @MainActor func testWholeArtistPlaysAlbumByAlbum() {
        let store = LibraryStore.shared, source = MusicSourceID(), library = LibraryViewModel()
        func song(_ title: String, _ album: String, _ year: Int, _ number: Int) -> Track {
            Track(title: title, artist: "Whole Artist", albumArtist: "Whole Artist", album: album, year: year, trackNumber: number,
                  source: source, uri: .localFile(path: "/\(UUID())"), format: .mp3, durationSeconds: 100)
        }
        store.merge(tracks: [song("c", "Old", 1990, 1), song("b", "New", 2020, 2), song("a", "New", 2020, 1)], from: source)
        defer { store.removeTracks(from: source) }
        XCTAssertEqual(library.songs(by: store.artists["whole artist"]!).map(\.title), ["a", "b", "c"])
        library.selectedSourceID = MusicSourceID()
        XCTAssertEqual(library.songs(by: store.artists["whole artist"]!), [])
    }
}

// MARK: - Covers
final class MissingCoverTests: XCTestCase {
    /// A music server that only knows how to send a cover.
    private actor CoverServer: MusicServerAdapter {
        nonisolated let session = URLSession.shared
        nonisolated let address = ServerAddress(config: SubsonicSourceConfig(serverURL: "http://server.test", username: "", keychainKey: ""),
                                                session: .shared, check: .subsonic)
        let sourceID = MusicSourceID()
        let account = ""
        let picture: Data
        private(set) var asked: [String] = []
        init(picture: Data) { self.picture = picture }

        func coverURL(id: String) -> URL? { nil }
        func coverArt(id: String) -> Data? { asked.append(id); return picture }
        func fetchTracks() -> [Track] { [] }
        func streamURL(for trackID: String, maxBitrate: Int?) throws -> URL { throw URLError(.unsupportedURL) }
        func timedLyrics(songID: String) -> [LyricsLine]? { nil }
        func revision() -> String? { nil }
        func startScan() {}
        func isScanning() -> Bool { false }
        func starredSongs() -> Set<String> { [] }
        func setStarred(_ on: Bool, songs: [String]) {}
        func playlists() -> [ServerPlaylist] { [] }
        func songs(inPlaylist id: String) -> [String] { [] }
        func createPlaylist(name: String, songs: [String]) -> String { "" }
        func editPlaylist(id: String, name: String?, removing: [Int], adding: [String]) {}
        func deletePlaylist(id: String) {}
    }

    /// The list, an album's page and a search result ask for the cover themselves, also when
    /// the app has only just opened and the server isn't set up yet.
    @MainActor func testEveryScreenAsksForAMissingCover() async throws {
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 50, height: 50)).image { UIColor.red.setFill(); $0.fill($0.format.bounds) }
        let store = LibraryStore.shared, library = LibraryViewModel()
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        let screens: [(String, (Album) -> AnyView)] = [
            ("list", { AnyView(AlbumRowView(album: $0)) }),
            ("page", { album in AnyView(NavigationStack { AlbumDetailView(album: album) }) }),
            ("row", { AnyView(MiniArtworkView(cacheKey: $0.artworkCacheKey)) }),
        ]
        for (name, screen) in screens {
            let source = MusicSourceID(), key = "subsonic_\(source.rawValue)_mf-1"
            let song = Track(title: "One", artist: "Cover \(name)", albumArtist: "Cover \(name)", album: "Album", source: source,
                             uri: .subsonicID(serverID: source.rawValue, trackID: "1"), format: .mp3, durationSeconds: 100, artworkCacheKey: key)
            store.merge(tracks: [song], from: source)
            defer { store.removeTracks(from: source); ArtworkCache.shared.remove(forKey: key) }
            let album = try XCTUnwrap(store.albums[Album.id(artist: song.artist, title: "Album")])
            window.rootViewController = UIHostingController(rootView: screen(album)
                .environmentObject(library).environmentObject(PlayerViewModel()))
            window.isHidden = false
            try await Task.sleep(for: .milliseconds(600))
            let server = CoverServer(picture: picture.pngData()!)
            await SourceResolver.shared.register(adapter: server, for: source)
            for _ in 0..<50 where !ArtworkCache.shared.hasArtwork(forKey: key) { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertTrue(ArtworkCache.shared.hasArtwork(forKey: key), "No cover on the \(name)")
            let asked = await server.asked
            XCTAssertEqual(asked, ["mf-1"])
        }
        window.isHidden = true
    }
}
