import SwiftUI

// MARK: - LidarrView
/// What the user's Lidarr is missing, expecting and downloading, and a way to add more.
struct LidarrView: View {
    @EnvironmentObject private var player: PlayerViewModel
    @State private var lidarr = Lidarr.saved()

    var body: some View {
        if let lidarr {
            LidarrHome(lidarr: lidarr, onDisconnect: { self.lidarr = Lidarr.saved() })
                .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
        } else {
            LidarrSettingsView(onChange: { lidarr = Lidarr.saved() })
        }
    }
}

private struct LidarrHome: View {
    let lidarr: Lidarr
    let onDisconnect: () -> Void

    private enum Tab: String, CaseIterable { case missing = "Missing", upcoming = "Upcoming", downloads = "Downloads" }
    @State private var tab = Tab.missing
    @State private var missing: [Lidarr.Album] = []
    @State private var missingCount = 0
    @State private var nextPage = 1
    @State private var upcoming: [Lidarr.Album] = []
    @State private var downloads: [Lidarr.Download] = []
    @State private var canSearch = true
    @State private var loaded = Set<Tab>()
    @State private var problem: String?

    @State private var words = ""
    @State private var found: [Lidarr.Found]?
    @State private var isFinding = false
    @State private var adding: Lidarr.Found?
    @State private var busy = Set<String>()
    @State private var added = Set<String>()
    @State private var cancelling: Lidarr.Download?
    @State private var notice: String?

