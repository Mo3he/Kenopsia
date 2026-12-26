import Foundation

/// An album assembled from the library — derived from tracks, never stored independently.
struct Album: Identifiable, Hashable {
    let id: String   // stable across rescans

    /// Capitals don't matter: "Kings Of Leon" and "Kings of Leon" are the same artist.
    static func id(artist: String, title: String) -> String { "\(artist)//\(title)".lowercased() }

    var title: String
    var artist: String      // album artist
    var year: Int?
    var genre: String
    var trackIDs: [UUID]    // ordered by disc + track number
    var artworkCacheKey: String?

    var trackCount: Int { trackIDs.count }
}

/// An artist assembled from the library — derived, never stored independently.
struct Artist: Identifiable, Hashable {
    let id: String           // normalised artist name
    var name: String
    var albumIDs: [String]
    var artworkCacheKey: String?   // artist banner (MusicBrainz / Last.fm)

    /// Files without tags have no artist.
    var displayName: String { name.isEmpty ? "Unknown Artist" : name }
}

extension String {
    /// A colour that belongs to this text and stays the same between launches, 0 to 1.
    var stableHue: Double { Double(utf8.reduce(UInt32(5381)) { $0 &* 33 &+ UInt32($1) } % 100) / 100 }
}
