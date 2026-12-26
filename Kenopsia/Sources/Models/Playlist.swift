import Foundation

// MARK: - Playlist
/// A user-created or smart playlist.
struct Playlist: Identifiable, Codable {
    let id: UUID
    var name: String
    var kind: PlaylistKind
    var dateCreated: Date
    var dateModified: Date

    // For .manual playlists
    var trackIDs: [UUID]

    // For .smart playlists
    var rules: [SmartPlaylistRule]
    var ruleOperator: SmartPlaylistOperator   // match ALL or ANY rules
    var limit: SmartPlaylistLimit?

    /// Set when the playlist is also on a music server and kept the same there.
    var server: ServerPlaylistLink?

    /// Someone else's playlist on the server: it can be played but not changed.
    var isReadOnly: Bool { server?.isReadOnly == true }

    init(id: UUID = UUID(), name: String, kind: PlaylistKind = .manual) {
        self.id = id
        self.name = name
        self.kind = kind
        self.dateCreated = .now
        self.dateModified = .now
        self.trackIDs = []
        self.rules = []
        self.ruleOperator = .all
        self.limit = nil
    }
}

// MARK: - ServerPlaylistLink
/// Where a playlist lives on a server, and what both sides had when they last matched.
struct ServerPlaylistLink: Codable, Equatable {
    var sourceID: UUID
    /// Empty until the server has it.
    var playlistID: String
    var name: String
    var songIDs: [String]
    var changed: String?
    /// Songs on the server that aren't in the library, so the playlist is shorter here.
    var missing = 0
    var isReadOnly = false
}

enum PlaylistKind: String, Codable {
    case manual
    case smart
}

// MARK: - Smart Playlist
struct SmartPlaylistRule: Identifiable, Codable {
    let id: UUID
    var field: SmartPlaylistField
    var condition: SmartPlaylistCondition
    var value: String    // always stored as String, parsed per field type

    init(id: UUID = UUID(), field: SmartPlaylistField, condition: SmartPlaylistCondition, value: String) {
        self.id = id
        self.field = field
        self.condition = condition
        self.value = value
    }
}

enum SmartPlaylistField: String, Codable, CaseIterable {
    case title, artist, album, genre, year, format
    case playCount, lastPlayed, dateAdded
    case rating, isFavourited, isExplicit
    case durationSeconds, isLossless
    case bitrateBps, sampleRateHz, bpm
    case acoustID
}

enum SmartPlaylistCondition: String, Codable, CaseIterable {
    // String
    case contains, doesNotContain, is_, isNot, startsWith, endsWith
    // Numeric / date
    case isGreaterThan, isLessThan, isInTheLast, isNotInTheLast
    // Boolean
    case isTrue, isFalse
}

enum SmartPlaylistOperator: String, Codable {
    case all, any
}

struct SmartPlaylistLimit: Codable {
    var count: Int
    var sortBy: SmartPlaylistSortField

    enum SmartPlaylistSortField: String, Codable {
        case random, mostPlayed, leastPlayed, recentlyAdded, recentlyPlayed, title
    }
}
