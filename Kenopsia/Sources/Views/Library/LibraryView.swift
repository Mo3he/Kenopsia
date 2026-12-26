import SwiftUI
import PhotosUI

// MARK: - LibraryView
struct LibraryView: View {
    @Environment(\.kAccentFill) private var accentFill
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    @EnvironmentObject var sources: SourceViewModel
    @Environment(\..kAccent) var accent
    @State private var section: LibrarySection = .artists
    @FocusState private var isSearchFocused: Bool
    @AppStorage("libraryLayout") private var layoutRaw = LibraryLayout.grid.rawValue

    private var layout: LibraryLayout { LibraryLayout(rawValue: layoutRaw) ?? .grid }
    /// Only the artwork-based sections can switch layout.
    private var layoutToggleApplies: Bool { section == .artists || section == .albums }

    private func count(_ number: Int, _ word: String) -> String { "\(number) \(word)\(number == 1 ? "" : "S")" }

    private var populatedSources: [MusicSource] {
        sources.sources.filter { library.populatedSourceIDs.contains($0.id) }
    }

    var body: some View {
        ZStack {
            Color.kBackground.ignoresSafeArea()
            VStack(spacing: 0) {
                breadcrumbHeader
                statsBar
                if populatedSources.count > 1 {
                    sourceFilterRow
                }
                filterTabs
                Divider().overlay(Color.kBorder)
                searchBar
                contentArea
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .tint(accent)
    }

    @Environment(\.sidebarToggle) private var sidebarToggle

    private var breadcrumbHeader: some View {
        HStack(spacing: 6) {
            if let sidebarToggle {
                Button(action: sidebarToggle) {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 15))
                }
                .padding(.trailing, 4)
            }
            Text("LIBRARY")
                .foregroundStyle(.primary)
            Spacer()
            if layoutToggleApplies {
                Button {
                    layoutRaw = layout.toggled.rawValue
                } label: {
                    Image(systemName: layout.toggled.icon)
                        .font(.system(size: 15))
                }
                .accessibilityLabel(layout.switchLabel)
            }
        }
        .font(.system(size: 12, weight: .bold))
        .tracking(1.5)
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var statsBar: some View {
        HStack(spacing: 6) {
            Text("\(count(library.artists.count, "ARTIST")) · \(count(library.albums.count, "ALBUM")) · \(count(library.sourceTracks.count, "TRACK")) · \(String(format: "%.1f HRS", library.totalHours))")
            Spacer()
            if section == .tracks {
                Menu {
                    ForEach(LibrarySortOrder.allCases, id: \.self) { order in
                        Button {
                            library.sortOrder = order
                        } label: {
                            if library.sortOrder == order {
                                Label(order.displayName, systemImage: "checkmark")
                            } else {
                                Text(order.displayName)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.arrow.down")
                        Text(library.sortOrder.displayName.uppercased())
                    }
                    .font(.system(.caption2, weight: .semibold))
                    .tracking(1.0)
                    .foregroundStyle(.primary.opacity(0.6))
                }
            }
        }
        .font(.system(.caption2, weight: .semibold))
        .tracking(1.0)
        .foregroundStyle(.primary.opacity(0.6))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private var sourceFilterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                sourceChip(label: "ALL", id: nil)
                ForEach(populatedSources) { source in
                    sourceChip(label: source.displayName.uppercased(), id: source.id)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
        }
        // Not under the clock or the tabs, where an iPhone has those at the side.
        .mask { Rectangle() }
    }

    private func sourceChip(label: String, id: MusicSourceID?) -> some View {
        let isSelected = library.selectedSourceID == id
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) { library.selectedSourceID = id }
        } label: {
            Text(label)
                .font(.system(.caption2, weight: .bold))
                .tracking(1.5)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(isSelected ? accentFill : Color.primary.opacity(0.07))
                .foregroundStyle(isSelected ? Color.black : Color.primary.opacity(0.55))
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var filterTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(LibrarySection.allCases, id: \.self) { s in
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { section = s }
                    } label: {
                        Text(s.label)
                            .font(.system(.caption2, weight: .bold))
                            .tracking(1.5)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(section == s ? accentFill : Color.primary.opacity(0.07))
                            .foregroundStyle(section == s ? Color.black : Color.primary.opacity(0.55))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
        // Not under the clock or the tabs, where an iPhone has those at the side.
        .mask { Rectangle() }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(.primary.opacity(0.6))
                TextField("Search...", text: $library.filterText)
                    .font(.system(size: 14))
                    .foregroundStyle(.primary)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($isSearchFocused)
                if !library.filterText.isEmpty {
                    Button { library.filterText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.primary.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.07))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            if isSearchFocused || !library.filterText.isEmpty {
                Button("Cancel") {
                    library.filterText = ""
                    isSearchFocused = false
                }
                .font(.system(size: 14))
                .foregroundStyle(.primary.opacity(0.7))
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isSearchFocused)
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var contentArea: some View {
        if library.tracks.isEmpty {
            emptyLibraryView
        } else {
            switch section {
            case .albums:    AlbumListView()
            case .artists:   ArtistListView()
            case .tracks:    TrackListView(tracks: library.tracks, order: library.sortOrder)
            case .genres:    GenreListView()
            case .playlists: PlaylistListView()
            case .folders:   FolderBrowserView()
            case .history:   RecentlyPlayedView()
            }
        }
    }

    private var emptyLibraryView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "music.note.house")
                .font(.system(size: 48))
                .foregroundStyle(.primary.opacity(0.15))
            Text("Your library is empty")
                .font(.headline)
                .foregroundStyle(.primary.opacity(0.6))
            Text("Add a music source to get started")
                .font(.subheadline)
                .foregroundStyle(.primary.opacity(0.6))
            NavigationLink(destination: SourcesView()) {
                Text("ADD SOURCE")
                    .font(.system(.caption2, weight: .bold))
                    .tracking(2)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 13)
                    .background(accentFill)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - LibraryLayout
/// Artwork grid or linear rows, for the Artists and Albums sections only.
/// Tracks, Playlists and History are always linear. Persisted under
/// "libraryLayout" so the choice survives launches and is shared by both
/// sections.
enum LibraryLayout: String, CaseIterable {
    case grid, list

    var icon: String {
        switch self {
        case .grid: "square.grid.2x2"
        case .list: "list.bullet"
        }
    }

    /// The layout the toolbar button switches to.
    var toggled: LibraryLayout { self == .grid ? .list : .grid }

    var switchLabel: String {
        switch self {
        case .grid: "Switch to list view"
        case .list: "Switch to grid view"
        }
    }
}

// MARK: - LibrarySection
enum LibrarySection: CaseIterable {
    case artists, albums, tracks, genres, playlists, history, folders
    var label: String {
        switch self {
        case .artists:   "ARTISTS"
        case .albums:    "ALBUMS"
        case .tracks:    "TRACKS"
        case .genres:    "GENRES"
        case .playlists: "PLAYLISTS"
        case .history:   "HISTORY"
        case .folders:   "FOLDERS"
        }
    }
}

// MARK: - AlphaSections
/// In a grid every letter starts a new row. With only a few covers per letter that leaves more
/// holes than covers, so a small library runs on without letters.
func lettersFillRows<Item>(_ sections: [(letter: String, items: [Item])]) -> Bool {
    sections.reduce(0) { $0 + $1.items.count } >= sections.count * 4
}

/// Two a row on a phone held upright, and as many as fit where it is wider.
func pictureColumns(for sizeClass: UserInterfaceSizeClass?) -> [GridItem] {
    [GridItem(.adaptive(minimum: sizeClass == .regular ? 160 : 126), spacing: 14, alignment: .top)]
}

/// Items by first letter. The letters, or else each letter's first item, are what the
/// scrubber scrolls to.
private struct AlphaSections<Item: Identifiable, Cell: View>: View {
    let sections: [(letter: String, items: [Item])]
    let showsLetters: Bool
    @ViewBuilder let cell: (Item) -> Cell

    var body: some View {
        if showsLetters {
            ForEach(sections, id: \.letter) { section in
                Section {
                    ForEach(section.items) { cell($0) }
                } header: {
                    Text(section.letter)
                        .id(section.letter)
                        .font(.system(.caption2, weight: .bold))
                        .tracking(1.5)
                        .foregroundStyle(.primary.opacity(0.6))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                }
            }
        } else {
            ForEach(sections, id: \.letter) { section in
                if let first = section.items.first {
                    cell(first)
                        .id(first.id)   // or it keeps the picture of the one before
                        .id(section.letter)
                    ForEach(section.items.dropFirst()) { cell($0) }
                }
            }
        }
    }
}

// MARK: - AlbumListView
struct AlbumListView: View {
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    @State private var activeLetter: String?

    private var sections: [(letter: String, items: [Album])] {
        alphaGroup(library.filteredAlbums, key: \.title)
    }
    private var letters: [String] { sections.map(\.letter) }
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var columns: [GridItem] { pictureColumns(for: sizeClass) }

    @AppStorage("libraryLayout") private var layoutRaw = LibraryLayout.grid.rawValue
    private var layout: LibraryLayout { LibraryLayout(rawValue: layoutRaw) ?? .grid }

    /// Shared by the grid and the list, so the letters stay the same in both.
    private func sectionedContent<Cell: View>(
        @ViewBuilder cell: @escaping (Album) -> Cell
    ) -> some View {
        AlphaSections(sections: sections, showsLetters: layout == .list || lettersFillRows(sections)) { album in
            NavigationLink(destination: AlbumDetailView(album: album)) { cell(album) }
                .buttonStyle(.plain)
        }
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            ScrollViewReader { proxy in
                ScrollView {
                    Group {
                        if layout == .grid {
                            LazyVGrid(columns: columns, spacing: 12) {
                                sectionedContent { album in AlbumGridCell(album: album) }
                            }
                            // Left to change by itself, it can lose the first item.
                            .id(lettersFillRows(sections))
                        } else {
                            LazyVStack(spacing: 0) {
                                // Rows size to their content, so without this
                                // they centre with a ragged left edge. AlbumRowView
                                // gets full width for free from List elsewhere.
                                sectionedContent { album in
                                    AlbumRowView(album: album)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                    .padding(.top, 8)
                    .padding(.leading, 20)
                    .padding(.trailing, AlphabetScrubber.clearance)
                    .padding(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0)
                }
                .scrollDismissesKeyboard(.immediately)
                .onChange(of: activeLetter) { _, letter in
                    if let letter {
                        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(letter, anchor: .top) }
                    }
                }
            }
            if !letters.isEmpty {
                AlphabetScrubber(letters: letters, onSelect: { activeLetter = $0 })
                    .padding(.trailing, 4)
                    .padding(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0)
            }
        }
    }
}
struct AlbumGridCell: View {
    let album: Album
    @State private var artworkImage: UIImage?
    @State private var resolvedKey: String?

    private var albumHue: Double {
        album.id.stableHue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Group {
                if let img = artworkImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color(hue: albumHue, saturation: 0.35, brightness: 0.28)
                        .overlay {
                            Text(album.title.prefix(1))
                                .font(.system(size: 36, weight: .bold))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 5))

            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(.system(.caption, design: .default).bold())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(album.artist.uppercased())
                    .font(.system(.caption2, weight: .medium))
                    .tracking(0.8)
                    .foregroundStyle(.primary.opacity(0.6))
                    .lineLimit(1)
            }
        }
        .onAppear { loadArtwork() }
        .onReceive(NotificationCenter.default.publisher(for: ArtworkCache.artworkDidUpdate)) { notification in
            guard let key = notification.userInfo?["key"] as? String,
                  key == resolvedKey else { return }
            loadArtwork()
        }
    }

    private func loadArtwork() {
        let key = album.artworkCacheKey
            ?? ArtworkFetchService.generateCacheKey(artist: album.artist, album: album.title)
        resolvedKey = key
        artworkImage = ArtworkCache.shared.gridImage(forKey: key)
        if artworkImage == nil {
            // A server album has its own cover, stored under the key this cell shows.
            let owner = album.artworkCacheKey.flatMap { key in
                album.trackIDs.lazy.compactMap { LibraryStore.shared.tracks[$0] }
                    .first { $0.artworkCacheKey == key }
            }
            Task {
                if let owner {
                    await ArtworkFetchService.shared.fetchIfNeeded(for: owner)
                } else {
                    await ArtworkFetchService.shared.fetchAlbumArtIfNeeded(
                        artist: album.artist, album: album.title
                    )
                }
            }
        }
    }
}

// MARK: - AlbumRowView
struct AlbumRowView: View {
    let album: Album
    @State private var artworkImage: UIImage?
    @State private var resolvedKey: String?

    private var albumHue: Double {
        album.id.stableHue
    }

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let img = artworkImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color(hue: albumHue, saturation: 0.35, brightness: 0.28)
                        .overlay {
                            Text(album.title.prefix(1))
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 3))

            VStack(alignment: .leading, spacing: 3) {
                Text(album.title)
                    .font(.system(.subheadline, design: .default).bold())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(album.artist.uppercased())
                    .font(.system(.caption2, weight: .medium))
                    .tracking(0.8)
                    .foregroundStyle(.primary.opacity(0.6))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let year = album.year {
                Text(String(year))
                    .font(.system(.caption2, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.primary.opacity(0.6))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .overlay(
                        RoundedRectangle(cornerRadius: 3)
                            .stroke(Color.primary.opacity(0.2), lineWidth: 0.75)
                    )
            }
        }
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.06))
                .frame(height: 0.5)
        }
        .onAppear { loadArtwork() }
        .onReceive(NotificationCenter.default.publisher(for: ArtworkCache.artworkDidUpdate)) { notification in
            guard let key = notification.userInfo?["key"] as? String,
                  key == resolvedKey else { return }
            loadArtwork()
        }
    }

