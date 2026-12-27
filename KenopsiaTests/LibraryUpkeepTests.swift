import SwiftUI
import XCTest
@testable import Kenopsia

@MainActor
private func emptyStore() -> LibraryStore {
    LibraryStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json"))
}

// MARK: - Scanning
@MainActor
final class ScanTests: XCTestCase {
    private var folder: URL!
    private var source: MusicSource!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("scan-\(UUID())")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Band/Album"), withIntermediateDirectories: true)
        source = MusicSource(kind: .local, displayName: "Test", config: .local(LocalSourceConfig()))
        for name in ["One", "Two", "Three"] { try add(name) }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        ScanIndex.delete(for: source.id)
    }

    private func add(_ name: String, seconds: Int = 1) throws {
        try TestAudio.wav(seconds: seconds).write(to: folder.appendingPathComponent("Band/Album/\(name).wav"))
    }

    func testOnlyNewAndChangedFilesAreRead() async throws {
        let store = emptyStore()
        let scanner = LibraryScanner(store: store)
        await scanner.scan(source: source, urls: [folder])
        var read = await scanner.filesRead
        XCTAssertEqual(read, 3)
        XCTAssertEqual(store.tracks.count, 3)

        let again = await scanner.scan(source: source, urls: [folder])
        read = await scanner.filesRead
        XCTAssertEqual(read, 0)
        XCTAssertEqual(again.count, 3, "unchanged songs still count as found")

        try add("Four")
        try add("Two", seconds: 2)
        await scanner.scan(source: source, urls: [folder])
        read = await scanner.filesRead
        XCTAssertEqual(read, 2)
        XCTAssertEqual(store.tracks.count, 4)
        XCTAssertEqual(store.tracks.values.first { $0.title == "Two" }?.durationSeconds ?? 0, 2, accuracy: 0.1)
    }

    func testMovedFolderKeepsFavouritesAndPlaylists() async throws {
        let store = emptyStore()
        let scanner = LibraryScanner(store: store)
        await scanner.scan(source: source, urls: [folder])
        var one = try XCTUnwrap(store.tracks.values.first { $0.title == "One" })
        one.isFavourited = true
        one.playCount = 7
        store.update(track: one)

        let moved = folder.deletingLastPathComponent().appendingPathComponent("scan-\(UUID())")
        try FileManager.default.moveItem(at: folder, to: moved)
        folder = moved
        let found = await scanner.scan(source: source, urls: [folder])
        store.pruneTracks(from: source.id, keepingURIKeys: Set(found.map(\.uri.stableKey)))

        XCTAssertEqual(store.tracks.count, 3)
        let kept = try XCTUnwrap(store.tracks[one.id])
        XCTAssertTrue(kept.isFavourited)
        XCTAssertEqual(kept.playCount, 7)
        guard case .localFile(let path) = kept.uri else { return XCTFail() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testUnreadableLibraryIsKeptAside() throws {
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID())")
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: place) }
        try Data("not a library".utf8).write(to: place.appendingPathComponent("library.json"))
        let store = LibraryStore(storageURL: place.appendingPathComponent("library.json"))
        store.save(playlist: Playlist(name: "New"))
        XCTAssertEqual(try Data(contentsOf: place.appendingPathComponent("library-unreadable.json")), Data("not a library".utf8))
    }
}

// MARK: - Opening files
final class FileOpenerTests: XCTestCase {
    func testSameFileIsKeptOnceAndOthersGetANumber() throws {
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID())")
        defer { try? FileManager.default.removeItem(at: place) }
        let inbox = place.appendingPathComponent("in"), folder = place.appendingPathComponent("kept")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let file = inbox.appendingPathComponent("Song.wav")
        try Data("a".utf8).write(to: file)
        XCTAssertEqual(try FileOpener.keepCopy(of: file, in: folder).lastPathComponent, "Song.wav")
        XCTAssertEqual(try FileOpener.keepCopy(of: file, in: folder).lastPathComponent, "Song.wav")
        try Data("b".utf8).write(to: file)
        XCTAssertEqual(try FileOpener.keepCopy(of: file, in: folder).lastPathComponent, "Song 2.wav")
    }

    func testPlaylistFindsSongs() {
        let source = MusicSourceID()
        func song(_ path: String, _ artist: String, _ title: String) -> Track {
            Track(title: title, artist: artist, source: source, uri: .localFile(path: path), format: .mp3, durationSeconds: 1)
        }
        let library = [song("/m/A/X/01.mp3", "A", "First"), song("/m/B/Y/01.mp3", "B", "Other"),
                       song("/m/C/Söng.flac", "C", "Söng"),
                       Track(title: "Served", artist: "D", source: source, uri: .subsonicID(serverID: UUID(), trackID: "9"),
                             format: .mp3, durationSeconds: 1)]
        let text = "\u{FEFF}#EXTM3U\r\n#EXTINF:1,B - Other\r\nD:\\Music\\B\\Y\\01.mp3\r\n\r\nfile:///x/C/S%C3%B6ng.flac\r\n#EXTINF:2,D - Served\r\ngone.mp3\r\nmissing.mp3\r\n"
        let entries = M3U.entries(in: text)
        XCTAssertEqual(entries.count, 4)
        XCTAssertEqual(M3U.match(entries, in: library).map(\.title), ["Other", "Söng", "Served"])
    }
}

