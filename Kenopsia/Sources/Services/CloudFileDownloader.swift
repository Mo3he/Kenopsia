import Foundation
import Darwin

// MARK: - CloudFileDownloader
/// Handles files that live in iCloud Drive (or another Files provider) and may not be
/// on the device yet. iOS shows such a file in two ways:
///   - under its normal name, with no data behind it yet
///   - as a hidden placeholder named ".Song.mp3.icloud" (older style)
enum CloudFileDownloader {

    /// The real file a directory entry stands for, or nil if the entry should be ignored.
    /// Turns ".Song.mp3.icloud" into "Song.mp3" and drops every other hidden file.
    static func realFileURL(for entry: URL) -> URL? {
        let name = entry.lastPathComponent
        guard name.hasPrefix(".") else { return entry }
        guard name.hasSuffix(".icloud") else { return nil }
        let real = String(name.dropFirst().dropLast(".icloud".count))
        return real.isEmpty ? nil : entry.deletingLastPathComponent().appendingPathComponent(real)
    }

    static func placeholderURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    /// True when the file is known to exist but its contents still have to be downloaded.
    static func needsDownload(_ url: URL) -> Bool {
        // A fresh URL avoids resource values cached before the download finished.
        let fresh = URL(fileURLWithPath: url.path)
        if let values = try? fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]),
           values.ubiquitousItemDownloadingStatus == .notDownloaded {
            return true
        }
        var info = stat()
        if lstat(url.path, &info) == 0 {
            // SF_DATALESS: a provider file whose contents aren't on the device.
            return info.st_flags & 0x4000_0000 != 0
        }
        return FileManager.default.fileExists(atPath: placeholderURL(for: url).path)
    }

    /// Makes sure the file's contents are on the device, downloading them if needed.
    /// Never call the file APIs directly on a file that needs a download: they block
    /// the calling thread until the whole file has arrived.
    static func ensureLocal(_ url: URL, timeout: TimeInterval = 180) async throws {
        guard needsDownload(url) else {
            guard FileManager.default.fileExists(atPath: url.path) else { throw SourceError.fileNotFound }
            return
        }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)

        let coordinator = NSFileCoordinator()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    // cancel() makes a waiting coordinate(...) return with an error.
                    let watchdog = DispatchWorkItem { coordinator.cancel() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
                    var coordinationError: NSError?
                    var readable = false
                    coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { ready in
                        readable = FileManager.default.isReadableFile(atPath: ready.path)
                    }
                    watchdog.cancel()
                    if readable {
                        cont.resume()
                    } else {
                        cont.resume(throwing: SourceError.cloudDownloadFailed)
                    }
                }
            }
        } onCancel: {
            coordinator.cancel()
        }
    }
}

// MARK: - PathMetadata
/// Best guess at a song's details from its place in the folder tree, used until the
/// file has been downloaded and its tags can be read.
struct PathMetadata: Equatable {
    var title: String
    var artist = ""
    var album = ""
    var trackNumber: Int?

    /// `components` is the path below the music folder, for example
    /// ["Artist", "Album", "02 Song.mp3"].
    init(components: [String]) {
        let fileName = components.last ?? ""
        title = (fileName as NSString).deletingPathExtension
        let folders = components.dropLast()
        if let folder = folders.last {
            album = folder
            // Only treat leading digits as a track number inside an album folder.
            if let match = title.firstMatch(of: /^(\d{1,2})(?:\s*[.\-_]\s*|\s+)(\S.*)$/) {
                trackNumber = Int(match.1)
                title = String(match.2)
            }
        }
        if folders.count >= 2 { artist = folders[folders.endIndex - 2] }
    }

    init(url: URL, root: URL) {
        let rootParts = root.resolvingSymlinksInPath().pathComponents
        let parts = url.resolvingSymlinksInPath().pathComponents
        self.init(components: parts.starts(with: rootParts)
            ? Array(parts.dropFirst(rootParts.count))
            : [url.lastPathComponent])
    }
}
