import Foundation
import Combine
import Darwin

// MARK: - SourceViewModel
/// Manages the list of configured music sources and delegates scanning to LibraryViewModel.
@MainActor
final class SourceViewModel: ObservableObject {
    @Published private(set) var sources: [MusicSource] = []
    @Published var isAddingSource = false
    @Published var wifiTransferActive = false
    @Published private(set) var wifiTransferURL: String?

    // Keeps security-scoped folder URLs alive so AVAudioFile can open files
    // in user-selected local folders throughout the app's lifetime.
    private var localScopeURLs: [MusicSourceID: URL] = [:]
    // Active scan tasks — stored so they can be cancelled by the user.
    private var scanTasks: [MusicSourceID: Task<Void, Never>] = [:]
    // Adapter registration runs on the resolver actor. A scan started straight after
    // adding a source waits for it, or it would report "Adapter not registered".
    private var registrationTasks: [MusicSourceID: Task<Void, Never>] = [:]
    private let resolver: SourceResolver
    private var wifiService: WiFiTransferService?
    private var wifiUploadObserver: NSObjectProtocol?
    private let defaults = UserDefaults(suiteName: "group.net.mohome.kenopsia")

    /// What the last scan of each source is doing or how it ended, for the source list.
    enum ScanStatus: Equatable { case scanning, failed(String) }
    @Published private(set) var scanStatus: [MusicSourceID: ScanStatus] = [:]

    // Weak ref to library for scanning — injected after init to avoid circular dependency
    weak var libraryViewModel: LibraryViewModel?

    init(resolver: SourceResolver = .shared) {
        self.resolver = resolver
        load()
        let center = NotificationCenter.default
        center.publisher(for: .favouriteDidChange)
            .compactMap { ($0.object as? Track)?.source }
            .merge(with: center.publisher(for: .playlistDidChange)
                .compactMap { ($0.object as? Playlist)?.server.map { MusicSourceID($0.sourceID) } })
            .receive(on: RunLoop.main)
            .sink { [weak self] id in self?.syncServer(id, after: 2) }
            .store(in: &cancellables)
    }

    // MARK: - Favourites and playlists on servers
    private var cancellables = Set<AnyCancellable>()
    private var syncTasks: [MusicSourceID: Task<Void, Never>] = [:]
    private var waitingSyncs: [MusicSourceID: Task<Void, Never>] = [:]
    private var lastSync: [MusicSourceID: Date] = [:]