// MARK: - Server sync
@MainActor
final class ServerSyncTests: XCTestCase {
    private actor FakeServer: ServerLibrary {
        var account = "me@one.test"
        var starred: Set<String> = []
        var lists: [String: (name: String, songs: [String], version: Int)] = [:]
        var refuses = false
        var offline = false
        var edits = 0
        func set(_ change: @Sendable (isolated FakeServer) -> Void) { change(self) }
        private func check(_ writing: Bool = false) throws {
            if offline { throw URLError(.notConnectedToInternet) }
            if writing, refuses { throw SourceError.notAllowed }
        }
        func starredSongs() throws -> Set<String> { try check(); return starred }
        func setStarred(_ on: Bool, songs: [String]) throws {
            try check(true)
            if on { starred.formUnion(songs) } else { starred.subtract(songs) }
        }
        func playlists() throws -> [ServerPlaylist] {
            try check()
            return lists.map { ServerPlaylist(id: $0.key, name: $0.value.name, changed: "\($0.value.version)") }
        }
        func songs(inPlaylist id: String) throws -> [String] { try check(); return lists[id]?.songs ?? [] }
        func createPlaylist(name: String, songs: [String]) throws -> String {
            try check(true)
            XCTAssertLessThanOrEqual(songs.count, ServerSync.createLimit)
            let id = "new\(lists.count)"
            lists[id] = (name, songs, 1)
            return id
        }
        func editPlaylist(id: String, name: String?, removing: [Int], adding: [String]) throws {
            try check(true)
            edits += 1
            var list = lists[id]!
            for i in removing.sorted(by: >) { list.songs.remove(at: i) }
            list.songs += adding
            list.name = name ?? list.name
            list.version += 1
            lists[id] = list
        }
        func deletePlaylist(id: String) throws { try check(true); lists[id] = nil }
    }

    private let server = FakeServer()
    private let source = MusicSourceID()
    private var store: LibraryStore!
    private var sync: ServerSync!
    private let suite = "sync-tests"

