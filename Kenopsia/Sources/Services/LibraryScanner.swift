import Foundation
import AVFoundation

// MARK: - LibraryScanner
/// Scans local and cached sources to build the Track catalogue.
/// Results are written to LibraryStore, not returned directly.
actor LibraryScanner {
    // MARK: - State
    private(set) var isScanning = false
    private(set) var progress: ScanProgress = .idle
    /// False when part of the folder couldn't be listed, so missing songs may still exist.
    private(set) var sawEverything = true
    /// How many files the last scan had to open.
    private(set) var filesRead = 0

    // MARK: - Dependencies
    private let metadataReader: MetadataReader
    private let artworkCache: ArtworkCache
    private let store: LibraryStore

    init(
        metadataReader: MetadataReader = MetadataReader(),
        artworkCache: ArtworkCache = .shared,
        store: LibraryStore
    ) {
        self.metadataReader = metadataReader
        self.artworkCache = artworkCache
        self.store = store
    }

    // MARK: - Public API
    /// Scan all tracks for a given source. Incremental: skips files already in store
    /// whose modification date has not changed.
    @discardableResult
    func scan(source: MusicSource, urls: [URL]) async -> [Track] {
        guard !isScanning else { return [] }
        isScanning = true
        sawEverything = true
        filesRead = 0

        // Recursively expand any folder URLs to individual audio file URLs
        var fileURLs: [(file: URL, root: URL)] = []
        for url in urls {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue {
                let enumerator = FileManager.default.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    // Hidden entries are filtered below: ".Song.mp3.icloud" stands for an
                    // iCloud Drive file that hasn't been downloaded yet.
                    options: [],
                    errorHandler: { failedURL, error in
                        // Permission failures and unreachable network paths surface here.
                        // Log and continue so a single bad subtree does not abort the scan.
                        print("LibraryScanner: enumeration error at \(failedURL.path): \(error.localizedDescription)")
                        self.sawEverything = false
                        return true
                    }
                )
                while let entry = enumerator?.nextObject() as? URL {
                    guard let fileURL = CloudFileDownloader.realFileURL(for: entry) else {
                        enumerator?.skipDescendants()
                        continue
                    }
                    if AudioFormat(fileExtension: fileURL.pathExtension) != nil {
                        fileURLs.append((fileURL, url))
                    }
                }
            } else if AudioFormat(fileExtension: url.pathExtension) != nil {
                fileURLs.append((url, url.deletingLastPathComponent()))
            }
        }

        // Files that look the same as last time keep their library entry; only new and
        // changed files are opened.
        var index = ScanIndex.load(for: source.id)
        let known = await store.localTracks(from: source.id)
        var allTracks: [Track] = []
        var newTracks: [Track] = []
        var toRead: [(file: URL, root: URL, path: String, stamp: ScanIndex.Stamp?)] = []
        for entry in fileURLs {
            let path = entry.file.resolvingSymlinksInPath().path
            let stamp = CloudFileDownloader.needsDownload(entry.file) ? nil : ScanIndex.stamp(of: entry.file)
            if let stamp, index.stamps[path] == stamp, var track = known[path], track.durationSeconds > 0 {
                // A cover may have been put in the folder since.
                if track.artworkCacheKey == nil, let key = resolveArtwork(for: entry.file, embeddedData: nil) {
                    track.artworkCacheKey = key
                    newTracks.append(track)
                }
                allTracks.append(track)
            } else {
                toRead.append((entry.file, entry.root, path, stamp))
            }
        }

        progress = .scanning(scanned: allTracks.count, total: fileURLs.count)
        let listedPaths = Set(allTracks.map(\.uri.stableKey) + toRead.map { TrackURI.localFile(path: $0.path).stableKey })
        await withTaskGroup(of: (Int, Track?).self) { group in
            var next = 0
            func startOne() {
                guard next < toRead.count, !Task.isCancelled else { return }
                let i = next
                let entry = toRead[i]
                next += 1
                group.addTask { (i, await self.readTrack(url: entry.file, root: entry.root, sourceID: source.id)) }
            }
            // A few at a time: most of the wait is for the disk.
            for _ in 0..<4 { startOne() }
            for await (i, track) in group {
                if let track {
                    newTracks.append(track)
                    allTracks.append(track)
                    index.stamps[toRead[i].path] = toRead[i].stamp
                }
                filesRead += 1
                progress = .scanning(scanned: allTracks.count, total: fileURLs.count)
                startOne()
            }
        }

        if !newTracks.isEmpty {
            await store.merge(tracks: newTracks, from: source.id,
                              stillPresent: urls.count == 1 && sawEverything && !Task.isCancelled ? listedPaths : nil)
        }
        index.save(for: source.id)

        // For tracks with no embedded/folder art, kick off online fetches in the background.
        // Group by album so we only fire one request per album, not one per track.
        let needsFetch = newTracks.filter { $0.artworkCacheKey == nil }
        if !needsFetch.isEmpty {
            Task.detached(priority: .utility) {
                var seenAlbums = Set<String>()
                for track in needsFetch {
                    let albumKey = "\(track.albumArtist.isEmpty ? track.artist : track.albumArtist)//\(track.album)"
                    guard !seenAlbums.contains(albumKey) else { continue }
                    seenAlbums.insert(albumKey)
                    await ArtworkFetchService.shared.fetchIfNeeded(for: track)
                }
            }
        }

        progress = .idle
        isScanning = false
        return allTracks
    }

    // MARK: - Private
    private func readTrack(url: URL, root: URL, sourceID: MusicSourceID) async -> Track? {
        guard let format = AudioFormat(fileExtension: url.pathExtension) else { return nil }
        // Reading the tags of a file that is still in the cloud would download all of it,
        // so a scan could pull down the whole music collection. List it by its folder
        // names for now; the real tags are read once it has been played.
        if CloudFileDownloader.needsDownload(url) {
            let guess = PathMetadata(url: url, root: root)
            return Track(
                title: guess.title, artist: guess.artist, albumArtist: guess.artist,
                album: guess.album, trackNumber: guess.trackNumber,
                source: sourceID, uri: .localFile(path: url.resolvingSymlinksInPath().path),
                format: format, durationSeconds: 0
            )
        }
        let meta = await metadataReader.read(url: url)
        let attrs = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])

        // Resolve artwork: prefer embedded tag art, fall back to folder art.
        let artworkCacheKey = resolveArtwork(for: url, embeddedData: meta.artworkData, album: meta.album ?? "")

        return Track(
            title:         meta.title ?? url.deletingPathExtension().lastPathComponent,
            artist:        meta.artist ?? "",
            albumArtist:   meta.albumArtist ?? meta.artist ?? "",
            album:         meta.album ?? "",
            genre:         meta.genre ?? "",
            moreGenres:    Array(meta.genres.dropFirst()),
            year:          meta.year,
            trackNumber:   meta.trackNumber,
            discNumber:    meta.discNumber,
            composer:      meta.composer ?? "",
            comment:       meta.comment ?? "",
            source:        sourceID,
            uri:           .localFile(path: url.resolvingSymlinksInPath().path),
            format:        format,
            durationSeconds: meta.duration ?? 0,
            fileSizeBytes:   attrs?.fileSize,
            bitrateBps:      meta.bitrateBps,
            sampleRateHz:    meta.sampleRateHz,
            bitDepth:        meta.bitDepth,
            channelCount:    meta.channelCount,
            artworkCacheKey: artworkCacheKey,
            replayGainTrack: meta.replayGainTrack,
            replayGainAlbum: meta.replayGainAlbum,
            isExplicit: meta.isExplicit,
            bpm: meta.bpm
        )
    }

    // MARK: - Artwork resolution
    /// Priority order:
    ///   1. Embedded tag artwork
    ///   2. cover.jpg / cover.png / folder.jpg / folder.png / front.jpg / front.png / AlbumArt.jpg
    ///      in the same directory
    ///   3. Returns nil (will be filled in later by ArtworkFetchService)
    private func resolveArtwork(for trackURL: URL, embeddedData: Data?, album: String = "") -> String? {
        let folder = trackURL.deletingLastPathComponent()

        // Use full base64 (no truncation) — iOS paths share a long common prefix
        // (/private/var/mobile/Containers/…) so truncating to 40 chars makes every
        // album path produce the same key.
        let folderKey = folder.path.data(using: .utf8)
            .map { Data($0).base64EncodedString() }
            ?? UUID().uuidString

        // 1. Embedded art: key on folder + album so each album is distinct even in a flat folder.
        if let data = embeddedData, !data.isEmpty {
            let combined = folder.path + ":" + album
            let embeddedKey = combined.data(using: .utf8)
                .map { Data($0).base64EncodedString() }
                ?? UUID().uuidString
            if !artworkCache.hasArtwork(forKey: embeddedKey) {
                artworkCache.store(imageData: data, forKey: embeddedKey)
            }
            return embeddedKey
        }

        // 2. Already cached from a sibling track in the same folder (folder art)
        if artworkCache.hasArtwork(forKey: folderKey) {
            return folderKey
        }

        // 3. Folder art candidates
        let candidates = [
            "cover.jpg", "cover.png",
            "folder.jpg", "folder.png",
            "front.jpg",  "front.png",
            "AlbumArt.jpg", "albumart.jpg"
        ]
        for name in candidates {
            let url = folder.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url) {
                artworkCache.store(imageData: data, forKey: folderKey)
                return folderKey
            }
        }

        return nil  // ArtworkFetchService will populate this later
    }
}

