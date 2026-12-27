import Foundation

/// The core model for a single audio track, regardless of source.
/// All source adapters produce `Track` values that the player consumes uniformly.
struct Track: Identifiable, Hashable, Codable {
    let id: UUID

    // MARK: - Core metadata
    var title: String
    var artist: String
    var albumArtist: String
    var album: String
    /// Changing it by hand replaces everything the song was tagged with.
    var genre: String { didSet { if genre != oldValue { moreGenres = nil } } }
    /// Every other genre the song is tagged with. Nil in libraries saved before 1.3 (15).
    var moreGenres: [String]?
    var year: Int?
    var trackNumber: Int?
    var discNumber: Int?
    var composer: String
    var comment: String

    // MARK: - File / stream info
    var source: MusicSourceID   // which source this track comes from
    var uri: TrackURI           // opaque location (file path, stream URL, subsonic ID, etc.)
    var format: AudioFormat
    var durationSeconds: Double
    var fileSizeBytes: Int?
    var bitrateBps: Int?
    var sampleRateHz: Int?
    var bitDepth: Int?
    var channelCount: Int?
    var isLossless: Bool { format.isLossless }

    // MARK: - Artwork
    var artworkCacheKey: String?    // keyed into ArtworkCache; nil = not yet resolved

    // MARK: - ReplayGain
    var replayGainTrack: Float?     // dB, e.g. -3.2
    var replayGainAlbum: Float?

    // MARK: - Stats
    var playCount: Int
    var lastPlayedAt: Date?
    var dateAdded: Date

    // MARK: - Smart playlist helpers
    var isFavourited: Bool
    var isExplicit: Bool
    var bpm: Double?
    var acoustID: String?           // AcoustID fingerprint match
    /// Star rating 0-5. 0 = unrated.
    var rating: Int

    init(
        id: UUID = UUID(),
        title: String,
        artist: String = "",
        albumArtist: String = "",
        album: String = "",
        genre: String = "",
        moreGenres: [String]? = nil,
        year: Int? = nil,
        trackNumber: Int? = nil,
        discNumber: Int? = nil,
        composer: String = "",
        comment: String = "",
        source: MusicSourceID,
        uri: TrackURI,
        format: AudioFormat,
        durationSeconds: Double,
        fileSizeBytes: Int? = nil,
        bitrateBps: Int? = nil,
        sampleRateHz: Int? = nil,
        bitDepth: Int? = nil,
        channelCount: Int? = nil,
        artworkCacheKey: String? = nil,
        replayGainTrack: Float? = nil,
        replayGainAlbum: Float? = nil,
        playCount: Int = 0,
        lastPlayedAt: Date? = nil,
        dateAdded: Date = .now,
        isFavourited: Bool = false,
        isExplicit: Bool = false,
        bpm: Double? = nil,
        acoustID: String? = nil,
        rating: Int = 0
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.albumArtist = albumArtist
        self.album = album
        self.genre = genre
        self.moreGenres = moreGenres
        self.year = year
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.composer = composer
        self.comment = comment
        self.source = source
        self.uri = uri
        self.format = format
        self.durationSeconds = durationSeconds
        self.fileSizeBytes = fileSizeBytes
        self.bitrateBps = bitrateBps
        self.sampleRateHz = sampleRateHz
        self.bitDepth = bitDepth
        self.channelCount = channelCount
        self.artworkCacheKey = artworkCacheKey
        self.replayGainTrack = replayGainTrack
        self.replayGainAlbum = replayGainAlbum
        self.playCount = playCount
        self.lastPlayedAt = lastPlayedAt
        self.dateAdded = dateAdded
        self.isFavourited = isFavourited
        self.isExplicit = isExplicit
        self.bpm = bpm
        self.acoustID = acoustID
        self.rating = rating
    }
}

