import Foundation

// MARK: - ScanIndex
/// Remembers the size and date of every file a scan has read, so the next scan only opens
/// files that are new or changed. Kept apart from the library, and safe to lose: without it
/// the next scan simply reads everything once.
struct ScanIndex: Codable, Equatable {
    struct Stamp: Codable, Equatable {
        var size: Int
        var modified: Date
    }

    /// Raise this when MetadataReader learns to read more, so every file is read again once.
    static let currentVersion = 1
    var version = Self.currentVersion
    var stamps: [String: Stamp] = [:]

    /// Size and date of a file right now, or nil if it can't be told.
    static func stamp(of url: URL) -> Stamp? {
        // A fresh URL: resource values are cached on the one the folder listing returned.
        let values = try? URL(fileURLWithPath: url.path)
            .resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard let size = values?.fileSize, let modified = values?.contentModificationDate else { return nil }
        return Stamp(size: size, modified: modified)
    }

    // MARK: - Storage
    static func fileURL(for sourceID: MusicSourceID) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("ScanIndex-\(sourceID.rawValue.uuidString).json")
    }

    static func load(for sourceID: MusicSourceID) -> ScanIndex {
        guard let data = try? Data(contentsOf: fileURL(for: sourceID)),
              let index = try? JSONDecoder().decode(ScanIndex.self, from: data),
              index.version == currentVersion else { return ScanIndex() }
        return index
    }

    func save(for sourceID: MusicSourceID) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: Self.fileURL(for: sourceID), options: .atomic)
    }

    static func delete(for sourceID: MusicSourceID) {
        try? FileManager.default.removeItem(at: fileURL(for: sourceID))
    }
}