    private func loadArtwork() {
        let key = album.artworkCacheKey
            ?? ArtworkFetchService.generateCacheKey(artist: album.artist, album: album.title)
        resolvedKey = key
        artworkImage = ArtworkCache.shared.gridImage(forKey: key)
    }
}

// MARK: - ArtistListView
struct ArtistListView: View {
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    @State private var activeLetter: String?

    private var sections: [(letter: String, items: [Artist])] {
        alphaGroup(library.filteredArtists, key: \.name)
    }
    private var letters: [String] { sections.map(\.letter) }
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var columns: [GridItem] { pictureColumns(for: sizeClass) }

    @AppStorage("libraryLayout") private var layoutRaw = LibraryLayout.grid.rawValue
    private var layout: LibraryLayout { LibraryLayout(rawValue: layoutRaw) ?? .grid }

    /// Shared by the grid and the list, so the letters stay the same in both.
    private func sectionedContent<Cell: View>(
        @ViewBuilder cell: @escaping (Artist) -> Cell
    ) -> some View {
        AlphaSections(sections: sections, showsLetters: layout == .list || lettersFillRows(sections)) { artist in
            NavigationLink(destination: ArtistDetailView(artist: artist)) { cell(artist) }
                .buttonStyle(.plain)
        }
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            ScrollViewReader { proxy in
                ScrollView {
                    Group {
                        if layout == .grid {
                            LazyVGrid(columns: columns, spacing: 12) {
                                sectionedContent { artist in ArtistGridCell(artist: artist) }
                            }
                            // Left to change by itself, it can lose the first item.
                            .id(lettersFillRows(sections))
                        } else {
                            LazyVStack(spacing: 0) {
                                // Rows size to their content, so without this
                                // they centre with a ragged left edge. AlbumRowView
                                // gets full width for free from List elsewhere.
                                sectionedContent { artist in
                                    ArtistRowView(artist: artist)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                    .padding(.top, 8)
                    .padding(.leading, 20)
                    .padding(.trailing, AlphabetScrubber.clearance)
                    .padding(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0)
                }
                .scrollDismissesKeyboard(.immediately)
                .onChange(of: activeLetter) { _, letter in
                    if let letter {
                        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(letter, anchor: .top) }
                    }
                }
            }
            if !letters.isEmpty {
                AlphabetScrubber(letters: letters, onSelect: { activeLetter = $0 })
                    .padding(.trailing, 4)
                    .padding(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0)
            }
        }
    }
}

// MARK: - ArtistGridCell
struct ArtistGridCell: View {
    let artist: Artist
    @State private var artworkImage: UIImage?
    @State private var resolvedKey: String?

    private var placeholderHue: Double {
        artist.id.stableHue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Group {
                if let img = artworkImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color(hue: placeholderHue, saturation: 0.35, brightness: 0.28)
                        .overlay {
                            Text(artist.displayName.prefix(1))
                                .font(.system(size: 36, weight: .bold))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(artist.displayName)
                    .font(.system(.caption, design: .default).bold())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("\(artist.albumIDs.count) ALBUM\(artist.albumIDs.count == 1 ? "" : "S")")
                    .font(.system(.caption2, weight: .medium))
                    .tracking(0.8)
                    .foregroundStyle(.primary.opacity(0.6))
            }
        }
        .onAppear { loadArtwork() }
        .onReceive(NotificationCenter.default.publisher(for: ArtworkCache.artworkDidUpdate)) { notification in
            guard let key = notification.userInfo?["key"] as? String,
                  key == resolvedKey else { return }
            loadArtwork()
        }
    }

    private func loadArtwork() {
        let key = ArtworkFetchService.generateArtistPhotoKey(name: artist.name)
        resolvedKey = key
        artworkImage = ArtworkCache.shared.gridImage(forKey: key)
        if artworkImage == nil {
            // Until there is a picture, and for artists nobody has one of.
            artworkImage = artist.artworkCacheKey.flatMap { ArtworkCache.shared.gridImage(forKey: $0) }
            Task { await ArtworkFetchService.shared.fetchArtistPhotoIfNeeded(name: artist.name) }
        }
    }
}

// MARK: - ArtistRowView
struct ArtistRowView: View {
    let artist: Artist
    @State private var artworkImage: UIImage?
    @State private var resolvedKey: String?

    private var placeholderHue: Double {
        artist.id.stableHue
    }

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let img = artworkImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color(hue: placeholderHue, saturation: 0.35, brightness: 0.28)
                        .overlay {
                            Text(artist.displayName.prefix(1))
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(artist.displayName)
                    .font(.subheadline.bold())
                    .foregroundStyle(.primary)
                Text("\(artist.albumIDs.count) ALBUM\(artist.albumIDs.count == 1 ? "" : "S")")
                    .font(.system(.caption2, weight: .medium))
                    .tracking(0.8)
                    .foregroundStyle(.primary.opacity(0.6))
            }
        }
        .padding(.vertical, 5)
        .onAppear { loadArtwork() }
        .onReceive(NotificationCenter.default.publisher(for: ArtworkCache.artworkDidUpdate)) { notification in
            guard let key = notification.userInfo?["key"] as? String,
                  key == resolvedKey else { return }
            loadArtwork()
        }
    }

