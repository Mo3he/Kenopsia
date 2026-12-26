import SwiftUI

// MARK: - RootView
/// Now Playing, with the library and Up Next one tap away in the top corners.
struct RootView: View {
    enum Screen: Hashable { case library, list(WatchList, title: String) }

    @EnvironmentObject private var phone: PhoneConnectivityService
    @State private var path: [Screen] = []

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if phone.hasSong { NowPlayingView() } else { StartView() }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { path.append(.library) } label: { Image(systemName: "music.note.list") }
                        .accessibilityLabel("Library")
                }
                if phone.hasSong {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { path.append(.list(.upNext, title: "Up Next")) } label: { Image(systemName: "list.bullet") }
                            .accessibilityLabel("Up Next")
                    }
                }
            }
            .navigationDestination(for: Screen.self) { screen in
                switch screen {
                case .library: LibraryMenu(path: $path)
                case .list(let list, let title): SongListView(list: list, title: title, path: $path)
                }
            }
        }
    }
}

// MARK: - StartView
/// Nothing playing yet: get music going with one tap.
private struct StartView: View {
    @EnvironmentObject private var phone: PhoneConnectivityService

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                Text(phone.isDisconnected ? "Can't reach your iPhone" : "Nothing playing")
                    .font(.headline)
                if phone.isDisconnected {
                    Text("Keep it nearby, with Bluetooth on.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button { phone.play(.allSongs, shuffle: true) } label: {
                    Label("Shuffle All", systemImage: "shuffle")
                }
                .buttonStyle(.borderedProminent)
                .tint(.kenopsiaCyan)
                .foregroundStyle(.black)
                Button { phone.play(.favourites, shuffle: true) } label: {
                    Label("Favourites", systemImage: "heart.fill")
                }
                .tint(.kenopsiaCyan)
            }
            .multilineTextAlignment(.center)
        }
    }
}

// MARK: - LibraryMenu
private struct LibraryMenu: View {
    @EnvironmentObject private var phone: PhoneConnectivityService
    @Binding var path: [RootView.Screen]

    var body: some View {
        List {
            Button {
                phone.play(.allSongs, shuffle: true)
                path = []
            } label: { Label("Shuffle All", systemImage: "shuffle") }

            TextFieldLink(prompt: Text("Artist, album or song")) {
                Label("Search", systemImage: "magnifyingglass")
            } onSubmit: { text in
                let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { path.append(.list(.search(text), title: text)) }
            }

            row("Playlists", "music.note.list", .playlists)
            row("Favourites", "heart", .favourites)
            row("Recently Played", "clock", .recentlyPlayed)
            row("Recently Added", "sparkles", .recentlyAdded)
            row("Artists", "music.mic", .artists)
            row("Albums", "square.stack", .albums)
        }
        .navigationTitle("Library")
    }

    private func row(_ title: String, _ icon: String, _ list: WatchList) -> some View {
        NavigationLink(value: RootView.Screen.list(list, title: title)) { Label(title, systemImage: icon) }
    }
}