    var body: some View {
        List {
            if !words.isEmpty || found != nil {
                results
            } else {
                Section {
                    Picker("Show", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                if let problem {
                    ContentUnavailableView {
                        Label("Can\u{2019}t Load This", systemImage: "wifi.exclamationmark")
                    } description: { Text(problem) } actions: {
                        Button("Try Again") { Task { await load() } }
                    }
                } else if !loaded.contains(tab) {
                    ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
                } else {
                    switch tab {
                    case .missing: missingList
                    case .upcoming: upcomingList
                    case .downloads: downloadList
                    }
                }
            }
        }
        .navigationTitle("Lidarr")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $words, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find an artist or album")
        .autocorrectionDisabled()
        .onSubmit(of: .search) { Task { await find() } }
        .onChange(of: words) { _, new in if new.isEmpty { found = nil } }
        .refreshable { await load() }
        .task(id: tab) {
            await load()
            // Downloads move along by themselves.
            while tab == .downloads, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled, let new = try? await lidarr.downloads() { downloads = new }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Scan Music Folder", systemImage: "arrow.clockwise") {
                        act("scan", "Lidarr is scanning your music folder.") { try await lidarr.scanFolder() }
                    }
                    NavigationLink { LidarrSettingsView(onChange: onDisconnect) } label: { Label("Connection", systemImage: "gearshape") }
                } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("More") }
            }
        }
        .confirmationDialog(adding.map { "Which albums by \($0.title) do you want?" } ?? "", isPresented: Binding(
            get: { adding != nil }, set: { if !$0 { adding = nil } }
        ), titleVisibility: .visible, presenting: adding) { artist in
            Button("All Albums") { add(artist, .all) }
            Button("Only New Albums from Now On") { add(artist, .future) }
            Button("None Yet, Just Add the Artist") { add(artist, .none) }
        }
        .confirmationDialog("Stop this download?", isPresented: Binding(
            get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }
        ), titleVisibility: .visible, presenting: cancelling) { download in
            Button("Stop and Delete Download", role: .destructive) {
                act("download \(download.id)", nil) {
                    try await lidarr.cancel(download)
                    downloads.removeAll { $0.id == download.id }
                }
            }
        }
        .alert("Lidarr", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {} message: { Text(notice ?? "") }
    }

    // MARK: Lists
    @ViewBuilder
    private var missingList: some View {
        if missing.isEmpty {
            ContentUnavailableView("Nothing Missing", systemImage: "checkmark.circle", description: Text("Lidarr has every album you want."))
        } else {
            if !canSearch { noIndexer }
            Section {
                ForEach(missing) { album in
                    LidarrAlbumRow(album: album, lidarr: lidarr)
                        .swipeActions { dontWant(album) }
                        .contextMenu {
                            if canSearch { searchButton(album) }
                            dontWant(album)
                        }
                        .onAppear { if album.id == missing.last?.id { Task { await loadMore() } } }
                }
            } header: { Text("\(missingCount) \(missingCount == 1 ? "album" : "albums")") } footer: {
                if missing.count < missingCount { ProgressView().frame(maxWidth: .infinity) }
            }
            .headerProminence(.standard)
        }
    }

    private var noIndexer: some View {
        Section {
            Label("Lidarr has no indexer, so it can\u{2019}t look for music by itself. It adds these albums when it finds them in your music folder.", systemImage: "info.circle")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func searchButton(_ album: Lidarr.Album) -> some View {
        Button("Search Now", systemImage: "magnifyingglass") {
            act("album \(album.id)", "Lidarr is looking for \(album.title).") { try await lidarr.search(forAlbum: album.id) }
        }
    }

    private func dontWant(_ album: Lidarr.Album) -> some View {
        Button("Don\u{2019}t Want", systemImage: "eye.slash") {
            act("album \(album.id)", nil) {
                try await lidarr.setWanted(false, album: album.id)
                missing.removeAll { $0.id == album.id }
                missingCount -= 1
            }
        }
    }

    @ViewBuilder
    private var upcomingList: some View {
        if upcoming.isEmpty {
            ContentUnavailableView("Nothing Announced", systemImage: "calendar", description: Text("New albums by the artists in Lidarr show up here, up to six months ahead."))
        } else {
            Section { ForEach(upcoming) { LidarrAlbumRow(album: $0, lidarr: lidarr) } }
        }
    }

    @ViewBuilder
    private var downloadList: some View {
        if downloads.isEmpty {
            ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle", description: Text("Albums that Lidarr is downloading show up here."))
        } else {
            Section {
                ForEach(downloads) { download in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(download.album?.title ?? download.title ?? "Download").font(.subheadline).fontWeight(.semibold).lineLimit(2)
                        HStack {
                            Text(download.artist?.artistName ?? "").lineLimit(1)
                            Spacer()
                            Text(download.stateName)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        ProgressView(value: download.progress).accessibilityHidden(true)
                        if let problem = download.problem { Text(problem).font(.caption).foregroundStyle(.orange) }
                    }
                    .accessibilityElement(children: .combine)
                    .swipeActions { Button("Stop", systemImage: "xmark", role: .destructive) { cancelling = download } }
                    .contextMenu { Button("Stop Download", systemImage: "xmark", role: .destructive) { cancelling = download } }
                }
            }
        }
    }

    @ViewBuilder
    private var results: some View {
        if isFinding {
            HStack(spacing: 10) { ProgressView(); Text("Searching…").foregroundStyle(.secondary) }
        } else if let problem {
            Text(problem).foregroundStyle(.red)
        } else if let found {
            if found.isEmpty { ContentUnavailableView.search(text: words) }
            // The best match is the first one.
            let first = found.first?.isArtist ?? true
            ForEach([first, !first], id: \.self) { isArtist in
                let part = found.filter { $0.isArtist == isArtist }
                if !part.isEmpty {
                    Section(isArtist ? "Artists" : "Albums") { ForEach(part) { row($0) } }
                }
            }
        } else {
            Text("Tap Search on the keyboard to look for \u{201C}\(words)\u{201D}.").foregroundStyle(.secondary)
        }
    }

    private func row(_ item: Lidarr.Found) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.isArtist ? "music.mic" : "opticaldisc")
                .foregroundStyle(.secondary).frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.subheadline).fontWeight(.semibold).lineLimit(2)
                if !item.detail.isEmpty { Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer()
            if item.isAdded || added.contains(item.id) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("In Lidarr")
            } else if busy.contains(item.id) {
                ProgressView()
            } else {
                Button { item.isArtist ? adding = item : add(item, .all) } label: {
                    Image(systemName: "plus.circle").font(.title3).frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless).accessibilityLabel("Add \(item.title)")
            }
        }
    }

    // MARK: Doing things
    private func load() async {
        problem = nil
        do {
            switch tab {
            case .missing:
                async let indexers = lidarr.canSearch()
                let page = try await lidarr.missing(page: 1)
                missing = page.records
                missingCount = page.totalRecords
                nextPage = 2
                canSearch = (try? await indexers) ?? true
            case .upcoming: upcoming = try await lidarr.upcoming()
            case .downloads: downloads = try await lidarr.downloads()
            }
            loaded.insert(tab)
        } catch {
            if !Task.isCancelled { problem = SourceError.message(for: error) }
        }
    }

    private func loadMore() async {
        guard missing.count < missingCount, busy.insert("more").inserted else { return }
        defer { busy.remove("more") }
        guard let page = try? await lidarr.missing(page: nextPage) else { return }
        nextPage += 1
        // Albums can move to another page meanwhile.
        let known = Set(missing.map(\.id))
        missing += page.records.filter { !known.contains($0.id) }
    }

    private func find() async {
        let asked = words.trimmingCharacters(in: .whitespaces)
        guard !asked.isEmpty else { return }
        isFinding = true
        problem = nil
        defer { isFinding = false }
        do { found = try await lidarr.find(asked) } catch { problem = SourceError.message(for: error) }
    }

    private func add(_ item: Lidarr.Found, _ wanted: Lidarr.Wanted) {
        act(item.id, nil) {
            try await lidarr.add(item, wanting: wanted)
            added.insert(item.id)
        }
    }

    /// Does something once at a time, and says how it went.
    private func act(_ id: String, _ success: String?, _ work: @escaping () async throws -> Void) {
        guard busy.insert(id).inserted else { return }
        Task {
            defer { busy.remove(id) }
            do {
                try await work()
                if let success { notice = success }
            } catch { notice = SourceError.message(for: error) }
        }
    }
}

// MARK: - LidarrAlbumRow
private struct LidarrAlbumRow: View {
    let album: Lidarr.Album
    let lidarr: Lidarr
    @State private var cover: UIImage?
    @MainActor private static let covers = NSCache<NSNumber, UIImage>()

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.quaternary)
                if let cover { Image(uiImage: cover).resizable().scaledToFill() }
                else { Image(systemName: "opticaldisc").foregroundStyle(.secondary) }
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(album.title).font(.subheadline).fontWeight(.semibold).lineLimit(2)
                Text(album.artist?.artistName ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text([album.day, album.albumType].compactMap { $0 }.joined(separator: " \u{00B7} "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .task {
            let key = NSNumber(value: album.id)
            if let known = Self.covers.object(forKey: key) { cover = known; return }
            guard let data = try? await lidarr.cover(ofAlbum: album.id), let image = UIImage(data: data) else { return }
            Self.covers.setObject(image, forKey: key)
            cover = image
        }
    }
}