    private func loadArtwork() {
        let key = ArtworkFetchService.generateArtistPhotoKey(name: artist.name)
        resolvedKey = key
        artworkImage = ArtworkCache.shared.gridImage(forKey: key)
        if artworkImage == nil {
            // Until there is a picture, and for artists nobody has one of.
            artworkImage = artist.artworkCacheKey.flatMap { ArtworkCache.shared.gridImage(forKey: $0) }
            Task { await ArtworkFetchService.shared.fetchArtistPhotoIfNeeded(name: artist.name) }
        }
    }
}

// MARK: - GenreListView
/// Genres are always linear — there is no artwork to show in a grid.
struct GenreListView: View {
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel

    var body: some View {
        let genres = library.filteredGenres
        Group {
            if genres.isEmpty {
                ContentUnavailableView(
                    "No Genres",
                    systemImage: "guitars",
                    description: Text("None of your tracks carry a genre tag. Rescan a source to pick up tags added since it was last scanned.")
                )
            } else {
                List {
                    ForEach(genres) { genre in
                        NavigationLink(destination: TrackListView(tracks: genre.tracks.sorted { $0.title < $1.title })
                            .navigationTitle(genre.name)
                            .navigationBarTitleDisplayMode(.inline)) {
                            HStack {
                                Text(genre.name)
                                    .font(.subheadline.bold())
                                Spacer()
                                Text("\(genre.tracks.count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
            }
        }
    }
}

// MARK: - TrackListView (reusable)
struct TrackListView: View {
    @Environment(\.kAccent) private var accent
    let tracks: [Track]
    /// What `tracks` is sorted by, so the letters match what's on screen.
    var order: LibrarySortOrder = .title
    @EnvironmentObject var player: PlayerViewModel
    @EnvironmentObject var library: LibraryViewModel
    @State private var editingTrack: Track?
    @State private var activeLetter: String?
    @State private var isSelecting = false
    @State private var selection: Set<UUID> = []
    @State private var confirmingRemoval = false

    private var sections: [(letter: String, items: [Track])] {
        switch order {
        case .title:  return alphaGroup(tracks, key: \.title)
        case .artist: return alphaGroup(tracks, key: \.artist)
        case .album:  return alphaGroup(tracks, key: \.album)
        // Sorted by date: letters would only shuffle the list.
        case .dateAdded, .recentlyPlayed: return [("", tracks)]
        }
    }

    /// Selected tracks in the list's own order, so "Add to Playlist" appends
    /// them the way the user sees them rather than in set order.
    private var selectedTracks: [Track] { tracks.filter { selection.contains($0.id) } }

    var body: some View {
        // Once per redraw: grouping thousands of songs again for every row is slow.
        let sections = self.sections
        let letters = sections.map(\.letter).filter { !$0.isEmpty }
        ZStack(alignment: .trailing) {
            ScrollViewReader { proxy in
                List {
                    ForEach(sections, id: \.letter) { section in
                        Section {
                            if !section.letter.isEmpty {
                            Text(section.letter)
                                .id(section.letter)
                                .font(.system(.caption2, weight: .bold))
                                .tracking(1.5)
                                .foregroundStyle(.primary.opacity(0.6))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 10, leading: 20, bottom: 2, trailing: 20))
                            }
                            ForEach(section.items) { track in
                                HStack(spacing: 10) {
                                    if isSelecting {
                                        Image(systemName: selection.contains(track.id)
                                              ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(selection.contains(track.id)
                                                             ? accent : Color.primary.opacity(0.3))
                                            .font(.system(size: 20))
                                            .transition(.opacity)
                                    }
                                    TrackRowView(track: track)
                                }
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        if isSelecting {
                                            toggle(track)
                                        } else {
                                            // Play in the order shown.
                                            let shown = sections.flatMap(\.items)
                                            player.play(tracks: shown, startAt: shown.firstIndex(of: track) ?? 0)
                                        }
                                    }
                                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4,
                                                              trailing: letters.isEmpty ? 20 : AlphabetScrubber.clearance))
                                    // Swipes would fight the selection tap target,
                                    // so they stand down while selecting.
                                    .swipeActions(edge: .trailing) {
                                        if !isSelecting {
                                        Button(role: .destructive) { library.delete(trackID: track.id) } label: {
                                            Label("Remove", systemImage: "trash")
                                        }
                                        Button { editingTrack = track } label: {
                                            Label("Edit", systemImage: "pencil")
                                        }
                                        .tint(.indigo)
                                        Button { player.enqueueNext(track) } label: {
                                            Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                                        }
                                        .tint(.kCyan)
                                        }
                                    }
                                    .swipeActions(edge: .leading) {
                                        if !isSelecting {
                                            Button { player.enqueueLast(track) } label: {
                                                Label("Add to Queue", systemImage: "text.append")
                                            }
                                            .tint(.orange)
                                        }
                                    }
                                    .contextMenu {
                                        Button { player.enqueueNext(track) } label: {
                                            Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                                        }
                                        Button { player.enqueueLast(track) } label: {
                                            Label("Add to Queue", systemImage: "text.append")
                                        }
                                        AddToPlaylistMenu(trackIDs: [track.id])
                                        Divider()
                                        Button { editingTrack = track } label: {
                                            Label("Edit Tags", systemImage: "pencil")
                                        }
                                        Button(role: .destructive) { library.delete(trackID: track.id) } label: {
                                            Label("Remove from Library", systemImage: "trash")
                                        }
                                    }
                                    .listRowBackground(Color.clear)
                                    .listRowSeparatorTint(Color.primary.opacity(0.06))
                            }
                        }
                        .listSectionSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .listSectionSpacing(0)
                .environment(\.defaultMinListRowHeight, 0)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.immediately)
                .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
                .onChange(of: activeLetter) { _, letter in
                    if let letter {
                        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(letter, anchor: .top) }
                    }
                }
            }
            if !letters.isEmpty {
                AlphabetScrubber(letters: letters, onSelect: { activeLetter = $0 })
                    .padding(.trailing, 4)
                    .padding(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0)
            }
        }
        .safeAreaInset(edge: .top) { selectBar }
        .safeAreaInset(edge: .bottom) {
            if isSelecting && !selection.isEmpty { selectionActionBar }
        }
        .sheet(item: $editingTrack) { track in
            TagEditorView(track: track)
                .environmentObject(library)
        }
        .confirmationDialog(
            "Remove \(selection.count) \(selection.count == 1 ? "track" : "tracks") from library?",
            isPresented: $confirmingRemoval,
            titleVisibility: .visible
        ) {
            Button("Remove \(selection.count)", role: .destructive) {
                for id in selection { library.delete(trackID: id) }
                endSelecting()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("The files themselves are left alone.")
        }
    }

    // MARK: - Selection

    private var selectBar: some View {
        HStack {
            if isSelecting {
                Button(selection.count == tracks.count ? "Deselect All" : "Select All") {
                    selection = selection.count == tracks.count ? [] : Set(tracks.map(\.id))
                }
                .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("\(selection.count) selected")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { endSelecting() }
                    .font(.system(size: 12, weight: .bold))
            } else {
                Spacer()
                Button("Select") {
                    withAnimation(.easeInOut(duration: 0.15)) { isSelecting = true }
                }
                .font(.system(size: 12, weight: .semibold))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var selectionActionBar: some View {
        HStack(spacing: 10) {
            AddToPlaylistMenu(trackIDs: selectedTracks.map(\.id), onAdd: endSelecting)
                .font(.system(size: 12, weight: .semibold))
                .frame(maxWidth: .infinity)

            Button {
                for track in selectedTracks { player.enqueueLast(track) }
                endSelecting()
            } label: {
                Label("Queue", systemImage: "text.append")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(maxWidth: .infinity)
            }

            Button(role: .destructive) {
                confirmingRemoval = true
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .semibold))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .padding(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0)
        .background(.bar)
    }

    private func toggle(_ track: Track) {
        if selection.contains(track.id) { selection.remove(track.id) }
        else { selection.insert(track.id) }
    }

    private func endSelecting() {
        withAnimation(.easeInOut(duration: 0.15)) {
            isSelecting = false
            selection = []
        }
    }
}

struct TrackRowView: View {
    let track: Track
    @Environment(\.kAccent) private var accent
    var body: some View {
        HStack(spacing: 12) {
            MiniArtworkView(cacheKey: track.artworkCacheKey
                ?? ArtworkFetchService.generateCacheKey(artist: track.artist, album: track.album))
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.subheadline.bold())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(track.artist.uppercased())
                    .font(.system(.caption2, weight: .medium))
                    .tracking(0.8)
                    .foregroundStyle(.primary.opacity(0.6))
                    .lineLimit(1)
            }
            Spacer()
            HStack(spacing: 6) {
                Text(track.format.displayName)
                    .font(.system(.caption2, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(track.isLossless ? accent : Color.primary.opacity(0.6))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .overlay(
                        RoundedRectangle(cornerRadius: 3)
                            .stroke(
                                track.isLossless ? accent.opacity(0.5) : Color.primary.opacity(0.18),
                                lineWidth: 0.75
                            )
                    )
                Text(formatDuration(track.durationSeconds))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.6))
            }
        }
        .padding(.vertical, 4)
    }

    private func formatDuration(_ s: Double) -> String {
        String(format: "%d:%02d", Int(s) / 60, Int(s) % 60)
    }
}

// MARK: - RecentlyPlayedView
struct RecentlyPlayedView: View {
    @EnvironmentObject var player: PlayerViewModel
    @ObservedObject private var stats = ListeningStatsStore.shared

    var body: some View {
        Group {
            if stats.recentlyPlayed.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "clock")
                        .font(.system(size: 44))
                        .foregroundStyle(.primary.opacity(0.15))
                    Text("No plays recorded yet")
                        .font(.subheadline)
                        .foregroundStyle(.primary.opacity(0.6))
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                List {
                    ForEach(stats.recentlyPlayed) { event in
                        Button {
                            if let track = LibraryStore.shared.tracks[event.trackID] {
                                player.play(tracks: [track])
                            }
                        } label: {
                            HStack(spacing: 14) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(event.title)
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(event.artist.isEmpty ? event.album : event.artist)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.primary.opacity(0.5))
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(event.playedAt, style: .relative)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.primary.opacity(0.6))
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(Color.primary.opacity(0.06))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
            }
        }
    }
}

// MARK: - PlaylistListView
struct PlaylistListView: View {
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    @State private var isCreating = false
    @State private var deleting: Playlist?

    var body: some View {
        List {
            Button {
                isCreating = true
            } label: {
                HStack(spacing: 14) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.primary.opacity(0.07))
                        .frame(width: 44, height: 44)
                        .overlay {
                            Image(systemName: "plus")
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(Color.kCyan.readableAccent)
                        }
                    Text("New Playlist")
                        .font(.subheadline.bold())
                        .foregroundStyle(Color.kCyan.readableAccent)
                }
                .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .listRowBackground(Color.clear)
            .listRowSeparatorTint(Color.primary.opacity(0.06))

            ForEach(library.playlists) { playlist in
                NavigationLink(destination: PlaylistDetailView(playlist: playlist)) {
                    HStack(spacing: 14) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.primary.opacity(0.07))
                            .frame(width: 44, height: 44)
                            .overlay {
                                Image(systemName: playlist.kind == .smart ? "sparkles" : "music.note.list")
                                    .font(.system(size: 18))
                                    .foregroundStyle(Color.kCyan.readableAccent)
                            }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(playlist.name)
                                .font(.subheadline.bold())
                                .foregroundStyle(.primary)
                            HStack(spacing: 5) {
                                Text(playlist.kind == .smart ? "SMART" : "\(playlist.trackIDs.count) TRACK\(playlist.trackIDs.count == 1 ? "" : "S")")
                                if playlist.server != nil {
                                    Image(systemName: "server.rack").accessibilityLabel("On your server")
                                }
                            }
                                .font(.system(.caption2, weight: .medium))
                                .tracking(0.8)
                                .foregroundStyle(.primary.opacity(0.6))
                        }
                    }
                    .padding(.vertical, 5)
                }
                .listRowBackground(Color.clear)
                .listRowSeparatorTint(Color.primary.opacity(0.06))
            }
            .onDelete { offsets in
                let chosen = offsets.map { library.playlists[$0] }
                // On the server it is gone for good, and for other apps too, so ask first.
                if let playlist = chosen.first(where: { $0.server != nil }) {
                    deleting = playlist
                } else {
                    chosen.forEach { library.delete(playlistID: $0.id) }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
        .confirmationDialog(
            deleting.map { $0.isReadOnly ? "Remove \u{201C}\($0.name)\u{201D} from Kenopsia?" : "Delete \u{201C}\($0.name)\u{201D}?" } ?? "",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { playlist in
            Button(playlist.isReadOnly ? "Remove" : "Delete Here and on Server", role: .destructive) {
                library.delete(playlistID: playlist.id)
            }
        } message: { playlist in
            Text(playlist.isReadOnly
                 ? "It stays on your server. The songs stay in your library."
                 : "This can't be undone. The songs stay in your library.")
        }
        .sheet(isPresented: $isCreating) {
            SmartPlaylistEditorView()
                .environmentObject(library)
        }
    }
}

// MARK: - AlbumDetailView
struct AlbumDetailView: View {
    @Environment(\.kAccentFill) private var accentFill
    let album: Album
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.kAccent) var accent
    @State private var artworkImage: UIImage?
    @State private var editingTrack: Track?
    @State private var showingAlbumEditor = false
    @State private var choosingCover = false
    @State private var isIdentifying = false
    @State private var identifyProgress: Double = 0
    @State private var identifyStatus: String = ""
    private let tagWriter = TagWriter()

    var tracks: [Track] {
        album.trackIDs.compactMap { library.track(for: $0) }
            .sorted { ($0.discNumber ?? 0, $0.trackNumber ?? 0) < ($1.discNumber ?? 0, $1.trackNumber ?? 0) }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                albumHeader
                Rectangle()
                    .fill(Color.primary.opacity(0.07))
                    .frame(height: 1)
                    .padding(.bottom, 4)
                LazyVStack(spacing: 0) {
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { idx, track in
                        DetailTrackRow(track: track, index: track.trackNumber ?? idx + 1)
                            .contentShape(Rectangle())
                            .onTapGesture { player.play(tracks: tracks, startAt: idx) }
                            .contextMenu {
                                Button { player.enqueueNext(track) } label: {
                                    Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                                }
                                Button { player.enqueueLast(track) } label: {
                                    Label("Add to Queue", systemImage: "text.append")
                                }
                                AddToPlaylistMenu(trackIDs: [track.id])
                                Divider()
                                Button { editingTrack = track } label: {
                                    Label("Edit Tags", systemImage: "pencil")
                                }
                                Button(role: .destructive) { library.delete(trackID: track.id) } label: {
                                    Label("Remove from Library", systemImage: "trash")
                                }
                            }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
        .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
        .background(Color.kBackground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(album.title.uppercased())
                    .font(.system(.caption2, weight: .bold))
                    .tracking(1.5)
                    .foregroundStyle(.primary)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    AddToPlaylistMenu(trackIDs: tracks.map(\.id))
                    Divider()
                    Button {
                        showingAlbumEditor = true
                    } label: {
                        Label("Edit Album", systemImage: "pencil")
                    }
                    Button {
                        Task { await identifyAllTracks() }
                    } label: {
                        Label("Identify Tracks", systemImage: "waveform.and.magnifyingglass")
                    }
                    .disabled(isIdentifying || tracks.allSatisfy {
                        if case .localFile = $0.uri { return false } else { return true }
                    })
                    Button {
                        Task { await fixArtwork() }
                    } label: {
                        Label("Fix Artwork", systemImage: "photo.badge.arrow.down")
                    }
                    .disabled(isIdentifying)
                    Button { choosingCover = true } label: {
                        Label("Choose Cover", systemImage: "photo.on.rectangle.angled")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.primary)
                }
            }
        }
        .toolbarBackground(Color.kBackground, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .overlay(alignment: .bottom) {
            if isIdentifying {
                VStack(spacing: 8) {
                    ProgressView(value: identifyProgress)
                    Text(identifyStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding()
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding()
            }
        }
        .sheet(isPresented: $showingAlbumEditor) {
            AlbumEditorView(album: album)
                .environmentObject(library)
        }
        .sheet(isPresented: $choosingCover) {
            CoverPicker(album: album)
                .environmentObject(library)
        }
        .sheet(item: $editingTrack) { track in
            TagEditorView(track: track)
                .environmentObject(library)
        }
        .onAppear { loadArtwork() }
        .onReceive(NotificationCenter.default.publisher(for: ArtworkCache.artworkDidUpdate)) { _ in
            loadArtwork()
        }
    }

    /// Runs ShazamKit identification on every local file in this album whose
    /// metadata is incomplete, and applies whatever fields the result provides.
    private func identifyAllTracks() async {
        let candidates = tracks.filter { track in
            guard case .localFile = track.uri else { return false }
            return track.artist.isEmpty
                || track.album.isEmpty
                || track.genre.isEmpty
                || track.year == nil
        }
        guard !candidates.isEmpty else {
            identifyStatus = "All tracks already have complete metadata."
            isIdentifying = true
            identifyProgress = 1
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            isIdentifying = false
            return
        }
        isIdentifying = true
        identifyProgress = 0
        for (idx, track) in candidates.enumerated() {
            identifyStatus = "Identifying: \(track.title.isEmpty ? "track \(idx + 1)" : track.title)"
            if case .localFile(let path) = track.uri {
                do {
                    let meta = try await MusicRecognitionService.shared.recognize(
                        localURL: URL(fileURLWithPath: path)
                    )
                    await MetadataApplier.apply(meta: meta, to: track, library: library, writer: tagWriter)
                } catch {
                    // Skip and continue — failures are individual, not fatal.
                }
            }
            identifyProgress = Double(idx + 1) / Double(candidates.count)
        }
        identifyStatus = "Done."
        try? await Task.sleep(nanoseconds: 800_000_000)
        isIdentifying = false
    }

    /// Re-fetches album artwork via the same pipeline the Artwork Fixer uses
    /// (MusicBrainz → iTunes → Last.fm) and stamps the cache key on every track.
    private func fixArtwork() async {
        isIdentifying = true
        identifyProgress = 0
        identifyStatus = "Fetching artwork…"
        let outcome = await ArtworkApplier.fetchAndApply(album: album, library: library)
        identifyProgress = 1
        identifyStatus = switch outcome {
        case .found:       "Artwork updated."
        case .notFound:    "Not found. Try Choose Cover in the menu."
        case .unavailable: "No answer from the cover services. Try again later."
        }
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        isIdentifying = false
        loadArtwork()
    }

    private var albumHeader: some View {
        VStack(spacing: 16) {
            Group {
                if let img = artworkImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                } else {
                    Color(hue: album.id.stableHue,
                          saturation: 0.35, brightness: 0.28)
                        .overlay {
                            Text(album.title.prefix(1))
                                .font(.system(size: 64, weight: .bold))
                                .foregroundStyle(.white.opacity(0.4))
                        }
                        .aspectRatio(1, contentMode: .fit)
                }
            }
            .frame(maxWidth: 220)
            .clipShape(RoundedRectangle(cornerRadius: 4))

            VStack(spacing: 10) {
                Text(album.title)
                    .font(.system(.title3, design: .default).bold())
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                Text(album.artist.uppercased())
                    .font(.system(.caption2, weight: .semibold))
                    .tracking(1.5)
                    .foregroundStyle(.primary.opacity(0.6))

                HStack(spacing: 6) {
                    if let year = album.year {
                        MetaChip(text: String(year))
                    }
                    MetaChip(text: "\(tracks.count) TRACK\(tracks.count == 1 ? "" : "S")")
                    MetaChip(text: totalDuration)
                }

                HStack(spacing: 12) {
                    Button { player.play(tracks: tracks) } label: {
                        Text("PLAY")
                            .font(.system(.caption2, weight: .bold))
                            .tracking(2.5)
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(accentFill)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    Button {
                        let shuffled = tracks.shuffled()
                        player.play(tracks: shuffled)
                    } label: {
                        Text("SHUFFLE")
                            .font(.system(.caption2, weight: .bold))
                            .tracking(2.5)
                            .foregroundStyle(accent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(accent.opacity(0.15))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
            }
            .padding(.horizontal, 20)
        }
        .padding(.top, 20)
        .padding(.bottom, 20)
    }

    private var totalDuration: String {
        let s = tracks.reduce(0) { $0 + $1.durationSeconds }
        let m = Int(s) / 60
        return m < 60 ? "\(m)m" : String(format: "%dh %dm", m / 60, m % 60)
    }

    private func loadArtwork() {
        let key = album.artworkCacheKey
            ?? ArtworkFetchService.generateCacheKey(artist: album.artist, album: album.title)
        artworkImage = ArtworkCache.shared.fullImage(forKey: key)
    }
}

// MARK: - MetaChip
struct MetaChip: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(.caption2, weight: .semibold))
            .tracking(0.5)
            .foregroundStyle(.primary.opacity(0.6))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(Color.primary.opacity(0.2), lineWidth: 0.75)
            )
    }
}

// MARK: - DetailTrackRow
struct DetailTrackRow: View {
    let track: Track
    let index: Int
    var showArtwork: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            if showArtwork {
                Group {
                    if let key = track.artworkCacheKey,
                       let img = ArtworkCache.shared.thumbnailImage(forKey: key) {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                    } else {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(.quaternary)
                            .overlay { Image(systemName: "music.note").font(.system(size: 10)).foregroundStyle(.tertiary) }
                    }
                }
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                Text(String(format: "%02d", index))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.5))
                    .frame(minWidth: 24, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.subheadline.bold())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !track.artist.isEmpty && track.artist != track.albumArtist {
                    Text(track.artist.uppercased())
                        .font(.system(.caption2, weight: .medium))
                        .tracking(0.8)
                        .foregroundStyle(.primary.opacity(0.6))
                }
            }
            Spacer()
            Text(formatDuration(track.durationSeconds))
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.6))
        }
        .padding(.vertical, 11)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.06))
                .frame(height: 0.5)
        }
    }

    private func formatDuration(_ s: Double) -> String {
        String(format: "%d:%02d", Int(s) / 60, Int(s) % 60)
    }
}