    override func setUp() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        store = emptyStore()
        sync = ServerSync(store: store, defaults: UserDefaults(suiteName: suite)!)
        store.merge(tracks: (0..<60).map { track("s\($0)") }, from: source)
    }

    private func track(_ id: String) -> Track {
        Track(title: id, source: source, uri: .subsonicID(serverID: source.rawValue, trackID: id), format: .mp3, durationSeconds: 1)
    }
    private func run() async throws { try await sync.sync(sourceID: source, server: server) }
    private func entry(_ id: String) -> Track { store.tracks.values.first { $0.title == id }! }
    private func heart(_ id: String, _ on: Bool) { var t = entry(id); t.isFavourited = on; store.update(track: t) }
    private func hearts() -> Set<String> { Set(store.tracks.values.filter(\.isFavourited).map(\.title)) }
    private func titles(_ p: Playlist) -> [String] { p.trackIDs.compactMap { store.tracks[$0]?.title } }
    private var only: Playlist { store.playlists.values.first! }

    func testFavouritesGoBothWays() async throws {
        heart("s1", true)
        await server.set { $0.starred = ["s2", "unknown"] }
        try await run()
        XCTAssertEqual(hearts(), ["s1", "s2"])
        var starred = await server.starred
        XCTAssertEqual(starred, ["s1", "s2", "unknown"])

        // Changed on both sides, with the server out of reach in between.
        heart("s1", false); heart("s3", true)
        await server.set { $0.offline = true }
        try? await run()
        await server.set { $0.offline = false; $0.starred.remove("s2"); $0.starred.insert("s4") }
        try await run()
        XCTAssertEqual(hearts(), ["s3", "s4"])
        starred = await server.starred
        XCTAssertEqual(starred, ["s3", "s4", "unknown"])
    }

    func testPlaylistChangesOnBothSidesAreMerged() async throws {
        await server.set { $0.lists["p"] = ("Mix", ["s1", "gone", "s2", "s3"], 1) }
        try await run()
        XCTAssertEqual(titles(only), ["s1", "s2", "s3"])
        try await run()
        var edits = await server.edits
        XCTAssertEqual(edits, 0, "nothing to send back")

        var mine = only
        mine.trackIDs.removeAll { $0 == entry("s2").id }
        mine.trackIDs.append(entry("s5").id)
        mine.name = "My Mix"
        store.save(playlist: mine)
        await server.set { $0.lists["p"] = ("Mix", ["s1", "gone", "s2", "s3", "s4"], 2) }
        try await run()
        let lists = await server.lists
        let list = try XCTUnwrap(lists["p"])
        XCTAssertEqual(list.songs, ["s1", "gone", "s3", "s4", "s5"], "songs Kenopsia doesn't know must survive")
        XCTAssertEqual(list.name, "My Mix")
        XCTAssertEqual(titles(only), ["s1", "s3", "s4", "s5"])
        try await run()
        edits = await server.edits
        XCTAssertEqual(edits, 1)
    }

    func testSongsLostFromTheLibraryAreNotRemovedOnTheServer() async throws {
        await server.set { $0.lists["p"] = ("Mix", ["s1", "s2"], 1) }
        try await run()
        store.delete(trackID: entry("s1").id)
        store.merge(tracks: [track("s1")], from: source)   // back, with a new identity
        try await run()
        let lists = await server.lists
        XCTAssertEqual(lists["p"]?.songs, ["s1", "s2"])
        XCTAssertEqual(titles(only), ["s1", "s2"])
    }

    func testUploadDeleteAndReadOnly() async throws {
        var big = Playlist(name: "Big")
        big.trackIDs = (0..<60).map { entry("s\($0)").id }
        big.server = ServerPlaylistLink(sourceID: source.rawValue, playlistID: "", name: "Big", songIDs: [])
        store.save(playlist: big)
        try await run()
        try await run()
        var lists = await server.lists
        XCTAssertEqual(lists.count, 1)
        XCTAssertEqual(lists.values.first?.songs, (0..<60).map { "s\($0)" })

        // Someone else's playlist: changes are undone, and deleting only hides it.
        await server.set { $0.lists["x"] = ("Theirs", ["s1"], 1) }
        try await run()
        await server.set { $0.refuses = true }
        var theirs = try XCTUnwrap(store.playlists.values.first { $0.name == "Theirs" })
        theirs.trackIDs = []
        store.save(playlist: theirs)
        try await run()
        theirs = try XCTUnwrap(store.playlists[theirs.id])
        XCTAssertEqual(titles(theirs), ["s1"])
        XCTAssertTrue(theirs.isReadOnly)
        ServerSync.rememberDeleted(theirs.server!, in: sync.defaults)
        store.delete(playlistID: theirs.id, fromServer: true)
        try await run()
        XCTAssertNil(store.playlists.values.first { $0.name == "Theirs" })

        // Our own goes from both; one deleted on the server goes here.
        await server.set { $0.refuses = false; $0.lists["y"] = ("Short", ["s2"], 1) }
        try await run()
        lists = await server.lists
        XCTAssertNil(lists["x"])
        await server.set { $0.lists["y"] = nil }
        try await run()
        XCTAssertEqual(store.playlists.values.map(\.name), ["Big"])
    }

    func testAnotherOrResetServerDeletesNothing() async throws {
        await server.set {
            $0.starred = ["s1", "s2", "s3"]
            for i in 1...3 { $0.lists["p\(i)"] = ("List \(i)", ["s\(i)"], 1) }
        }
        try await run()
        XCTAssertEqual(store.playlists.count, 3)

        // Set up again: same address, everything gone.
        await server.set { $0.starred = []; $0.lists = [:] }
        try await run()
        XCTAssertEqual(hearts(), ["s1", "s2", "s3"])
        XCTAssertEqual(store.playlists.count, 3)
        XCTAssertTrue(store.playlists.values.allSatisfy { $0.server == nil })
        let starred = await server.starred
        XCTAssertEqual(starred, ["s1", "s2", "s3"])

        // Another server, with one playlist and one heart of its own.
        await server.set { $0.lists["a"] = ("A", ["s1"], 1) }
        try await run()
        await server.set { $0.account = "me@two.test"; $0.starred = ["s9"]; $0.lists = ["b": ("B", ["s1"], 1)] }
        try await run()
        XCTAssertEqual(hearts(), ["s1", "s2", "s3", "s9"])
        XCTAssertEqual(Set(store.playlists.values.map(\.name)), ["List 1", "List 2", "List 3", "A", "B"])
    }

    func testOldSavedPlaylistsStillLoad() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Playlist(name: "Old"))) as? [String: Any])
        json["server"] = nil
        let old = try JSONDecoder().decode(Playlist.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.server)
        let config = try JSONDecoder().decode(SubsonicSourceConfig.self, from: Data(
            #"{"serverURL":"http://nas.test","username":"u","keychainKey":"k","allowsSelfSignedCertificate":false}"#.utf8))
        XCTAssertNotEqual(config.syncsWithServer, false)
    }
}

// MARK: - Siri and Shortcuts
@MainActor
final class ShortcutTests: XCTestCase {
    func testActionsPlayTheRightSongs() async throws {
        let store = LibraryStore.shared, playback = PlaybackService.shared
        let source = MusicSourceID()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        try TestAudio.wav(seconds: 5).write(to: file)
        var tracks = (0..<3).map {
            Track(title: "Shortcut \($0)", source: source, uri: .localFile(path: file.path + "#\($0)"), format: .wav, durationSeconds: 5)
        }
        tracks[0] = Track(title: "Shortcut 0", source: source, uri: .localFile(path: file.path), format: .wav, durationSeconds: 5)
        tracks[0].isFavourited = true
        store.merge(tracks: tracks, from: source)
        var playlist = Playlist(name: "Shortcut List")
        playlist.trackIDs = [tracks[0].id, tracks[2].id]
        store.save(playlist: playlist)
        defer {
            playback.stop()
            store.delete(playlistID: playlist.id)
            store.removeTracks(from: source)
            try? FileManager.default.removeItem(at: file)
        }

        let found = try await PlaylistQuery().entities(matching: "shortcut l")
        XCTAssertEqual(found.map(\.id), [playlist.id])
        let play = PlayPlaylistIntent()
        play.playlist = found[0]
        play.shuffle = false
        _ = try await play.perform()
        XCTAssertEqual(playback.queue.tracks.map(\.id), playlist.trackIDs)

        _ = try await PlayFavouritesIntent().perform()
        XCTAssertTrue(playback.queue.tracks.contains { $0.id == tracks[0].id })
        XCTAssertFalse(playback.queue.tracks.contains { $0.id == tracks[1].id })

        _ = try await ShuffleLibraryIntent().perform()
        XCTAssertEqual(playback.queue.tracks.count, store.tracks.count)

        XCTAssertEqual(Set(VibeChoice.allCases.map(\.rawValue)).subtracting(LibraryVibe.all.map(\.id)), [])
        _ = try await SleepTimerIntent().perform()
        XCTAssertNotNil(playback.sleepTimer)
        playback.setSleepTimer(nil)
    }
}