// MARK: - ScanProgress
enum ScanProgress {
    case idle
    case scanning(scanned: Int, total: Int)

    var fractionCompleted: Double {
        switch self {
        case .idle: return 0
        case .scanning(let s, let t): return t > 0 ? Double(s) / Double(t) : 0
        }
    }
}

// MARK: - MetadataReader
/// Reads ID3, Vorbis, and APE tags from a file using AVFoundation.
/// For formats AVFoundation can't parse (APE, WavPack), a fallback stub is used —
/// a future release can link a native tag library.
struct MetadataReader {
    struct Metadata {
        var title: String?
        var artist: String?
        var albumArtist: String?
        var album: String?
        var genres: [String] = []
        var genre: String? { genres.first }
        var year: Int?
        var trackNumber: Int?
        var discNumber: Int?
        var composer: String?
        var comment: String?
        var duration: Double?
        var bitrateBps: Int?
        var sampleRateHz: Int?
        var bitDepth: Int?
        var channelCount: Int?
        var replayGainTrack: Float?
        var replayGainAlbum: Float?
        var artworkData: Data?
        var bpm: Double?
        var isExplicit: Bool = false
    }

    func read(url: URL) async -> Metadata {
        let asset = AVURLAsset(url: url)
        var meta = Metadata()

        // Duration
        let duration = try? await asset.load(.duration)
        meta.duration = duration.map { CMTimeGetSeconds($0) }

        // Collect all metadata from all keyspaces (common, iTunes, ID3)
        let allItems = (try? await asset.load(.metadata)) ?? []

        for item in allItems {
            guard let value = try? await item.load(.value) else { continue }
            // Check common key first
            if let key = item.commonKey {
                // Whether the common key was actually consumed. Items carrying a
                // common key we ignore must still fall through to the keyspace
                // switch below: ID3 TCON (genre) arrives as .commonKeyType, so
                // continuing unconditionally made the "TCON" branch dead code and
                // no track ever got a genre.
                var handled = true
                switch key {
                case .commonKeyTitle:      meta.title       = value as? String
                case .commonKeyArtist:     meta.artist      = value as? String
                case .commonKeyAlbumName:  meta.album       = value as? String
                // Note: .commonKeyType is the media *type* (Movie, Music…), not genre.
                // Genre is mapped explicitly from TCON / ©gen below.
                case .commonKeyArtwork:
                    // Artwork can be returned as Data, NSData, or sometimes a dictionary.
                    // Use dataValue for a reliable binary extraction.
                    if let data = value as? Data, !data.isEmpty {
                        meta.artworkData = data
                    } else if let data = try? await item.load(.dataValue), !data.isEmpty {
                        meta.artworkData = data
                    }
                default: handled = false
                }
                if handled { continue }
            }
            // Fall through to keySpace-specific keys
            // FLAC tags can be written in any case.
            let isFLAC = item.keySpace?.rawValue == "vorb"
            let keyStr = (item.key as? String).map { isFLAC ? $0.uppercased() : $0 } ?? ""
            switch keyStr {
            // ID3 / iTunes album artist
            case "TPE2", "\u{00A9}Art", "aART", "ALBUMARTIST", "ALBUM ARTIST":
                if let s = value as? String, !s.isEmpty { meta.albumArtist = s }
            // Track number (ID3 TRCK or iTunes trkn)
            case "TRCK", "trkn", "TRACKNUMBER":
                if let s = value as? String {
                    meta.trackNumber = Int(s.split(separator: "/").first.map(String.init) ?? s)
                } else if let n = value as? Int { meta.trackNumber = n }
            // Disc number (ID3 TPOS or iTunes disk)
            case "TPOS", "disk", "DISCNUMBER":
                if let s = value as? String {
                    meta.discNumber = Int(s.split(separator: "/").first.map(String.init) ?? s)
                } else if let n = value as? Int { meta.discNumber = n }
            // Composer
            case "TCOM", "\u{00A9}wrt", "COMPOSER":
                if let s = value as? String, !s.isEmpty { meta.composer = s }
            // Comment
            case "COMM", "\u{00A9}cmt", "COMMENT", "DESCRIPTION":
                if let s = value as? String, !s.isEmpty { meta.comment = s }
            // Genre (ID3 TCON or iTunes ©gen — do NOT use commonKeyType which is media type)
            case "TCON", "\u{00A9}gen", "GENRE":
                if let s = value as? String, !s.isEmpty { meta.genres.append(s) }
            // Year
            case "TDRC", "TYER", "\u{00A9}day", "DATE", "YEAR":
                if let s = value as? String { meta.year = Int(s.prefix(4)) }
            // BPM (ID3 TBPM or iTunes tmpo)
            case "TBPM", "tmpo", "BPM":
                if let s = value as? String, let d = Double(s) { meta.bpm = d }
                else if let n = value as? Int { meta.bpm = Double(n) }
            // Explicit flag: iTunes "rtng" atom; 4 = explicit, 2 = clean, 0 = none
            case "rtng":
                if let n = value as? Int { meta.isExplicit = n >= 4 }
                else if let d = value as? Double { meta.isExplicit = d >= 4 }
            // ReplayGain (stored as TXXX in ID3; key includes description prefix)
            case _ where keyStr.contains("REPLAYGAIN_TRACK_GAIN"):
                if let s = value as? String { meta.replayGainTrack = Float(s.replacingOccurrences(of: " dB", with: "")) }
            case _ where keyStr.contains("REPLAYGAIN_ALBUM_GAIN"):
                if let s = value as? String { meta.replayGainAlbum = Float(s.replacingOccurrences(of: " dB", with: "")) }
            default: break
            }
        }

        // Fallback: if albumArtist still empty, use artist
        if meta.albumArtist == nil || meta.albumArtist!.isEmpty {
            meta.albumArtist = meta.artist
        }

        // Format info from audio track descriptors
        let tracks = (try? await asset.load(.tracks)) ?? []
        if let audioTrack = tracks.first(where: { $0.mediaType == .audio }),
           let desc = try? await audioTrack.load(.formatDescriptions).first.map({ $0 as CMFormatDescription }) {
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee
            meta.sampleRateHz = asbd.map { Int($0.mSampleRate) }
            meta.channelCount  = asbd.map { Int($0.mChannelsPerFrame) }
            meta.bitDepth      = asbd.map { $0.mBitsPerChannel > 0 ? Int($0.mBitsPerChannel) : nil } ?? nil
            // Estimated bitrate
            if let bps = try? await audioTrack.load(.estimatedDataRate) {
                meta.bitrateBps = Int(bps)
            }
        }

        return meta
    }
}