// MARK: - ArtistDetailView
struct ArtistDetailView: View {
    let artist: Artist
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel

    var albums: [Album] {
        artist.albumIDs
            .compactMap { id in library.albums.first(where: { $0.id == id }) }
            .sorted { ($0.year ?? 0) > ($1.year ?? 0) }
    }

    var body: some View {
        List {
            ForEach(albums) { album in
                NavigationLink(destination: AlbumDetailView(album: album)) {
                    AlbumRowView(album: album)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .listRowSeparator(.hidden)
            }
            if let credit = PhotoCredit.stored(forKey: ArtworkFetchService.generateArtistPhotoKey(name: artist.name)) {
                Link(destination: credit.page) {
                    Text("Artist photo: \(credit.author), \(credit.license), via Wikimedia Commons. Cropped.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 16, leading: 20, bottom: 16, trailing: 20))
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
        .background(Color.kBackground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(artist.displayName.uppercased())
                    .font(.system(.caption2, weight: .bold))
                    .tracking(1.5)
                    .foregroundStyle(.primary)
            }
        }
        .toolbarBackground(Color.kBackground, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
    }
}

// MARK: - PlaylistDetailView
struct PlaylistDetailView: View {
    @Environment(\.kAccentFill) private var accentFill
    private let opened: Playlist
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel
    @EnvironmentObject var sources: SourceViewModel

    init(playlist: Playlist) { opened = playlist }

    /// The playlist as it is now: songs may have been removed since the screen opened.
    private var playlist: Playlist { library.playlists.first { $0.id == opened.id } ?? opened }
    @Environment(\.kAccent) var accent
    @State private var isEditing = false

    var tracks: [Track] {
        if playlist.kind == .smart {
            return library.resolve(smartPlaylist: playlist)
        }
        return playlist.trackIDs.compactMap { library.track(for: $0) }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                playlistHeader
                Rectangle()
                    .fill(Color.primary.opacity(0.07))
                    .frame(height: 1)
                    .padding(.bottom, 4)
                LazyVStack(spacing: 0) {
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { idx, track in
                        DetailTrackRow(track: track, index: idx + 1)
                            .contentShape(Rectangle())
                            .onTapGesture { player.play(tracks: tracks, startAt: idx) }
                            .contextMenu {
                                Button { player.enqueueNext(track) } label: {
                                    Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                                }
                                Button { player.enqueueLast(track) } label: {
                                    Label("Add to Queue", systemImage: "text.append")
                                }
                                if playlist.kind == .manual, !playlist.isReadOnly {
                                    Divider()
                                    Button(role: .destructive) {
                                        library.removeTrack(track.id, from: playlist.id)
                                    } label: {
                                        Label("Remove from Playlist", systemImage: "minus.circle")
                                    }
                                }
                            }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
        .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
        .background(Color.kBackground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(playlist.name.uppercased())
                    .font(.system(.caption2, weight: .bold))
                    .tracking(1.5)
                    .foregroundStyle(.primary)
            }
            ToolbarItem(placement: .topBarTrailing) {
                HStack {
                    let servers = playlist.kind == .manual && playlist.server == nil ? sources.servers(for: tracks) : []
                    if !servers.isEmpty {
                        Menu {
                            ForEach(servers) { server in
                                Button("Save to \(server.displayName)", systemImage: "server.rack") {
                                    sources.upload(playlist, to: server)
                                }
                            }
                        } label: { Image(systemName: "square.and.arrow.up").foregroundStyle(.primary) }
                        .accessibilityLabel("Save to Server")
                    }
                    if !playlist.isReadOnly {
                        Button { isEditing = true } label: {
                            Image(systemName: "pencil")
                                .foregroundStyle(.primary)
                        }
                        .accessibilityLabel("Edit Playlist")
                    }
                }
            }
        }
        .toolbarBackground(Color.kBackground, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .sheet(isPresented: $isEditing) {
            SmartPlaylistEditorView(existing: library.playlists.first { $0.id == playlist.id } ?? playlist)
                .environmentObject(library)
        }
    }

    private var playlistHeader: some View {
        VStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.primary.opacity(0.07))
                .frame(width: 120, height: 120)
                .overlay {
                    Image(systemName: playlist.kind == .smart ? "sparkles" : "music.note.list")
                        .font(.system(size: 44))
                        .foregroundStyle(accent)
                }

            Text(playlist.name)
                .font(.system(.title3, design: .default).bold())
                .foregroundStyle(.primary)

            HStack(spacing: 6) {
                MetaChip(text: "\(tracks.count) TRACK\(tracks.count == 1 ? "" : "S")")
                MetaChip(text: totalDuration)
            }

            HStack(spacing: 12) {
                Button { player.play(tracks: tracks) } label: {
                    Label("PLAY", systemImage: "play.fill")
                        .font(.system(.caption2, weight: .bold))
                        .tracking(2)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(accentFill)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                Button {
                    let shuffled = tracks.shuffled()
                    player.play(tracks: shuffled)
                } label: {
                    Label("SHUFFLE", systemImage: "shuffle")
                        .font(.system(.caption2, weight: .bold))
                        .tracking(2)
                        .foregroundStyle(accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(accent.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
            .labelStyle(.titleOnly)
            .padding(.horizontal, 20)
            .padding(.top, 4)
        }
        .padding(.top, 24)
        .padding(.bottom, 20)
    }

    private var totalDuration: String {
        let s = tracks.reduce(0) { $0 + $1.durationSeconds }
        let m = Int(s) / 60
        return m < 60 ? "\(m)m" : String(format: "%dh %dm", m / 60, m % 60)
    }
}

// MARK: - FolderBrowserView
struct FolderBrowserView: View {
    @EnvironmentObject var library: LibraryViewModel
    @EnvironmentObject var player: PlayerViewModel

    private struct FolderEntry: Identifiable {
        let id: String        // full directory path
        let name: String      // last path component
        let tracks: [Track]
    }

    private var folders: [FolderEntry] {
        var dict: [String: [Track]] = [:]
        for track in library.tracks {
            guard case .localFile(let path) = track.uri else { continue }
            let dir = URL(fileURLWithPath: path).deletingLastPathComponent().path
            dict[dir, default: []].append(track)
        }
        return dict
            .map { FolderEntry(id: $0.key,
                               name: URL(fileURLWithPath: $0.key).lastPathComponent,
                               tracks: $0.value) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        if folders.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "folder")
                    .font(.system(size: 40))
                    .foregroundStyle(.primary.opacity(0.15))
                Text("No local folders")
                    .font(.system(size: 12, weight: .semibold))
                    .tracking(1)
                    .foregroundStyle(.primary.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(folders) { folder in
                    NavigationLink(destination: FolderDetailView(name: folder.name, tracks: folder.tracks)) {
                        HStack(spacing: 14) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 20))
                                .foregroundStyle(Color.kCyan.readableAccent)
                                .frame(width: 32)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(folder.name)
                                    .font(.subheadline.bold())
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text("\(folder.tracks.count) TRACK\(folder.tracks.count == 1 ? "" : "S")")
                                    .font(.system(.caption2, weight: .medium))
                                    .tracking(0.5)
                                    .foregroundStyle(.primary.opacity(0.6))
                            }
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
        }
    }
}

// MARK: - FolderDetailView
struct FolderDetailView: View {
    @Environment(\.kAccentFill) private var accentFill
    let name: String
    let tracks: [Track]
    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.kAccent) var accent

    private var sortedTracks: [Track] {
        tracks.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                Button { player.play(tracks: sortedTracks) } label: {
                    Text("PLAY ALL")
                        .font(.system(.caption2, weight: .bold))
                        .tracking(2.5)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(accentFill)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)

                ForEach(Array(sortedTracks.enumerated()), id: \.element.id) { idx, track in
                    DetailTrackRow(track: track, index: idx + 1, showArtwork: true)
                        .contentShape(Rectangle())
                        .onTapGesture { player.play(tracks: sortedTracks, startAt: idx) }
                }
                .padding(.horizontal, 20)
            }
        }
        .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
        .background(Color.kBackground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(name.uppercased())
                    .font(.system(.caption2, weight: .bold))
                    .tracking(1.5)
                    .foregroundStyle(.primary)
            }
        }
        .toolbarBackground(Color.kBackground, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
    }
}

// MARK: - AlphabetScrubber
struct AlphabetScrubber: View {
    let letters: [String]
    let onSelect: (String) -> Void
    @State private var lastLetter = ""

    /// Space lists leave on the right so the strip never covers their content.
    static let clearance: CGFloat = 32

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                ForEach(letters, id: \.self) { letter in
                    Text(letter)
                        .font(.system(.caption2, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(0.6))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        let fraction = value.location.y / max(1, geo.size.height)
                        let idx = max(0, min(letters.count - 1, Int(fraction * CGFloat(letters.count))))
                        let letter = letters[idx]
                        guard letter != lastLetter else { return }
                        lastLetter = letter
                        UISelectionFeedbackGenerator().selectionChanged()
                        onSelect(letter)
                    }
            )
        }
        .frame(width: 18)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.07))
        .clipShape(Capsule())
    }
}

// MARK: - Alpha grouping helpers
private func firstLetter(of string: String) -> String {
    let trimmed = string.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return "#" }
    let folded = trimmed.folding(options: .diacriticInsensitive, locale: .current)
    guard let first = folded.first, first.isLetter else { return "#" }
    return String(first).uppercased()
}

private func alphaGroup<T>(_ items: [T], key: (T) -> String) -> [(letter: String, items: [T])] {
    var dict: [String: [T]] = [:]
    for item in items {
        let letter = firstLetter(of: key(item))
        dict[letter, default: []].append(item)
    }
    return dict.sorted { a, b in
        if a.key == "#" { return false }
        if b.key == "#" { return true }
        return a.key < b.key
    }.map { ($0.key, $0.value) }
}