// MARK: - Test audio
enum TestAudio {
    /// A 220 Hz tone, too soft to hear when tests play it on a Mac, as a 16-bit mono WAV file.
    static func wav(seconds: Int, rate: Int = 44_100) -> Data {
        var data = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = seconds * rate * 2
        data.append(Data("RIFF".utf8)); add(UInt32(36 + bytes)); data.append(Data("WAVEfmt ".utf8))
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(UInt32(rate)); add(UInt32(rate * 2)); add(UInt16(2)); add(UInt16(16))
        data.append(Data("data".utf8)); add(UInt32(bytes))
        for i in 0..<(seconds * rate) { add(Int16(sin(Double(i) * 2 * .pi * 220 / Double(rate)) * 20)) }
        return data
    }
}

// MARK: - Songs from a server
@MainActor
final class ServerSongTests: XCTestCase {
    /// What Navidrome 0.66 sends, shortened.
    private let answer = Data("""
    {"subsonic-response":{"status":"ok","version":"1.16.1","album":{"id":"al1","name":"Hits","artist":"Various Artists","song":[
      {"id":"1","title":"One","album":"Hits","artist":"Ann","track":1,"duration":200,"bitRate":320,"suffix":"mp3","coverArt":"mf-1",
       "created":"2026-12-01T10:20:30.123456789Z","samplingRate":44100,"bitDepth":0,"channelCount":2,
       "displayAlbumArtist":"Various Artists","explicitStatus":"explicit","replayGain":{"trackGain":-6.5,"albumGain":-7}},
      {"id":"2","title":"Two","album":"Hits","artist":"Bob","track":2,"duration":100,"suffix":"flac","created":"2026-12-01T10:20:30Z","replayGain":{}}
    ]}}}
    """.utf8)

    func testCompilationIsOneAlbumWithEverythingTheServerKnows() throws {
        let source = MusicSourceID()
        let album = try XCTUnwrap(JSONDecoder().decode(SubsonicResponse<AlbumDetail>.self, from: answer).subsonicResponse.album)
        let tracks = (album.song ?? []).map { $0.track(albumArtist: album.artist, sourceID: source) }
        let store = emptyStore()
        store.merge(tracks: tracks, from: source)
        XCTAssertEqual(store.albums.count, 1)
        XCTAssertEqual(store.albums.values.first?.artist, "Various Artists")
        XCTAssertEqual(tracks.map(\.artist), ["Ann", "Bob"])
        XCTAssertEqual(tracks[0].replayGainTrack, -6.5)
        XCTAssertEqual(tracks[0].sampleRateHz, 44100)
        XCTAssertNil(tracks[0].bitDepth, "0 means unknown")
        XCTAssertTrue(tracks[0].isExplicit)
        XCTAssertFalse(tracks[1].isExplicit)
        for track in tracks {
            XCTAssertEqual(track.dateAdded.timeIntervalSince1970, 1_796_120_430, accuracy: 1)
        }
    }

