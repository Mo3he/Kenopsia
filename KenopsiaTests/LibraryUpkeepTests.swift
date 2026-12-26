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
    /// A quiet 220 Hz tone as a 16-bit mono WAV file.
    static func wav(seconds: Int, rate: Int = 44_100) -> Data {
        var data = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = seconds * rate * 2
        data.append(Data("RIFF".utf8)); add(UInt32(36 + bytes)); data.append(Data("WAVEfmt ".utf8))
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(UInt32(rate)); add(UInt32(rate * 2)); add(UInt16(2)); add(UInt16(16))
        data.append(Data("data".utf8)); add(UInt32(bytes))
        for i in 0..<(seconds * rate) { add(Int16(sin(Double(i) * 2 * .pi * 220 / Double(rate)) * 3000)) }
        return data
    }
}
