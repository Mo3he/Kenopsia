import Foundation

// MARK: - Subsonic API response envelope
/// All Subsonic responses are wrapped in a "subsonic-response" container.
struct SubsonicResponse<T: Decodable>: Decodable {
    let subsonicResponse: SubsonicResponseBody

    struct SubsonicResponseBody: Decodable {
        let status: String
        let version: String
        // Payload — present only when status == "ok"
        let albumList2: T? // only present in getAlbumList2
        let album: T?      // only present in getAlbum (song list)
        let error: Failure?

        struct Failure: Decodable { let code: Int }

        enum CodingKeys: String, CodingKey {
            case status, version, albumList2, album, error
        }
    }

    var isOK: Bool { subsonicResponse.status == "ok" }
    /// What was asked for isn't on the server (any more).
    var isNotFound: Bool { subsonicResponse.error?.code == 70 }

    enum CodingKeys: String, CodingKey {
        case subsonicResponse = "subsonic-response"
    }
}

// MARK: - Album list
struct AlbumList2: Decodable {
    let album: [SubsonicAlbum]?
}

struct SubsonicAlbum: Decodable {
    let id: String
    let name: String
    let artist: String?
    let artistId: String?
    let coverArt: String?
    let songCount: Int?
    let year: Int?
    let genre: String?
}

// MARK: - Album detail (song list)
/// OpenSubsonic's getLyricsBySongId.
struct SubsonicLyrics: Decodable {
    struct Body: Decodable { let lyricsList: List? }
    struct List: Decodable { let structuredLyrics: [Lyrics]? }
    struct Lyrics: Decodable { let synced: Bool; let offset: Double?; let line: [Line]? }
    struct Line: Decodable { let start: Double?; let value: String }
    let body: Body
    enum CodingKeys: String, CodingKey { case body = "subsonic-response" }

    /// Lines with their times, or nil if the server has none.
    var timedLines: [LyricsLine]? {
        guard let lyrics = body.lyricsList?.structuredLyrics?.first(where: { $0.synced && $0.line?.isEmpty == false }) else { return nil }
        // Milliseconds. A positive offset shows the words sooner.
        return lyrics.line?.map {
            LyricsLine(id: UUID(), timestampSeconds: max(0, (($0.start ?? 0) - (lyrics.offset ?? 0)) / 1000), text: $0.value)
        }
    }
}

struct AlbumDetail: Decodable {
    let artist: String?
    let song: [SubsonicSong]?
}

struct SubsonicSong: Decodable {
    let id: String
    let title: String
    let album: String?
    let artist: String?
    /// OpenSubsonic servers such as Navidrome give the album's artist here. Older servers
    /// only have it on the album.
    let displayAlbumArtist: String?
    let track: Int?
    let discNumber: Int?
    let year: Int?
    let genre: String?
    /// OpenSubsonic servers list all of them here; `genre` is only the first.
    let genres: [Name]?
    let coverArt: String?
    let duration: Int?      // seconds
    let bitRate: Int?       // kbps
    let suffix: String?     // file extension e.g. "flac"
    let contentType: String?
    let size: Int?
    let samplingRate: Int?
    let bitDepth: Int?
    let channelCount: Int?
    let created: String?
    let explicitStatus: String?
    let replayGain: Gain?

    struct Name: Decodable { let name: String }

    struct Gain: Decodable {
        let trackGain: Float?
        let albumGain: Float?
    }

    /// When the song came to the server, for "Recently Added".
    var createdDate: Date? {
        guard let created else { return nil }
        return try? Date(created, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: created.contains(".")))
    }

    func track(albumArtist: String?, sourceID: MusicSourceID) -> Track {
        func positive(_ number: Int?) -> Int? { number.flatMap { $0 > 0 ? $0 : nil } }
        let names = [displayAlbumArtist, albumArtist, artist]
        let first = genre ?? genres?.first?.name ?? ""
        return Track(
            title: title,
            artist: artist ?? "",
            albumArtist: names.lazy.compactMap { $0 }.first { !$0.isEmpty } ?? "",
            album: album ?? "",
            genre: first,
            moreGenres: genres?.map(\.name).filter { $0 != first },
            year: year,
            trackNumber: track,
            discNumber: discNumber,
            source: sourceID,
            uri: .subsonicID(serverID: sourceID.rawValue, trackID: id),
            format: AudioFormat(fileExtension: suffix ?? "") ?? .mp3,
            durationSeconds: Double(duration ?? 0),
            fileSizeBytes: positive(size),
            bitrateBps: positive(bitRate).map { $0 * 1000 },
            sampleRateHz: positive(samplingRate),
            bitDepth: positive(bitDepth),
            channelCount: positive(channelCount),
            artworkCacheKey: coverArt.map { "subsonic_\(sourceID.rawValue)_\($0)" },
            replayGainTrack: replayGain?.trackGain,
            replayGainAlbum: replayGain?.albumGain,
            dateAdded: createdDate ?? .now,
            isExplicit: explicitStatus == "explicit"
        )
    }
}
