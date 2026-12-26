import SwiftUI

// MARK: - AddToPlaylistMenu
/// The playlists songs can go into, and a way to start a new one with them.
struct AddToPlaylistMenu: View {
    @EnvironmentObject var library: LibraryViewModel
    let trackIDs: [UUID]
    var onAdd: () -> Void = {}

    var body: some View {
        Menu {
            Button {
                library.songsForNewPlaylist = trackIDs
                onAdd()
            } label: {
                Label("New Playlist…", systemImage: "plus")
            }
            Divider()
            ForEach(library.editablePlaylists) { playlist in
                Button(playlist.name) {
                    library.addTracks(trackIDs, to: playlist.id)
                    onAdd()
                }
            }
        } label: {
            Label("Add to Playlist", systemImage: "text.badge.plus")
        }
    }
}

// MARK: - NewPlaylistPrompt
/// Asks for the name of a playlist started from `AddToPlaylistMenu`.
struct NewPlaylistPrompt: ViewModifier {
    @ObservedObject var library: LibraryViewModel
    let sources: SourceViewModel
    @State private var name = ""

    func body(content: Content) -> some View {
        content.alert("New Playlist", isPresented: Binding(
            get: { library.songsForNewPlaylist != nil },
            set: { if !$0 { library.songsForNewPlaylist = nil } }
        ), presenting: library.songsForNewPlaylist) { trackIDs in
            TextField("Name", text: $name)
            Button("Create") {
                library.createPlaylist(named: name, with: trackIDs,
                                       on: sources.homeServer(for: trackIDs.compactMap(library.track(for:))))
                name = ""
            }
            Button("Cancel", role: .cancel) { name = "" }
        }
    }
}
