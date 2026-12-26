import Foundation

// MARK: - OfflineCacheService
/// Downloads and pins remote tracks for offline listening.
/// When a source has `isPinnedOffline = true`, all its tracks are cached locally.
/// Cached files live in the App Group container under OfflineCache/<sourceID>/<trackID>.<ext>
actor OfflineCacheService {
    static let shared = OfflineCacheService()

    private let cacheRoot: URL

    private(set) var cachedTrackIDs: Set<UUID> = []

    private init() {
        let container = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: "group.net.mohome.kenopsia")
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        cacheRoot = container.appendingPathComponent("OfflineCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        self.cachedTrackIDs = Self.loadCachedIDsFrom(
            cacheRoot: cacheRoot.appendingPathComponent("index.json")
        )
    }

    // MARK: - Public API
    func isCached(_ track: Track) -> Bool { localURL(for: track) != nil }

    func localURL(for track: Track) -> URL? {
        let url = path(for: track)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Download all tracks from a source and cache them.
    /// `resolver` must be the PlaybackService's resolver so adapters are registered.
    func pinSource(_ source: MusicSource, tracks: [Track], resolver: SourceResolver) async {
        for track in tracks {
            guard !isCached(track) else { continue }
            await download(track: track, resolver: resolver)
        }
    }

    /// Remove all cached files for a source.
    func unpinSource(sourceID: MusicSourceID) {
        let dir = cacheRoot.appendingPathComponent(sourceID.rawValue.uuidString)
        try? FileManager.default.removeItem(at: dir)
        // Keep only the IDs that still have a file, whichever source they belong to.
        cachedTrackIDs = Self.trackIDsOnDisk(cacheRoot: cacheRoot)
        persistCachedIDs()
    }

    func delete(track: Track) {
        let url = path(for: track)
        try? FileManager.default.removeItem(at: url)
        cachedTrackIDs.remove(track.id)
        persistCachedIDs()
    }

    // MARK: - Download
    private func download(track: Track, resolver: SourceResolver) async {
        do {
            // A file already on the device needs no copy. For an iCloud Drive file,
            // asking for its URL is what downloads it.
            let remoteURL = try await resolver.localURL(for: track, original: true)
            if remoteURL.isFileURL { return }
            // Radio never ends, so it can't be saved.
            if case .webRadio = track.uri { return }

            let dest = path(for: track)
            try? FileManager.default.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            // The source's own session (self-signed certificates), and the same checks as
            // playback, so an error page is never kept as a song.
            try await RemoteFileFetcher.download(
                from: remoteURL,
                session: await resolver.downloadSession(for: track),
                to: dest,
                cellular: MobileData.setting == .original
            )
            cachedTrackIDs.insert(track.id)
            persistCachedIDs()
        } catch {
            PLog.service.warning("offline: couldn't save '\(track.title, privacy: .public)': \(error.localizedDescription, privacy: .public)")
            // Skipped for now; retried on the next scan or pin.
        }
    }

    // MARK: - Paths
    private func path(for track: Track) -> URL {
        let ext = track.format.rawValue
        return cacheRoot
            .appendingPathComponent(track.source.rawValue.uuidString)
            .appendingPathComponent(track.id.uuidString)
            .appendingPathExtension(ext)
    }

    // MARK: - Persistence
    nonisolated private static func loadCachedIDsFrom(cacheRoot: URL) -> Set<UUID> {
        guard let data = try? Data(contentsOf: cacheRoot),
              let ids = try? JSONDecoder().decode([UUID].self, from: data) else { return [] }
        return Set(ids)
    }

    /// Track IDs that have a saved file, read from the file names on disk.
    nonisolated static func trackIDsOnDisk(cacheRoot: URL) -> Set<UUID> {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)) ?? []
        return Set(folders.flatMap { folder in
            ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }
        })
    }

    private func persistCachedIDs() {
        let index = cacheRoot.appendingPathComponent("index.json")
        if let data = try? JSONEncoder().encode(Array(cachedTrackIDs)) {
            try? data.write(to: index, options: .atomic)
        }
    }
}
