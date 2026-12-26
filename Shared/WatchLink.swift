import Foundation

// MARK: - WatchLink
/// What the iPhone and the Watch app say to each other. Compiled into both.
///
/// The phone pushes the player's state. The Watch sends commands, and asks for lists from
/// the library one page at a time (a message can hold about 65 KB).
enum WatchLink {
    static let pageSize = 50

    enum Command: String {
        case togglePlayPause, next, previous, toggleFavourite, toggleShuffle, cycleRepeat
        case jump   // "index": place in the queue
        case play   // "request": WatchPlayRequest
        case browse // "list": WatchList, "offset"; answered with "page": WatchPage
        case state  // answered with the player's state
    }
}

/// A list the Watch can show.
enum WatchList: Codable, Hashable {
    case upNext
    case allSongs, favourites, recentlyPlayed, recentlyAdded
    case playlists, albums, artists
    case playlist(String), album(String), artist(String)
    case search(String)
}

/// One row. A row without `opens` is a song.
struct WatchItem: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    var subtitle: String?
    var opens: WatchList?
}

struct WatchPage: Codable, Equatable {
    var items: [WatchItem]
    /// Everything in the list, not just this page.
    var total: Int
}

struct WatchPlayRequest: Codable {
    let list: WatchList
    /// Start with this song; nil starts at the top.
    var songID: String?
    var shuffle = false
}