    /// Brings favourites and playlists in line with a server, one round at a time.
    /// Several changes close together go in one round.
    func syncServer(_ sourceID: MusicSourceID, after seconds: Double = 0) {
        guard let source = sources.first(where: { $0.id == sourceID }), source.isEnabled,
              let cfg = source.config.server, cfg.syncsWithServer != false else { return }
        waitingSyncs[sourceID]?.cancel()
        waitingSyncs[sourceID] = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            let previous = syncTasks[sourceID]
            syncTasks[sourceID] = Task {
                await previous?.value
                await registrationTasks[sourceID]?.value
                guard let adapter = await resolver.adapter(for: sourceID) as? any MusicServerAdapter,
                      sources.contains(where: { $0.id == sourceID }) else { return }
                do {
                    try await ServerSync().sync(sourceID: sourceID, server: adapter)
                    lastSync[sourceID] = .now
                } catch {
                    // Nothing is lost: the next round sees the same differences.
                    PLog.service.warning("server sync: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    /// Servers that can hold a playlist made of these songs.
    func servers(for tracks: [Track]) -> [MusicSource] {
        let ids = Set(tracks.map(\.source))
        return sources.filter {
            guard let cfg = $0.config.server else { return false }
            return $0.isEnabled && cfg.syncsWithServer != false && ids.contains($0.id)
        }
    }

    /// The server a new playlist belongs on: the one all its songs come from.
    func homeServer(for tracks: [Track]) -> MusicSource? {
        Set(tracks.map(\.source)).count == 1 ? servers(for: tracks).first : nil
    }

    /// Puts a playlist on a server and keeps the two the same from then on.
    func upload(_ playlist: Playlist, to source: MusicSource) {
        var playlist = playlist
        playlist.server = ServerPlaylistLink(sourceID: source.id.rawValue, playlistID: "", name: playlist.name, songIDs: [])
        LibraryStore.shared.save(playlist: playlist)
    }

    // MARK: - CRUD
    func add(source: MusicSource) {
        sources.append(source)
        registerAdapter(for: source)
        activateSecurityScope(for: source)
        save()
        // Auto-scan immediately if enabled
        if source.isEnabled { scan(source: source) }
    }

    func update(source: MusicSource) {
        guard let idx = sources.firstIndex(where: { $0.id == source.id }) else { return }
        let old = sources[idx]
        var source = source
        // The edit screen works on a copy that may be older than the last scan.
        source.trackCount = old.trackCount
        source.lastScanDate = old.lastScanDate
        sources[idx] = source
        registerAdapter(for: source)
        // If the local/SMB folder bookmark changed, drop the cached security-scoped URL
        // so the next scan resolves the new bookmark instead of reading the old folder.
        if Self.localBookmarkData(for: old) != Self.localBookmarkData(for: source) {
            localScopeURLs.removeValue(forKey: source.id)?.stopAccessingSecurityScopedResource()
            activateSecurityScope(for: source)
        }
        // If the pin was toggled off, evict all cached files for this source.
        if old.isPinnedOffline && !source.isPinnedOffline {
            Task { await OfflineCacheService.shared.unpinSource(sourceID: source.id) }
        }
        // If the pin was just toggled ON, start caching tracks for offline use.
        if !old.isPinnedOffline && source.isPinnedOffline {
            let src = source
            Task { [weak self] in
                guard let self else { return }
                let tracks = Array(LibraryStore.shared.tracks.values.filter { $0.source == src.id })
                if !tracks.isEmpty {
                    await OfflineCacheService.shared.pinSource(src, tracks: tracks, resolver: self.resolver)
                } else {
                    // No tracks yet — trigger a scan which will pin at the end.
                    self.scan(source: src)
                }
            }
        }
        save()
    }

    /// Cancel an in-progress scan for the given source.
    func cancelScan(for sourceID: MusicSourceID) {
        scanTasks[sourceID]?.cancel()
        scanTasks.removeValue(forKey: sourceID)
        scanStatus.removeValue(forKey: sourceID)
    }

    func delete(sourceID: MusicSourceID) {
        cancelScan(for: sourceID)
        if let source = sources.first(where: { $0.id == sourceID }) {
            // Revoke security-scoped access for local sources.
            localScopeURLs.removeValue(forKey: sourceID)?.stopAccessingSecurityScopedResource()
            // Delete Keychain entries so credentials are not orphaned.
            switch source.config {
            case .subsonic(let c), .jellyfin(let c): if !c.keychainKey.isEmpty { KeychainHelper.shared.delete(key: c.keychainKey) }
            case .nas(let c):          if !c.keychainKey.isEmpty { KeychainHelper.shared.delete(key: c.keychainKey) }
            case .cloud(let c):        if !c.keychainKey.isEmpty { KeychainHelper.shared.delete(key: c.keychainKey) }
            case .wifiTransfer(let c): if !c.keychainKey.isEmpty { KeychainHelper.shared.delete(key: c.keychainKey) }
            default: break
            }
            // Evict offline cache.
            Task { await OfflineCacheService.shared.unpinSource(sourceID: sourceID) }
        }
        sources.removeAll { $0.id == sourceID }
        ScanIndex.delete(for: sourceID)
        ServerSync.forget(sourceID)
        UserDefaults.standard.removeObject(forKey: Self.revisionKey(sourceID))
        PlaybackService.shared.removeFromQueue(sourceID: sourceID)
        LibraryStore.shared.removeTracks(from: sourceID)
        save()
    }

    // MARK: - Scanning
    /// Scan a source and populate the library. Calls back with a result summary string.
    func scan(source: MusicSource, completion: ((String) -> Void)? = nil) {
        guard source.isEnabled else {
            completion?("Source is disabled")
            return
        }
        scanStatus[source.id] = .scanning
        // Cancel any existing scan for this source before starting a new one.
        scanTasks[source.id]?.cancel()
        let task = Task {
            // Report the outcome to the caller and to the source list. A scan replaced by a
            // newer one must not touch the newer one's entries.
            var problem: String?
            let completion: (String) -> Void = { text in completion?(text) }
            let fail: (String) -> Void = { text in problem = text; completion(text) }
            defer {
                if !Task.isCancelled {
                    scanTasks.removeValue(forKey: source.id)
                    scanStatus[source.id] = problem.map { .failed($0) }
                }
            }
            await registrationTasks[source.id]?.value
            do {
                let tracks: [Track]
                switch source.config {
                case .local(let cfg):
                    guard let bookmark = cfg.bookmarkData else {
                        fail("No folder selected. Tap Choose Folder first.")
                        return
                    }
                    var stale = false
                    let url = try URL(
                        resolvingBookmarkData: bookmark,
                        options: .withoutUI,
                        relativeTo: nil,
                        bookmarkDataIsStale: &stale
                    )
                    if stale { self.refreshLocalBookmark(for: source.id, resolvedURL: url) }
                    if localScopeURLs[source.id] == nil {
                        _ = url.startAccessingSecurityScopedResource()
                        localScopeURLs[source.id] = url
                    }
                    let scopeURL = localScopeURLs[source.id] ?? url
                    let rootReachable = FileManager.default.fileExists(atPath: scopeURL.path)
                    let scanner = LibraryScanner(store: LibraryStore.shared)
                    tracks = await scanner.scan(source: source, urls: [scopeURL])
                    let complete = await scanner.sawEverything
                    // LibraryScanner.scan() calls store.merge() internally before returning.
                    // If the source was deleted while the scan was running, undo that merge now.
                    if !self.sources.contains(where: { $0.id == source.id }) {
                        LibraryStore.shared.removeTracks(from: source.id)
                        return
                    }
                    // A cancelled scan only saw some of the files; don't remove the rest.
                    try Task.checkCancellation()
                    self.safelyPrune(sourceID: source.id, fetched: tracks, rootReachable: rootReachable && complete)
                    guard rootReachable else {
                        fail("Can't open the folder. Choose it again.")
                        return
                    }

                case .subsonic, .jellyfin:
                    guard let adapter = await resolver.adapter(for: source.id) as? any MusicServerAdapter else {
                        fail(SourceError.adapterNotFound.localizedDescription)
                        return
                    }
                    do {
                        // Asked first: what changes during the scan then counts as new.
                        let revision = try? await adapter.revision()
                        tracks = try await adapter.fetchTracks()
                        try Task.checkCancellation()
                        UserDefaults.standard.set(revision, forKey: Self.revisionKey(source.id))
                    } catch {
                        await adapter.address.forget()
                        throw error
                    }
                    LibraryStore.shared.merge(tracks: tracks, from: source.id)
                    self.safelyPrune(sourceID: source.id, fetched: tracks)
                    self.syncServer(source.id)

                case .nas(let cfg):
                    switch cfg.protocol_ {
                    case .dlna:
                        guard let adapter = await resolver.adapter(for: source.id) as? NASSourceAdapter else {
                            fail(SourceError.adapterNotFound.localizedDescription)
                            return
                        }
                        tracks = try await adapter.fetchTracks()
                        try Task.checkCancellation()
                        LibraryStore.shared.merge(tracks: tracks, from: source.id)
                        self.safelyPrune(sourceID: source.id, fetched: tracks)
                    case .smb:
                        guard let bookmark = cfg.smbBookmarkData else {
                            fail("No folder selected. Tap Choose Folder first.")
                            return
                        }
                        var stale = false
                        let url = try URL(
                            resolvingBookmarkData: bookmark,
                            options: .withoutUI,
                            relativeTo: nil,
                            bookmarkDataIsStale: &stale
                        )
                        if stale { self.refreshSMBBookmark(for: source.id, resolvedURL: url) }
                        if localScopeURLs[source.id] == nil {
                            _ = url.startAccessingSecurityScopedResource()
                            localScopeURLs[source.id] = url
                        }
                        let scopeURL = localScopeURLs[source.id] ?? url
                        let rootReachable = FileManager.default.fileExists(atPath: scopeURL.path)
                        let scanner = LibraryScanner(store: LibraryStore.shared)
                        tracks = await scanner.scan(source: source, urls: [scopeURL])
                    let complete = await scanner.sawEverything
                        if !self.sources.contains(where: { $0.id == source.id }) {
                            LibraryStore.shared.removeTracks(from: source.id)
                            return
                        }
                        try Task.checkCancellation()
                        self.safelyPrune(sourceID: source.id, fetched: tracks, rootReachable: rootReachable && complete)
                    }

                case .webRadio(let cfg):
                    // Web radio stations become individual "tracks" in the library.
                    // Always replace — merge would leave removed stations as stale tracks.
                    tracks = cfg.stations.compactMap { station in
                        guard let url = URL(string: station.streamURL) else { return nil }
                        return Track(
                            title: station.name,
                            artist: "Web Radio",
                            albumArtist: "Web Radio",
                            album: station.genre.isEmpty ? "Web Radio" : station.genre,
                            genre: station.genre,
                            source: source.id,
                            uri: .webRadio(streamURL: url),
                            format: .mp3,
                            durationSeconds: 0   // live stream — duration unknown
                        )
                    }
                    try Task.checkCancellation()
                    LibraryStore.shared.removeTracks(from: source.id)  // prune removed stations
                    LibraryStore.shared.merge(tracks: tracks, from: source.id)

                case .cloud:
                    guard let adapter = await resolver.adapter(for: source.id) as? CloudSourceAdapter else {
                        fail(SourceError.adapterNotFound.localizedDescription)
                        return
                    }
                    tracks = try await adapter.fetchTracks()
                    try Task.checkCancellation()
                    LibraryStore.shared.merge(tracks: tracks, from: source.id)
                    self.safelyPrune(sourceID: source.id, fetched: tracks)

                case .appleMusic:
                    guard let adapter = await resolver.adapter(for: source.id) as? AppleMusicService else {
                        fail(SourceError.adapterNotFound.localizedDescription)
                        return
                    }
                    tracks = try await adapter.fetchTracks()
                    try Task.checkCancellation()
                    LibraryStore.shared.merge(tracks: tracks, from: source.id)
                    // Apple Music intentionally does NOT prune: MusicKit can return
                    // a partial library if authorisation is in flux, and pruning then
                    // would silently delete legitimate library entries.

                default:
                    completion("This source type does not support scanning")
                    return
                }

                let count = tracks.count
                completion(count == 0 ? "No tracks found" : "Found \(count) track\(count == 1 ? "" : "s")")

                // Persist the track count and scan timestamp so the source row can
                // show status without querying the full library each render.
                if let idx = self.sources.firstIndex(where: { $0.id == source.id }) {
                    self.sources[idx].trackCount = count
                    self.sources[idx].lastScanDate = Date()
                    self.save()
                }

                // If the source is pinned for offline, cache all tracks now.
                if source.isPinnedOffline && !tracks.isEmpty {
                    await OfflineCacheService.shared.pinSource(source, tracks: tracks, resolver: resolver)
                }
            } catch is CancellationError {
                completion("Scan cancelled")
            } catch {
                fail(SourceError.message(for: error))
            }
        }
        scanTasks[source.id] = task
    }

    // MARK: - New music on servers
    private var lastCheck: [MusicSourceID: Date] = [:]
    /// Change the name when a scan learns to read more, so every server is read again once.
    private static func revisionKey(_ id: MusicSourceID) -> String { "serverRevision2_\(id.rawValue)" }

    /// Scans a server, but only when it has other music than last time. A failed check is no
    /// news: the user didn't ask for it.
    private func checkServer(_ source: MusicSource) {
        guard Date.now.timeIntervalSince(lastCheck[source.id] ?? .distantPast) > 300 else { return }
        lastCheck[source.id] = .now
        Task {
            await registrationTasks[source.id]?.value
            guard let adapter = await resolver.adapter(for: source.id) as? any MusicServerAdapter else { return }
            do {
                // Changed tags don't show in the revision, so look at everything once a week.
                let isOld = Date.now.timeIntervalSince(source.lastScanDate ?? .distantPast) > 7 * 86_400
                let revision = try await adapter.revision()
                let known = UserDefaults.standard.string(forKey: Self.revisionKey(source.id))
                guard isOld || (revision != nil && revision != known), scanTasks[source.id] == nil,
                      let current = sources.first(where: { $0.id == source.id }) else { return }
                // Half the music gone is more likely a disk that is missing. Leave that to the user.
                if let count = revision?.split(separator: " ").first.flatMap({ Int($0) }), count * 2 < current.trackCount { return }
                scan(source: current)
            } catch {
                await adapter.address.forget()
                lastCheck[source.id] = nil
            }
        }
    }

    /// Makes the server look for new files, waits for it and then scans it.
    func scanServer(_ source: MusicSource) async -> String {
        await registrationTasks[source.id]?.value
        guard let adapter = await resolver.adapter(for: source.id) as? any MusicServerAdapter else {
            return SourceError.message(for: SourceError.adapterNotFound)
        }
        do {
            try await adapter.startScan()
            // The server may need a moment to begin.
            repeat { try await Task.sleep(for: .seconds(2)) } while try await adapter.isScanning()
        } catch SourceError.notAllowed {
            return "Only an administrator of the server can start this."
        } catch is CancellationError {
            return ""
        } catch {
            return SourceError.message(for: error)
        }
        guard let current = sources.first(where: { $0.id == source.id }) else { return "" }
        return await withCheckedContinuation { continuation in
            var isAnswered = false
            scan(source: current) { result in
                if !isAnswered { continuation.resume(returning: result) }
                isAnswered = true
            }
        }
    }

    /// Looks for new, changed and removed songs in the folders that have "Watch for Changes"
    /// on, and on servers. Files can only change while the user is elsewhere, so this runs whenever the app
    /// comes to the front.
    func checkForChanges() {
        for source in sources where source.isEnabled && scanTasks[source.id] == nil {
            if case .local(let cfg) = source.config, cfg.bookmarkData != nil, cfg.watchForChanges {
                scan(source: source)
            }
            if source.config.server != nil { checkServer(source) }
            if Date.now.timeIntervalSince(lastSync[source.id] ?? .distantPast) > 600 { syncServer(source.id) }
        }
    }

    /// The built-in source that owns uploaded files and files opened from other apps.
    var uploadSource: MusicSource? { sources.first { $0.kind == .wifiTransfer } }

    // MARK: - Wi-Fi Transfer
    func startWiFiTransfer() {
        guard let source = sources.first(where: { $0.kind == .wifiTransfer }),
              case .wifiTransfer(let config) = source.config else { return }
        let svc = WiFiTransferService(sourceID: source.id, config: config)
        wifiService = svc
        Task {
            await svc.start()
            wifiTransferActive = true
            let port = config.port
            wifiTransferURL = "http://\(localIPAddress() ?? "device"):\(port)"
        }
        // Observe uploads so we auto-scan newly received files into the library.
        // Remove any existing observer first to avoid stacking duplicates on restart.
        if let existing = wifiUploadObserver {
            NotificationCenter.default.removeObserver(existing)
        }
        // The notification is always posted on the main thread (see SimpleHTTPServer),
        // so MainActor.assumeIsolated is safe here.
        wifiUploadObserver = NotificationCenter.default.addObserver(
            forName: .wifiTransferDidReceiveFiles, object: nil, queue: .main
        ) { [weak self] notification in
            guard let folder = notification.object as? URL else { return }
            MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                guard let wifiSource = self.sources.first(where: { $0.kind == .wifiTransfer }) else { return }
                self.libraryViewModel?.scanFolder(folder, for: wifiSource)
            }
        }
    }

    func stopWiFiTransfer() {
        guard let svc = wifiService else { return }
        Task { await svc.stop(); wifiTransferActive = false; wifiTransferURL = nil }
        wifiService = nil
    }

    /// Update Wi-Fi Transfer password settings. Restarts the service if it is active.
    func updateWiFiTransferConfig(requiresPassword: Bool, password: String) {
        guard let idx = sources.firstIndex(where: { $0.kind == .wifiTransfer }),
              case .wifiTransfer(var cfg) = sources[idx].config else { return }
        cfg.requiresPassword = requiresPassword
        if requiresPassword {
            let key = cfg.keychainKey.isEmpty ? "wifi_\(sources[idx].id.rawValue)" : cfg.keychainKey
            try? KeychainHelper.shared.save(key: key, value: password)
            cfg.keychainKey = key
        }
        sources[idx].config = .wifiTransfer(cfg)
        save()
        // If the server is running, restart it so the new password takes effect.
        if wifiTransferActive { stopWiFiTransfer(); startWiFiTransfer() }
    }

    // MARK: - Apple Music
    /// Requests MusicKit authorisation and imports the user's library into the store.
    func connectAppleMusic(source: MusicSource) async {
        let authorised = await AppleMusicService.requestAuthorisation()
        guard authorised else { return }

        // Update the source config to mark it as authorised.
        guard let idx = sources.firstIndex(where: { $0.id == source.id }) else { return }
        if case .appleMusic(var cfg) = sources[idx].config {
            cfg.isAuthorised = true
            sources[idx].config = .appleMusic(cfg)
            save()
        }

        // Scan the library — reuse the existing scan pipeline.
        scan(source: sources[idx]) { [weak self] result in
            guard let self else { return }
            if let idx = self.sources.firstIndex(where: { $0.id == source.id }),
               case .appleMusic(var cfg) = self.sources[idx].config,
               let count = Int(result.components(separatedBy: " ").first ?? "") {
                cfg.lastFetchedCount = count
                self.sources[idx].config = .appleMusic(cfg)
                self.save()
            }
        }
    }

    // MARK: - Adapters

    /// Returns the registered adapter for a source. Used by the NAS folder picker.
    func resolver(for sourceID: MusicSourceID) async -> (any MusicSourceAdapter)? {
        await resolver.adapter(for: sourceID)
    }

    private func registerAdapter(for source: MusicSource) {
        switch source.config {
        case .subsonic(let config):
            let adapter = SubsonicSourceAdapter(sourceID: source.id, config: config)
            registrationTasks[source.id] = Task { await resolver.register(adapter: adapter, for: source.id) }
        case .jellyfin(let config):
            let adapter = JellyfinSourceAdapter(sourceID: source.id, config: config)
            registrationTasks[source.id] = Task { await resolver.register(adapter: adapter, for: source.id) }
        case .nas(let config):
            let adapter = NASSourceAdapter(sourceID: source.id, config: config)
            registrationTasks[source.id] = Task { await resolver.register(adapter: adapter, for: source.id) }
        case .cloud(let config):
            let adapter = CloudSourceAdapter(sourceID: source.id, config: config)
            registrationTasks[source.id] = Task { await resolver.register(adapter: adapter, for: source.id) }
        case .appleMusic(let config):
            let adapter = AppleMusicService(sourceID: source.id, config: config)
            registrationTasks[source.id] = Task { await resolver.register(adapter: adapter, for: source.id) }
        default:
            break
        }
    }

    // MARK: - Persistence
    private func save() {
        if let data = try? JSONEncoder().encode(sources) {
            defaults?.set(data, forKey: "sources")
        }
    }

    private func load() {
        guard let data = defaults?.data(forKey: "sources"),
              let saved = try? JSONDecoder().decode([MusicSource].self, from: data) else {
            sources = [
                MusicSource(kind: .local, displayName: MusicSourceKind.local.defaultDisplayName, config: .local(LocalSourceConfig())),
                MusicSource(kind: .wifiTransfer, displayName: "Wi-Fi Transfer", config: .wifiTransfer(WiFiTransferConfig())),
            ]
            // Save now: tracks remember their source's ID, and unsaved defaults get a new
            // ID at every launch, which would cut uploaded files loose from their source.
            // Never overwrite saved data that merely failed to decode.
            if defaults?.data(forKey: "sources") == nil { save() }
            return
        }
        sources = saved
        // Ensure the built-in Wi-Fi Transfer source always exists
        if !sources.contains(where: { $0.kind == .wifiTransfer }) {
            sources.append(MusicSource(kind: .wifiTransfer, displayName: "Wi-Fi Transfer", config: .wifiTransfer(WiFiTransferConfig())))
            save()
        }
        sources.forEach { registerAdapter(for: $0) }
        // Re-activate security scopes for every source with a chosen folder (on device, SMB,
        // iCloud Drive) so files are accessible immediately on launch, not only after a scan.
        sources.forEach { activateSecurityScope(for: $0) }
    }

    // MARK: - Pruning helpers

    /// Prune library entries for a source whose URIs are no longer present in `fetched`,
    /// but only when it is safe to do so. A scan that returns zero tracks against a
    /// previously-populated source is treated as a probable failure (storage detached,
    /// auth lapsed, network down) and the prune is skipped to avoid silently wiping
    /// the library. Local/SMB callers also pass `rootReachable` so an unreachable
    /// folder never triggers a prune.
    private func safelyPrune(sourceID: MusicSourceID, fetched: [Track], rootReachable: Bool = true) {
        guard rootReachable else { return }
        let previousCount = LibraryStore.shared.tracks.values.lazy.filter { $0.source == sourceID }.count
        if fetched.isEmpty && previousCount > 0 { return }
        let removed = LibraryStore.shared.pruneTracks(
            from: sourceID,
            keepingURIKeys: Set(fetched.map { $0.uri.stableKey })
        )
        guard !removed.isEmpty else { return }
        Task {
            for track in removed { await OfflineCacheService.shared.delete(track: track) }
        }
    }

    // MARK: - Bookmark helpers

    /// Returns the active folder bookmark data for sources that have one.
    private static func localBookmarkData(for source: MusicSource) -> Data? {
        switch source.config {
        case .local(let cfg): return cfg.bookmarkData
        case .nas(let cfg) where cfg.protocol_ == .smb: return cfg.smbBookmarkData
        default: return nil
        }
    }

    /// Re-create a stale bookmark from the currently-resolved URL and persist it.
    /// iOS marks bookmarks stale after some OS upgrades and reinstalls; failing to
    /// refresh means the next launch silently loses folder access.
    private func refreshLocalBookmark(for sourceID: MusicSourceID, resolvedURL url: URL) {
        guard let idx = sources.firstIndex(where: { $0.id == sourceID }) else { return }
        guard case .local(var cfg) = sources[idx].config,
              let fresh = try? url.bookmarkData(
                options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil
              ) else { return }
        cfg.bookmarkData = fresh
        sources[idx].config = .local(cfg)
        save()
    }

    private func refreshSMBBookmark(for sourceID: MusicSourceID, resolvedURL url: URL) {
        guard let idx = sources.firstIndex(where: { $0.id == sourceID }) else { return }
        guard case .nas(var cfg) = sources[idx].config, cfg.protocol_ == .smb,
              let fresh = try? url.bookmarkData(
                options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil
              ) else { return }
        cfg.smbBookmarkData = fresh
        sources[idx].config = .nas(cfg)
        save()
    }

    private func activateSecurityScope(for source: MusicSource) {
        guard localScopeURLs[source.id] == nil else { return }
        let bookmark: Data?
        switch source.config {
        case .local(let cfg):   bookmark = cfg.bookmarkData
        case .nas(let cfg) where cfg.protocol_ == .smb: bookmark = cfg.smbBookmarkData
        default: return
        }
        guard let bookmark else { return }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: .withoutUI,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else { return }
        _ = url.startAccessingSecurityScopedResource()
        localScopeURLs[source.id] = url
    }

    // MARK: - Helpers
    private func localIPAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0 {
            var ptr = ifaddr
            while let ifa = ptr?.pointee {
                defer { ptr = ifa.ifa_next }
                let name = String(cString: ifa.ifa_name)
                // Accept any IPv4 interface that is not the loopback adapter.
                // This covers en0 (Wi-Fi), en1 (Ethernet/USB), bridge0, etc.
                guard ifa.ifa_addr.pointee.sa_family == UInt8(AF_INET),
                      name != "lo0" else { continue }
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(ifa.ifa_addr, socklen_t(ifa.ifa_addr.pointee.sa_len),
                            &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
                address = String(cString: hostname)
                // Prefer en0/en1 over bridge/virtual interfaces but don't abort early;
                // keep iterating so the last non-loopback address wins if nothing else matches.
                if name.hasPrefix("en") { break }
            }
            freeifaddrs(ifaddr)
        }
        return address
    }
}
