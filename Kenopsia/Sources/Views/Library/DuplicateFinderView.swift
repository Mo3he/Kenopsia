import SwiftUI

// MARK: - DuplicateFinderView
/// Lists songs stored more than once and lets the user drop the copies they
/// don't want.
///
/// Nothing is removed automatically. Each group suggests a keeper — the
/// highest-quality copy — but the user decides, and removal takes the track out
/// of the library index only. `LibraryStore.delete(trackID:)` does not touch
/// the file on disk, which is why every label here says "Remove from library"
/// rather than "Delete".
struct DuplicateFinderView: View {
    @Environment(\.kAccent) private var accent
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var sources: SourceViewModel
    @EnvironmentObject var player: PlayerViewModel

    @State private var groups: [DuplicateGroup] = []
    @State private var isScanning = false
    @State private var confirmingCleanUp = false
    @State private var removedCount = 0

    var body: some View {
        Group {
            if isScanning {
                ProgressView("Scanning library…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if groups.isEmpty {
                ContentUnavailableView(
                    "No Duplicates",
                    systemImage: "checkmark.seal.fill",
                    description: Text(removedCount > 0
                                      ? "Removed \(removedCount) \(removedCount == 1 ? "copy" : "copies")."
                                      : "Every song in your library appears once.")
                )
            } else {
                groupList
            }
        }
        .navigationTitle("Duplicates")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if library.removedCopyCount > 0 {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Bring Back \(library.removedCopyCount) Removed", systemImage: "arrow.uturn.backward") {
                            library.forgetRemovedCopies()
                            for source in sources.sources where source.isEnabled { sources.scan(source: source) }
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await scan() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isScanning)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !groups.isEmpty { cleanUpBar }
        }
        .confirmationDialog(
            "Remove \(totalRedundant) \(totalRedundant == 1 ? "copy" : "copies")?",
            isPresented: $confirmingCleanUp,
            titleVisibility: .visible
        ) {
            Button("Remove \(totalRedundant) from Library", role: .destructive) { cleanUpAll() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Keeps the best copy on every album. This removes the others from your library. The files themselves are left alone, and you can bring them back from the menu.")
        }
        .task { await scan() }
    }

    // MARK: - Summary

    private var totalRedundant: Int {
        groups.reduce(0) { $0 + $1.redundantCopies.count }
    }

    private var totalReclaimable: Int {
        groups.reduce(0) { $0 + $1.reclaimableBytes }
    }

    private var cleanUpBar: some View {
        VStack(spacing: 8) {
            Text(totalRedundant > 0
                 ? "\(groups.count) \(groups.count == 1 ? "song" : "songs") with duplicates · \(totalRedundant) extra \(totalRedundant == 1 ? "copy" : "copies")"
                 : "What\u{2019}s left is the same song on different albums.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if totalReclaimable > 0 {
                Text("About \(formattedBytes(totalReclaimable)) of files would become unreferenced.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if totalRedundant > 0 {
                Button(role: .destructive) {
                    confirmingCleanUp = true
                } label: {
                    Text("Keep Best, Remove the Rest")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding()
        // Clear the mini player, which floats above the tab bar whenever
        // something is loaded. Without this the action button is completely
        // hidden behind it.
        .padding(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0)
        .background(.regularMaterial)
    }

    // MARK: - List

    private var groupList: some View {
        List {
            ForEach(groups) { group in
                Section {
                    ForEach(group.tracks) { track in
                        copyRow(track: track, isKeeper: track.id == group.suggestedKeeper?.id, in: group)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.title)
                            .font(.subheadline.bold())
                            .foregroundStyle(.primary)
                        Text(group.artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .textCase(nil)
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func copyRow(track: Track, isKeeper: Bool, in group: DuplicateGroup) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(track.format.displayName)
                        .font(.caption.bold())
                    if isKeeper {
                        Text("SUGGESTED KEEP")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.18), in: Capsule())
                            .foregroundStyle(accent)
                    }
                }
                if !track.album.isEmpty {
                    Text(track.album)
                        .font(.caption)
                        .lineLimit(1)
                }
                Text(detailLine(for: track))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(role: .destructive) {
                remove(track: track, from: group)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove this \(track.format.displayName) copy from library")
        }
        .padding(.vertical, 2)
    }

    private func detailLine(for track: Track) -> String {
        var parts: [String] = []
        if let bitrate = track.bitrateBps, bitrate > 0 {
            parts.append("\(bitrate / 1000) kbps")
        }
        if let bytes = track.fileSizeBytes, bytes > 0 {
            parts.append(formattedBytes(bytes))
        }
        parts.append(sourceName(for: track.source))
        return parts.joined(separator: " · ")
    }

    private func sourceName(for id: MusicSourceID) -> String {
        sources.sources.first { $0.id == id }?.displayName ?? "Unknown source"
    }

    private func formattedBytes(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    // MARK: - Actions

    private func remove(track: Track, from group: DuplicateGroup) {
        guard let idx = groups.firstIndex(where: { $0.id == group.id }) else { return }
        let remaining = groups[idx].tracks.filter { $0.id != track.id }
        guard let keeper = remaining.first else { return }
        library.removeCopies(keepers: [track.id: keeper.id])
        removedCount += 1
        // Re-derive the group in place rather than rescanning the whole library,
        // so the list doesn't jump while the user is working through it.
        if remaining.count > 1 {
            groups[idx] = DuplicateGroup(id: group.id, tracks: remaining)
        } else {
            groups.remove(at: idx)
        }
    }

    private func cleanUpAll() {
        var keepers: [UUID: UUID] = [:]
        for group in groups {
            for (copy, keeper) in group.extraCopies { keepers[copy.id] = keeper.id }
        }
        library.removeCopies(keepers: keepers)
        removedCount += keepers.count
        groups = groups.compactMap { group in
            let left = group.tracks.filter { keepers[$0.id] == nil }
            return left.count > 1 ? DuplicateGroup(id: group.id, tracks: left) : nil
        }
    }

    // MARK: - Scan

    private func scan() async {
        isScanning = true
        let tracks = library.allTracks
        // Takes seconds for thousands of songs, so not where the screen is drawn.
        groups = await Task.detached(priority: .userInitiated) {
            DuplicateFinder.duplicateGroups(in: tracks)
        }.value
        isScanning = false
    }
}
