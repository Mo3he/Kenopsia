import XCTest
@testable import Kenopsia

@MainActor
final class WatchLibraryTests: XCTestCase {
    private let source = MusicSourceID()
    private let store = LibraryStore.shared

    override func setUp() async throws {
        await MainActor.run {
            // Left behind when an earlier run was cut short.
            store.tracks.values.filter { $0.albumArtist == "Watch Band" }.forEach { store.delete(trackID: $0.id) }
            store.merge(tracks: (1...60).map { n in
                Track(title: String(format: "Watch Song %02d", n), artist: "Watch Band", albumArtist: "Watch Band",
                      album: n <= 55 ? "Watch Album" : "Watch Extras", trackNumber: n, source: source,
                      uri: .localFile(path: "/watch/\(n).mp3"), format: .mp3, durationSeconds: 1)
            }, from: source)
        }
    }

    override func tearDown() async throws {
        await MainActor.run { store.removeTracks(from: source) }
    }

    func testListsArriveInPages() {
        let library = WatchLibrary(store: store, queue: Queue())
        let list = WatchList.album(Album.id(artist: "Watch Band", title: "Watch Album"))
        let first = library.page(of: list, from: 0), second = library.page(of: list, from: 50)
        XCTAssertEqual(first.items.count, 50)
        XCTAssertEqual(first.total, 55)
        XCTAssertEqual(second.items.map(\.title), (51...55).map { "Watch Song \($0)" })
        XCTAssertTrue(library.page(of: list, from: 500).items.isEmpty)
    }

    func testSearchPutsAlbumsBeforeSongs() {
        let library = WatchLibrary(store: store, queue: Queue())
        let page = library.page(of: .search("watch extras"), from: 0)
        XCTAssertEqual(page.items.first?.opens, .album(Album.id(artist: "Watch Band", title: "Watch Extras")))
        XCTAssertEqual(page.items.filter { $0.opens == nil }.count, 5)
        XCTAssertTrue(library.page(of: .search("  "), from: 0).items.isEmpty)
    }

    func testPlayingASongKeepsItsListAsTheQueue() throws {
        let library = WatchLibrary(store: store, queue: Queue())
        let list = WatchList.album(Album.id(artist: "Watch Band", title: "Watch Album"))
        let song = library.page(of: list, from: 0).items[9]
        let queue = try XCTUnwrap(library.queue(for: WatchPlayRequest(list: list, songID: song.id)))
        XCTAssertEqual(queue.songs.count, 55)
        XCTAssertEqual(queue.songs[queue.start].title, "Watch Song 10")
        XCTAssertNil(library.queue(for: WatchPlayRequest(list: .album("nope"))))
    }

    func testUpNextFollowsShuffleAndPointsBackIntoTheQueue() {
        let queue = Queue()
        queue.replace(with: library(store).songs(in: .album(Album.id(artist: "Watch Band", title: "Watch Extras"))), startAt: 1)
        XCTAssertEqual(library(store, queue).page(of: .upNext, from: 0).items.map(\.id), ["2", "3", "4"])
        queue.toggleShuffle()
        let shuffled = library(store, queue).page(of: .upNext, from: 0).items
        XCTAssertEqual(Set(shuffled.map(\.id)), ["0", "2", "3", "4"])
        XCTAssertEqual(shuffled.first?.id, queue.skipIndex.map(String.init))
    }

    func testSmartPlaylistWorksOutItsSongs() {
        var playlist = Playlist(name: "Watch Smart", kind: .smart)
        playlist.rules = [SmartPlaylistRule(field: .album, condition: .is_, value: "Watch Extras")]
        XCTAssertEqual(playlist.songs(in: store.tracks).count, 5)
    }

    func testAFullPageFitsInOneMessage() throws {
        let long = String(repeating: "é", count: 120)
        let page = WatchPage(items: (0..<WatchLink.pageSize).map {
            WatchItem(id: "album:\(long)\($0)", title: long, subtitle: long, opens: .album("\(long)//\(long)"))
        }, total: 5000)
        XCTAssertLessThan(try JSONEncoder().encode(page).count, 65_000)
    }

    private func library(_ store: LibraryStore, _ queue: Queue = Queue()) -> WatchLibrary {
        WatchLibrary(store: store, queue: queue)
    }
}