// MARK: - AudioFormat file extension init
extension AudioFormat {
    init?(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "flac":                self = .flac
        case "alac", "caf":        self = .alac
        case "wav":                 self = .wav
        case "aif", "aiff":        self = .aiff
        // APE, WavPack, DSD, OGG, Opus, WMA, MPC are not decoded by AVFoundation
        // on iOS. Exclude them so they don't appear in the library and fail silently.
        // case "ape":              self = .ape
        // case "wv":               self = .wavpack
        // case "dsd", "dsf", "dff": self = .dsd
        // case "ogg":              self = .ogg
        // case "opus":             self = .opus
        // case "wma":              self = .wma
        // case "mpc":              self = .mpc
        case "mp3":                 self = .mp3
        case "aac":                 self = .aac
        case "m4a":                 self = .m4a
        case "mp4":                 self = .mp4
        default:                    return nil
        }
    }

    /// Maps a DLNA/HTTP MIME type to an AudioFormat so extensionless resource URLs
    /// (e.g. http://host:8200/MediaItems/123) are not silently dropped.
    init?(mimeType: String) {
        let lower = mimeType.lowercased()
        // Strip any parameters (e.g. "audio/mpeg; charset=utf-8" -> "audio/mpeg")
        let base = lower.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces) ?? lower
        switch base {
        case "audio/mpeg", "audio/mp3":              self = .mp3
        case "audio/flac", "audio/x-flac":           self = .flac
        case "audio/aac", "audio/x-aac":             self = .aac
        case "audio/mp4", "audio/x-m4a", "audio/m4a": self = .m4a
        case "audio/ogg", "audio/vorbis":            self = .ogg
        case "audio/opus":                           self = .opus
        case "audio/wav", "audio/x-wav":             self = .wav
        case "audio/aiff", "audio/x-aiff":          self = .aiff
        case "audio/wma", "audio/x-ms-wma":         self = .wma
        case "audio/musepack", "audio/x-musepack":  self = .mpc
        case "video/mp4":                            self = .mp4   // DLNA sometimes serves M4A as video/mp4
        default:                                     return nil
        }
    }
}