extension Track {
    /// Fills in what a file's own tags say, keeping the current value where a tag is missing.
    mutating func apply(_ meta: MetadataReader.Metadata) {
        func text(_ new: String?, _ old: String) -> String { new.flatMap { $0.isEmpty ? nil : $0 } ?? old }
        title       = text(meta.title, title)
        artist      = text(meta.artist, artist)
        albumArtist = text(meta.albumArtist, text(meta.artist, albumArtist))
        album       = text(meta.album, album)
        if let first = meta.genres.first {
            genre = first
            moreGenres = Array(meta.genres.dropFirst())
        }
        composer    = text(meta.composer, composer)
        comment     = text(meta.comment, comment)
        year            = meta.year ?? year
        trackNumber     = meta.trackNumber ?? trackNumber
        discNumber      = meta.discNumber ?? discNumber
        if let seconds = meta.duration, seconds.isFinite, seconds > 0 { durationSeconds = seconds }
        bitrateBps      = meta.bitrateBps ?? bitrateBps
        sampleRateHz    = meta.sampleRateHz ?? sampleRateHz
        bitDepth        = meta.bitDepth ?? bitDepth
        channelCount    = meta.channelCount ?? channelCount
        replayGainTrack = meta.replayGainTrack ?? replayGainTrack
        replayGainAlbum = meta.replayGainAlbum ?? replayGainAlbum
        bpm             = meta.bpm ?? bpm
        isExplicit      = isExplicit || meta.isExplicit
    }
}

// MARK: - TrackURI
/// Opaque location of a track. Each source type uses a different backing value.
enum TrackURI: Hashable, Codable {
    case localFile(path: String)
    case remoteURL(url: URL)
    case subsonicID(serverID: UUID, trackID: String)
    case dlnaURL(url: URL)
    case webRadio(streamURL: URL)
    case cloudFile(provider: CloudProvider, fileID: String)
    /// A track from the user's Apple Music library or the Apple Music catalogue,
    /// identified by its MusicItemID (a stable string from MusicKit).
    case appleMusicID(id: String)

    /// A stable string key that uniquely identifies the track's location,
    /// used for deduplication across rescans.
    var stableKey: String {
        switch self {
        case .localFile(let path):
            // Resolve symlinks so /var/... and /private/var/... (same on iOS/macOS)
            // always produce the same key, preventing duplicates across rescans.
            let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return "local:\(canonical)"
        case .remoteURL(let url):                      return "remote:\(url.absoluteString)"
        case .subsonicID(let sid, let tid):            return "subsonic:\(sid):\(tid)"
        case .dlnaURL(let url):                        return "dlna:\(url.absoluteString)"
        case .webRadio(let url):                       return "radio:\(url.absoluteString)"
        case .cloudFile(let provider, let fileID):     return "cloud:\(provider.rawValue):\(fileID)"
        case .appleMusicID(let id):                    return "applemusic:\(id)"
        }
    }
}

extension TrackURI {
    /// Last two folders and the file name of a local file, to recognise it after a move.
    var localPathTail: String? {
        guard case .localFile(let path) = self else { return nil }
        return path.split(separator: "/").suffix(3).joined(separator: "/")
    }
}

// MARK: - AudioFormat
enum AudioFormat: String, Codable, CaseIterable {
    // Lossless
    case flac, alac, dsd, wav, aiff, ape, wavpack
    // Lossy
    case mp3, aac, m4a, ogg, opus, wma, mpc, mp4

    var isLossless: Bool {
        switch self {
        case .flac, .alac, .dsd, .wav, .aiff, .ape, .wavpack: true
        case .mp3, .aac, .m4a, .ogg, .opus, .wma, .mpc, .mp4: false
        }
    }

    var displayName: String { rawValue.uppercased() }

    /// Common file extension for this format (used when creating temp files).
    var fileExtension: String {
        switch self {
        case .alac: "m4a"
        case .aiff: "aiff"
        case .wavpack: "wv"
        default: rawValue
        }
    }

    /// MIME type for use in HTTP Content-Type headers (e.g. when serving to Chromecast).
    var mimeType: String {
        switch self {
        case .mp3:     "audio/mpeg"
        case .aac:     "audio/aac"
        case .m4a:     "audio/mp4"
        case .alac:    "audio/mp4"
        case .flac:    "audio/flac"
        case .wav:     "audio/wav"
        case .aiff:    "audio/aiff"
        case .ogg:     "audio/ogg"
        case .opus:    "audio/opus"
        case .wma:     "audio/x-ms-wma"
        case .mpc:     "audio/musepack"
        case .ape:     "audio/ape"
        case .wavpack: "audio/x-wavpack"
        case .dsd:     "audio/dsd"
        case .mp4:     "video/mp4"
        }
    }
}

// MARK: - CloudProvider
enum CloudProvider: String, Codable {
    case iCloud, backblaze

    var displayName: String {
        switch self {
        case .iCloud:    "iCloud Drive"
        case .backblaze: "Backblaze B2"
        }
    }
}
