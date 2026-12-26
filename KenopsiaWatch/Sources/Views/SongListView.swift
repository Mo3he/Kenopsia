import SwiftUI

// MARK: - SongListView
/// Any list from the phone: songs to play, or playlists, albums and artists to open.
struct SongListView: View {
    let list: WatchList
    let title: String
    @Binding var path: [RootView.Screen]

    @EnvironmentObject private var phone: PhoneConnectivityService
    @State private var items: [WatchItem] = []
    @State private var total = 0
    @State private var state = LoadState.loading

    private enum LoadState { case loading, loaded, failed }

    var body: some View {
        List {
            if canPlayAll {
                HStack {
                    playAllButton("Play", "play.fill", shuffle: false)
                    playAllButton("Shuffle", "shuffle", shuffle: true)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            ForEach(items) { item in
                Button { open(item) } label: { ItemRow(item: item) }
                    .onAppear {
                        if item.id == items.last?.id, items.count < total { Task { await loadMore() } }
                    }
            }
            if state == .loading, !items.isEmpty { ProgressView().listRowBackground(Color.clear) }
        }
        .overlay { if items.isEmpty { emptyView } }
        .navigationTitle(title)
        // Up Next moves on with the music; the other lists stay put while you read them.
        .task(id: list == .upNext ? phone.queueVersion : 0) { await reload() }
    }

    private var canPlayAll: Bool {
        list != .upNext && items.contains { $0.opens == nil }
    }

    private func playAllButton(_ label: String, _ icon: String, shuffle: Bool) -> some View {
        Button {
            phone.play(list, shuffle: shuffle)
            path = []
        } label: {
            Image(systemName: icon).frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .tint(.kenopsiaCyan)
        .accessibilityLabel(label)
    }

    private func open(_ item: WatchItem) {
        if let next = item.opens {
            path.append(.list(next, title: item.title))
        } else if list == .upNext {
            phone.send(.jump, ["index": Int(item.id) ?? 0])
            path = []
        } else {
            phone.play(list, song: item.id)
            path = []
        }
    }

    @ViewBuilder
    private var emptyView: some View {
        switch state {
        case .loading: ProgressView()
        case .failed:
            VStack(spacing: 8) {
                Text("Can't reach your iPhone").font(.headline).multilineTextAlignment(.center)
                Button("Try Again") { Task { await reload() } }
            }
        case .loaded:
            Text(emptyText).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    private var emptyText: String {
        switch list {
        case .upNext:         "This is the last song."
        case .favourites:     "Tap the heart while a song plays to keep it here."
        case .recentlyPlayed: "Songs you play show up here."
        case .playlists:      "Make a playlist on your iPhone to see it here."
        case .search:         "Nothing found."
        case .allSongs, .recentlyAdded, .albums, .artists: "Add music on your iPhone first."
        case .playlist, .album, .artist: "No songs here."
        }
    }

    // MARK: - Loading

    private func reload() async {
        state = .loading
        do {
            let page = try await phone.page(of: list, from: 0)
            items = page.items
            total = page.total
            state = .loaded
        } catch is CancellationError {
        } catch {
            state = .failed
        }
    }

    private func loadMore() async {
        guard state != .loading else { return }
        state = .loading
        if let page = try? await phone.page(of: list, from: items.count) {
            let known = Set(items.map(\.id))
            items += page.items.filter { !known.contains($0.id) }
            // An empty page means the list got shorter meanwhile: stop asking.
            total = page.items.isEmpty ? items.count : page.total
        }
        state = .loaded
    }
}

// MARK: - ItemRow
private struct ItemRow: View {
    let item: WatchItem

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).lineLimit(2)
                if let subtitle = item.subtitle {
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if item.opens != nil {
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