    func testTimedLyrics() async throws {
        func lines(_ lyrics: String) throws -> [LyricsLine]? {
            try JSONDecoder().decode(SubsonicLyrics.self, from: Data(
                #"{"subsonic-response":{"status":"ok","lyricsList":{\#(lyrics)}}}"#.utf8)).timedLines
        }
        let timed = try lines(#""structuredLyrics":[{"lang":"xxx","synced":false,"line":[{"value":"no time"}]},{"lang":"eng","synced":true,"offset":-100,"line":[{"start":1500,"value":"hello"}]}]"#)
        XCTAssertEqual(timed?.map(\.text), ["hello"])
        XCTAssertEqual(timed?.first?.timestampSeconds ?? 0, 1.6, accuracy: 0.001)
        XCTAssertNil(try lines(#""structuredLyrics":[{"lang":"xxx","synced":false,"line":[{"value":"no time"}]}]"#))
        XCTAssertNil(try lines(""))
        let file = await LyricsService().parseLRC(content: "[00:01.50]a\n[01:02.345]b\n[00:03]c")
        XCTAssertEqual(file.map(\.timestampSeconds), [1.5, 3, 62.345])
    }

    func testMissingAlbumIsToldApartFromOtherErrors() throws {
        func answer(_ code: Int) throws -> SubsonicResponse<AlbumDetail> {
            try JSONDecoder().decode(SubsonicResponse<AlbumDetail>.self, from: Data(
                #"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":\#(code),"message":"x"}}}"#.utf8))
        }
        XCTAssertTrue(try answer(70).isNotFound)
        XCTAssertFalse(try answer(0).isNotFound)
        XCTAssertFalse(try answer(0).isOK)
    }
}

// MARK: - Library lists
@MainActor
final class LibraryListTests: XCTestCase {
    private let source = MusicSourceID(), other = MusicSourceID()

    private func song(_ title: String, album: String, from source: MusicSourceID) -> Track {
        Track(title: title, artist: "A", albumArtist: "A", album: album, source: source,
              uri: .localFile(path: "/\(title).mp3"), format: .mp3, durationSeconds: 3600)
    }

    func testKeptListsFollowEveryChange() throws {
        let store = emptyStore()
        let library = LibraryViewModel(libraryStore: store)
        XCTAssertTrue(library.tracks.isEmpty)
        store.merge(tracks: [song("b", album: "X", from: source), song("a", album: "Y", from: source)], from: source)
        store.merge(tracks: [song("c", album: "Z", from: other)], from: other)
        XCTAssertEqual(library.tracks.map(\.title), ["b", "a", "c"])
        XCTAssertEqual(library.totalHours, 3)
        library.sortOrder = .title
        XCTAssertEqual(library.tracks.map(\.title), ["a", "b", "c"])
        library.filterText = "x"
        XCTAssertEqual(library.tracks.map(\.title), ["b"])
        XCTAssertEqual(library.filteredAlbums.map(\.title), ["X"])
        library.filterText = ""
        library.selectedSourceID = other
        XCTAssertEqual(library.albums.map(\.title), ["Z"])
        XCTAssertEqual(library.artists.count, 1)
        XCTAssertEqual(library.populatedSourceIDs, [source, other])
        library.selectedSourceID = nil
        var a = try XCTUnwrap(library.tracks.first)
        a.isFavourited = true
        store.update(track: a)
        XCTAssertEqual(library.tracks.first?.isFavourited, true)
        store.delete(trackID: a.id)
        XCTAssertEqual(library.tracks.map(\.title), ["b", "c"])
        store.save(playlist: Playlist(name: "P"))
        XCTAssertEqual(library.playlists.map(\.name), ["P"])
    }

    func testSongsStartAPlaylistAndAreAddedOnce() throws {
        let store = emptyStore(), library = LibraryViewModel(libraryStore: store)
        store.merge(tracks: [song("a", album: "X", from: source), song("b", album: "X", from: source)], from: source)
        let ids = library.tracks.map(\.id)
        library.createPlaylist(named: "  Road trip ", with: [ids[0]])
        let playlist = try XCTUnwrap(library.playlists.first)
        XCTAssertEqual(playlist.name, "Road trip")
        library.addTracks(ids, to: playlist.id)
        XCTAssertEqual(library.playlists.first?.trackIDs, ids)
    }

    func testLargeLibraryIsQuickToRead() {
        let store = emptyStore()
        store.merge(tracks: (0..<6000).map { song("s\($0)", album: "al\($0 / 10)", from: source) }, from: source)
        let library = LibraryViewModel(libraryStore: store)
        _ = library.tracks
        let start = Date()
        for _ in 0..<1000 { XCTAssertEqual(library.tracks.count + library.albums.count, 6600) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
    }
}

// MARK: - Spectrum
final class SpectrumTests: XCTestCase {
    func testToneShowsInItsBandSixtyTimesASecond() {
        let meter = SpectrumMeter()
        meter.startWatching()
        let tone = (0..<9600).map { Float(sin(2 * Double.pi * 1200 * Double($0) / 48_000)) }
        meter.process(Array(tone[..<4800]), sampleRate: 48_000, arrivedAt: 10)
        meter.process(Array(tone[4800...]), sampleRate: 48_000, arrivedAt: 10.1)
        let levels = meter.levels(at: 10.15)
        XCTAssertEqual(levels.firstIndex(of: levels.max()!), 8, "1000 to 1600 Hz")
        var seen: [[Float]] = []
        let rising = tone[..<4800].enumerated().map { $1 * Float($0) / 4800 }
        meter.process(rising, sampleRate: 48_000, arrivedAt: 20)
        for step in 0..<6 { seen.append(meter.levels(at: 20 + Double(step) / 60 + 0.001)) }
        XCTAssertEqual(Set(seen).count, 6, "a new picture every 60th of a second")
        XCTAssertEqual(meter.levels(at: 21).max(), 0, "silent when the sound stops")
    }

    func testScopeShowsTheWaveAndHoldsItStill() {
        let meter = SpectrumMeter()
        meter.startWatching()
        // Not a whole number of waves per picture, so it would run if it wasn't held.
        let tone = (0..<9600).map { Float(0.5 * sin(2 * Double.pi * 210 * Double($0) / 48_000)) }
        meter.process(tone, sampleRate: 48_000, arrivedAt: 10)
        for time in [10.06, 10.1, 10.15] {
            let wave = meter.wave(at: time)
            XCTAssertEqual(wave.count, SpectrumMeter.wavePoints)
            XCTAssertEqual(wave.max()!, 0.5, accuracy: 0.02)
            XCTAssertEqual(wave.min()!, -0.5, accuracy: 0.02)
            XCTAssertEqual(wave[0], 0, accuracy: 0.12)
            XCTAssertGreaterThan(wave[3], wave[0])
        }
        XCTAssertEqual(meter.wave(at: 20), [])

        let bars = SpectrumBars()
        bars.advance(to: 0, magnitudes: [], wave: [Float](repeating: 5, count: SpectrumMeter.wavePoints))
        XCTAssertLessThanOrEqual(bars.wave.max()!, 1, "loud music stays inside")
        for step in 1..<120 { bars.advance(to: Double(step) / 60, magnitudes: []) }
        XCTAssertEqual(bars.wave.max()!, 0, accuracy: 0.01, "flat after the music stops")
    }

    /// Every style draws something, at any size, and fast enough for 60 a second.
    @MainActor
    func testEveryStyleDraws() throws {
        let bars = SpectrumBars()
        let magnitudes = (0..<SpectrumMeter.bandCount).map { Float($0 % 3 == 0 ? 0.3 : 0.03) }
        let sound = (0..<SpectrumMeter.wavePoints).map { sin(Float($0) * 0.2) * 0.4 }
        for step in 0..<20 { bars.advance(to: Double(step) / 60, magnitudes: magnitudes, wave: sound) }
        XCTAssertGreaterThan(bars.levels[0], 0.5)

        for style in VisualizerStyle.allCases {
            for width in [0.5, 1, 5, 327, 640] {
                let canvas = Canvas { context, size in SpectrumView.draw(style, bars, in: &context, size: size, accent: .cyan) }
                let renderer = ImageRenderer(content: canvas.frame(width: width, height: 40))
                renderer.scale = 3
                let image = renderer.cgImage
                if width == 640 {
                    let bytes = try XCTUnwrap(image?.dataProvider?.data) as Data
                    XCTAssertGreaterThan(bytes.filter { $0 > 60 }.count, 2000, "\(style) is empty")
                }
            }
            let canvas = Canvas { context, size in SpectrumView.draw(style, bars, in: &context, size: size, accent: .cyan) }
            let start = CACurrentMediaTime()
            for _ in 0..<20 {
                let renderer = ImageRenderer(content: canvas.frame(width: 640, height: 40))
                renderer.scale = 3
                _ = renderer.cgImage?.dataProvider?.data
            }
            let each = (CACurrentMediaTime() - start) / 20
            print("DRAWN \(style) \(String(format: "%.1f", each * 1000)) ms")
            XCTAssertLessThan(each, 0.1, "\(style)")
        }
    }

    func testTapsGoThroughEveryStyleAndRound() {
        var style = VisualizerStyle.retro, seen: [VisualizerStyle] = []
        repeat { seen.append(style); style = style.next } while style != .retro && seen.count < 10
        XCTAssertEqual(seen, VisualizerStyle.allCases)
    }

    func testBarsRiseFastFallSlowlyAndHoldTheirPeak() {
        let bars = SpectrumBars(), loud = [Float](repeating: 1, count: 14)
        for step in 0..<12 { bars.advance(to: Double(step) / 60, magnitudes: loud) }
        XCTAssertGreaterThan(bars.levels[0], 0.95)
        for step in 12..<30 { bars.advance(to: Double(step) / 60, magnitudes: []) }
        XCTAssertLessThan(bars.levels[0], 0.3)
        XCTAssertGreaterThan(bars.peaks[0], 0.95)
        for step in 30..<400 { bars.advance(to: Double(step) / 60, magnitudes: []) }
        XCTAssertEqual(bars.peaks[0], 0, accuracy: 0.01)
    }
}

// MARK: - Albums and covers
@MainActor
final class AlbumTests: XCTestCase {
    func testCapitalsDontSplitAnAlbum() {
        let source = MusicSourceID(), store = emptyStore()
        func song(_ n: Int, _ artist: String, _ album: String, cover: String?) -> Track {
            Track(title: "\(n)", artist: artist, albumArtist: artist, album: album, trackNumber: n, source: source,
                  uri: .localFile(path: "/\(n).mp3"), format: .mp3, durationSeconds: 1, artworkCacheKey: cover)
        }
        store.merge(tracks: [song(1, "Kings of Leon", "By the Way", cover: nil), song(2, "Kings Of Leon", "By The Way", cover: "two"),
                             song(3, "Kings of Leon", "By the Way", cover: "three")], from: source)
        XCTAssertEqual(store.albums.count, 1)
        XCTAssertEqual(store.artists.count, 1)
        let album = store.albums[Album.id(artist: "kings of leon", title: "by the way")]
        XCTAssertEqual(album?.title, "By The Way")
        XCTAssertEqual(album?.trackIDs.compactMap { store.tracks[$0]?.title }, ["1", "2", "3"])
        XCTAssertEqual(album?.artworkCacheKey, "two")
    }

    func testStoredStandInsGoAndRealCoversStay() {
        func picture(_ colour: UIColor) -> Data {
            UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80)).pngData { colour.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 80, height: 80)) }
        }
        let cache = ArtworkCache.shared, mine = "subsonic_\(UUID())_", other = "subsonic_\(UUID())_"
        let standIn = picture(.blue)
        cache.store(imageData: standIn, forKey: mine + "al-1")
        cache.store(imageData: picture(.red), forKey: mine + "al-2")
        cache.store(imageData: standIn, forKey: other + "al-1")
        cache.removeCopies(of: standIn, keyPrefix: mine)
        XCTAssertFalse(cache.hasArtwork(forKey: mine + "al-1"))
        XCTAssertNil(cache.fullImage(forKey: mine + "al-1"))
        XCTAssertTrue(cache.hasArtwork(forKey: mine + "al-2"))
        XCTAssertTrue(cache.hasArtwork(forKey: other + "al-1"), "another server")
        [mine + "al-2", other + "al-1"].forEach(cache.remove(forKey:))
    }
}

// MARK: - Copies of songs
@MainActor
final class RemoveCopiesTests: XCTestCase {
    private let source = MusicSourceID()

    private func song(_ n: Int, _ artist: String = "Ann") -> Track {
        Track(title: "Song \(n / 2)", artist: artist, albumArtist: artist, album: "A", source: source,
              uri: .localFile(path: "/copy/\(n).mp3"), format: .mp3, durationSeconds: 200)
    }

    func testKeeperTakesTheCopysPlace() throws {
        let store = emptyStore()
        var keeper = song(0), copy = song(1), other = song(2)
        copy.isFavourited = true; copy.playCount = 3; keeper.playCount = 1; other.playCount = 9
        store.merge(tracks: [keeper, copy, other], from: source)
        var playlist = Playlist(name: "P")
        playlist.trackIDs = [other.id, copy.id, keeper.id]
        store.save(playlist: playlist)
        store.removeCopies(keepers: [copy.id: keeper.id])
        XCTAssertEqual(store.tracks.count, 2)
        XCTAssertEqual(store.tracks[keeper.id]?.isFavourited, true)
        XCTAssertEqual(store.tracks[keeper.id]?.playCount, 4)
        XCTAssertEqual(store.playlists[playlist.id]?.trackIDs, [other.id, keeper.id])
        XCTAssertEqual(store.albums.values.first?.trackIDs.count, 2)
    }

    func testRemovedCopiesStayAwayUntilTheKeeperGoes() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
        let songs = [song(0), song(1), song(1000)]
        var store = LibraryStore(storageURL: file)
        store.merge(tracks: songs, from: source)
        store.removeCopies(keepers: [songs[1].id: songs[0].id])
        store = LibraryStore(storageURL: file)
        store.merge(tracks: songs, from: source)
        XCTAssertEqual(Set(store.tracks.keys), [songs[0].id, songs[2].id])
        // The kept song's file is deleted: the copy is needed again.
        store.pruneTracks(from: source, keepingURIKeys: [songs[1].uri.stableKey, songs[2].uri.stableKey])
        store.merge(tracks: Array(songs[1...]), from: source)
        XCTAssertEqual(Set(store.tracks.values.map(\.uri)), [songs[1].uri, songs[2].uri])
    }

    func testForgettingBringsCopiesBack() {
        let store = emptyStore(), songs = [song(0), song(1)]
        store.merge(tracks: songs, from: source)
        store.removeCopies(keepers: [songs[1].id: songs[0].id])
        store.forgetRemovedCopies()
        store.merge(tracks: songs, from: source)
        XCTAssertEqual(store.tracks.count, 2)
    }

    func testThousandsGoAtOnce() {
        let store = emptyStore()
        store.merge(tracks: (0..<6000).map { song($0, "Artist \($0 / 20)") }, from: source)
        let groups = DuplicateFinder.duplicateGroups(in: Array(store.tracks.values))
        XCTAssertEqual(groups.count, 3000)
        var keepers: [UUID: UUID] = [:]
        for group in groups { for copy in group.redundantCopies { keepers[copy.id] = group.tracks[0].id } }
        let start = Date()
        store.removeCopies(keepers: keepers)
        XCTAssertEqual(store.tracks.count, 3000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }
}

// MARK: - Artist pictures
final class ArtistPhotoTests: XCTestCase {
    func testLidarrAdds() async throws {
        let session = StubProtocol.session()
        StubProtocol.handler = { request, _ in
            let json = switch request.url!.path {
            case "/api/v1/search": #"[{"foreignId":"a","artist":{"artistName":"Ann","artistType":"Person","disambiguation":"","extra":5}},{"foreignId":"b","album":{"title":"One","id":0,"releaseDate":"1998-01-16T00:00:00Z","albumType":"Album","artist":{"artistName":"Bob"}}},{"foreignId":"c","album":{"title":"Two","id":7,"monitored":false,"artist":{"artistName":"Bob","id":3}}}]"#
            case "/api/v1/rootfolder": #"[{"path":"/m","defaultQualityProfileId":2,"defaultMetadataProfileId":3}]"#
            case "/api/v1/calendar": #"[{"id":2,"title":"B","releaseDate":"2027-02-01T00:00:00Z"},{"id":1,"title":"A","releaseDate":"2027-01-01T00:00:00Z"}]"#
            case "/api/v1/queue": #"{"totalRecords":1,"records":[{"id":4,"title":"x","size":200,"sizeleft":50,"status":"downloading"}]}"#
            default: "[]"
            }
            return (request.httpMethod == "POST" ? 201 : 200, "application/json", Data(json.utf8))
        }
        let lidarr = Lidarr(address: "nas.test", apiKey: "k", session: session)
        func body() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: StubProtocol.requests.last!.body) as? [String: Any])
        }
        let found = try await lidarr.find("a+b & c")
        XCTAssertEqual(StubProtocol.requests.last?.request.url?.query, "term=a%2Bb%20%26%20c")
        XCTAssertEqual(found.map(\.detail), ["Person", "Bob \u{00B7} 1998 \u{00B7} Album", "Bob"])

        try await lidarr.add(found[0], wanting: .future)
        var sent = try body()
        XCTAssertEqual(sent["extra"] as? Int, 5, "Lidarr gets back all it said")
        XCTAssertEqual(sent["rootFolderPath"] as? String, "/m")
        XCTAssertEqual(sent["qualityProfileId"] as? Int, 2)
        XCTAssertEqual((sent["addOptions"] as? [String: Any])?["monitor"] as? String, "future")

        try await lidarr.add(found[1])
        sent = try body()
        XCTAssertEqual(StubProtocol.requests.last?.request.url?.path, "/api/v1/album")
        XCTAssertEqual(sent["monitored"] as? Bool, true)
        XCTAssertEqual(((sent["artist"] as? [String: Any])?["addOptions"] as? [String: Any])?["monitor"] as? String, "none")

        try await lidarr.add(found[2])
        XCTAssertEqual(StubProtocol.requests.last?.request.url?.path, "/api/v1/album/monitor")
        XCTAssertEqual(try body()["albumIds"] as? [Int], [7])

        let upcoming = try await lidarr.upcoming()
        XCTAssertEqual(upcoming.map(\.title), ["A", "B"])
        XCTAssertTrue(upcoming[0].day?.contains("2027") == true)
        let downloads = try await lidarr.downloads()
        XCTAssertEqual(downloads[0].stateName, "75%")
    }

    func testLidarr() async throws {
        let session = StubProtocol.session()
        StubProtocol.handler = { request, _ in
            guard request.value(forHTTPHeaderField: "X-Api-Key") == "k" else { return (401, "application/json", Data()) }
            return request.url!.path == "/api/v1/artist"
                ? (200, "application/json", Data(#"[{"id":1,"artistName":"Ann","images":[{"coverType":"poster"}]},{"id":2,"artistName":"Bob","images":[{"coverType":"banner"}]}]"#.utf8))
                : (200, "image/jpeg", Data("picture".utf8))
        }
        let lidarr = Lidarr(address: " nas.test:8686/ ", apiKey: "k\n", session: session)
        XCTAssertEqual(lidarr.address, "http://nas.test:8686")
        let artists = try await lidarr.artists()
        XCTAssertEqual(artists.filter(\.hasPicture).map(\.artistName), ["Ann"])
        let picture = try await lidarr.picture(of: artists[0])
        XCTAssertEqual(picture, Data("picture".utf8))
        XCTAssertEqual(StubProtocol.requests.last?.request.url?.absoluteString, "http://nas.test:8686/api/v1/mediacover/artist/1/poster.jpg")
        do {
            _ = try await Lidarr(address: "nas.test", apiKey: "x", session: session).artists()
            XCTFail("Took a wrong key")
        } catch { XCTAssertEqual(error as? SourceError, .authenticationFailed) }
    }

    func testOnlyTheSameArtistWithAPicture() throws {
        let items = try JSONDecoder().decode(WikidataItems.self, from: Data("""
        {"entities":{
          "Q1":{"labels":{"en":{"language":"en","value":"Air Supply"}},"aliases":{},"claims":{"P18":[{"mainsnak":{"datavalue":{"value":"Supply.jpg"}},"rank":"normal"}]}},
          "Q2":{"labels":{"en":{"value":"Air"}},"aliases":[],"claims":[]},
          "Q3":{"labels":[],"aliases":{"fr":[{"value":"AIR"}]},"claims":{"P1":[{"mainsnak":{"datavalue":{"value":{"id":"Q5"}}}}],
            "P18":[{"mainsnak":{"datavalue":{"value":"Old.jpg"}},"rank":"normal"},{"mainsnak":{"datavalue":{"value":"New.jpg"}},"rank":"preferred"}]}}}}
        """.utf8))
        let order = ["Q1", "Q2", "Q3"]
        XCTAssertEqual(items.photo(of: "Air", order: order), "New.jpg")
        XCTAssertEqual(items.photo(of: "air supply", order: order), "Supply.jpg")
        XCTAssertNil(items.photo(of: "Airbourne", order: order))
        XCTAssertFalse(AlbumMatch.isRealArtist("Various Artists"))
    }

    func testCredit() throws {
        let file = try JSONDecoder().decode(CommonsFile.self, from: Data("""
        {"query":{"pages":[{"imageinfo":[{"thumburl":"https://x.org/960px-A.jpg","url":"https://x.org/A.jpg",
          "descriptionurl":"https://x.org/File:A.jpg","extmetadata":{"LicenseShortName":{"value":"CC BY 2.0"},
          "Artist":{"value":"<a href=\\"//x.org\\">Ann &amp; Bob</a>\\n"}}}]}]}}
        """.utf8))
        let (url, credit) = try XCTUnwrap(file.photo)
        XCTAssertEqual(url.absoluteString, "https://x.org/960px-A.jpg")
        XCTAssertEqual(credit, PhotoCredit(author: "Ann & Bob", license: "CC BY 2.0", page: URL(string: "https://x.org/File:A.jpg")!))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        credit.store(forKey: "k", in: defaults)
        XCTAssertEqual(PhotoCredit.stored(forKey: "k", in: defaults), credit)
    }

    func testPicturesBecomeSquare() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        for size in [CGSize(width: 300, height: 100), CGSize(width: 100, height: 300)] {
            let wide = UIGraphicsImageRenderer(size: size, format: format).pngData { _ in }
            let square = try XCTUnwrap(WikimediaPhotos.square(wide).flatMap(UIImage.init(data:)))
            XCTAssertEqual(square.size, CGSize(width: 100, height: 100))
        }
    }
}
