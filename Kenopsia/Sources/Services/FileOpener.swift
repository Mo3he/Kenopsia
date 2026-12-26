import Foundation

// MARK: - FileOpener
/// Handles songs and M3U playlists opened in Kenopsia from Files, Mail or another app.
@MainActor
enum FileOpener {
    /// What there is to tell the user afterwards, or nil when the song simply plays.
    struct Message: Identifiable {
        let id = UUID()
        var title: String
        var text: String
    }

    static func open(_ url: URL, sources: SourceViewModel) async -> Message? {
        guard url.isFileURL else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        do {
            try await CloudFileDownloader.ensureLocal(url)
            if ["m3u", "m3u8"].contains(url.pathExtension.lowercased()) {
                return try importPlaylist(url)
            }
            guard AudioFormat(fileExtension: url.pathExtension) != nil else {
                return Message(title: "Can't Play This File", text: "Kenopsia can't play \u{201C}\(name)\u{201D}.")
            }
            let track = try await song(at: url, sources: sources)
            PlaybackService.shared.enqueue(tracks: [track], playImmediately: true)
            return nil
        } catch {
            return Message(title: "Can't Open This File", text: SourceError.message(for: error))
        }
    }

    // MARK: - Songs
    /// The library's entry for the file, adding a copy to the library if it isn't there yet.
    private static func song(at url: URL, sources: SourceViewModel) async throws -> Track {
        let store = LibraryStore.shared
        func entry(for file: URL) -> Track? {
            let key = TrackURI.localFile(path: file.path).stableKey
            return store.tracks.values.first { $0.uri.stableKey == key }
        }
        if let known = entry(for: url) { return known }

        // The other app may take the file back, so keep a copy where uploads go. People can
        // see and delete it in the Files app.
        guard let home = sources.uploadSource,
              let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw SourceError.adapterNotFound
        }
        let folder = documents.appendingPathComponent("WiFiTransfer")
        let copy = try await Task.detached(priority: .userInitiated) { try keepCopy(of: url, in: folder) }.value
        if let known = entry(for: copy) { return known }
        await LibraryScanner(store: store).scan(source: home, urls: [copy])
        guard let added = entry(for: copy) else { throw SourceError.notAudio }
        return added
    }

    /// Copies the file into the folder. The same file opened twice is kept once; a different
    /// file with the same name gets a number.
    nonisolated static func keepCopy(of url: URL, in folder: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = url.deletingPathExtension().lastPathComponent
        var destination = folder.appendingPathComponent(url.lastPathComponent)
        var number = 2
        while fm.fileExists(atPath: destination.path) {
            if fm.contentsEqual(atPath: url.path, andPath: destination.path) { return destination }
            destination = folder.appendingPathComponent("\(base) \(number).\(url.pathExtension)")
            number += 1
        }
        try fm.copyItem(at: url, to: destination)
        return destination
    }

    // MARK: - Playlists
    private static func importPlaylist(_ url: URL) throws -> Message {
        let data = try Data(contentsOf: url)
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        let entries = M3U.entries(in: text)
        let songs = M3U.match(entries, in: Array(LibraryStore.shared.tracks.values))
        let name = url.deletingPathExtension().lastPathComponent
        guard !songs.isEmpty else {
            return Message(title: "No Songs Found", text: "None of the songs in \u{201C}\(name)\u{201D} are in your library yet. Add the source that has them, then open the playlist again.")
        }
        var playlist = Playlist(name: name)
        playlist.trackIDs = songs.map(\.id)
        LibraryStore.shared.save(playlist: playlist)
        return Message(title: "Playlist Added", text: songs.count == entries.count
            ? "\u{201C}\(name)\u{201D} is in your library with \(songs.count) songs."
            : "\u{201C}\(name)\u{201D} is in your library with \(songs.count) of its \(entries.count) songs. The others aren't in your library.")
    }
}

// MARK: - M3U
/// Reads M3U playlists and finds their songs in the library.
enum M3U {
    struct Entry: Equatable {
        var path: String
        /// "Artist - Title" from the #EXTINF line, if there is one.
        var label: String?
    }

    static func entries(in text: String) -> [Entry] {
        var label: String?
        var result: [Entry] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}")))
            if line.hasPrefix("#EXTINF:") {
                label = line.split(separator: ",", maxSplits: 1).dropFirst().first
                    .map { $0.trimmingCharacters(in: .whitespaces) }
            } else if !line.isEmpty, !line.hasPrefix("#") {
                result.append(Entry(path: line, label: label))
                label = nil
            }
        }
        return result
    }

    /// Matches by file name, preferring the entry whose folders also agree, then by the
    /// artist and title. Each song is used once.
    static func match(_ entries: [Entry], in library: [Track]) -> [Track] {
        var byName: [String: [(parts: [String], track: Track)]] = [:]
        var byLabel: [String: Track] = [:]
        for track in library {
            byLabel["\(track.artist) - \(track.title)".lowercased()] = track
            let path: String
            switch track.uri {
            case .localFile(let file):              path = file
            case .cloudFile(_, let file):           path = file
            case .remoteURL(let url), .dlnaURL(let url), .webRadio(let url): path = url.path
            case .subsonicID, .appleMusicID:        continue
            }
            let parts = parts(of: path)
            if let name = parts.last { byName[name, default: []].append((parts, track)) }
        }
        var used = Set<UUID>()
        return entries.compactMap { entry in
            let wanted = parts(of: entry.path)
            let candidates = byName[wanted.last ?? ""] ?? []
            func agreement(_ other: [String]) -> Int {
                zip(wanted.reversed(), other.reversed()).prefix { $0 == $1 }.count
            }
            let best = candidates.max { agreement($0.parts) < agreement($1.parts) }?.track
                ?? entry.label.flatMap { byLabel[$0.lowercased()] }
            guard let best, used.insert(best.id).inserted else { return nil }
            return best
        }
    }

    /// Folder and file names in lower case, from a Unix, Windows or file:// path.
    private static func parts(of path: String) -> [String] {
        let plain = path.lowercased().hasPrefix("file://") ? (path.removingPercentEncoding ?? path) : path
        return plain.precomposedStringWithCanonicalMapping.lowercased()
            .split { $0 == "/" || $0 == "\\" }.map(String.init)
    }
}
