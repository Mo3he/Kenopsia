import SwiftUI
import PhotosUI

// MARK: - ArtworkFixerView
/// Scans the library for tracks with missing or low-resolution artwork
/// and queues up auto-fetch replacements in one pass.
/// Manual override: tap any row to pick replacement art yourself.
struct ArtworkFixerView: View {
    @Environment(\.kAccent) private var accent
    @EnvironmentObject var library: LibraryViewModel
    @State private var problems: [ArtworkProblem] = []
    @State private var isScanning = false
    @State private var isFixingAll = false
    @State private var fixProgress: Double = 0
    @State private var fixStatus: String = ""
    @State private var selectedAlbum: Album?

    private let minResolution: CGFloat = 500

    var body: some View {
        Group {
            if isScanning {
                ProgressView("Scanning artwork...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if problems.isEmpty {
                ContentUnavailableView(
                    "All Good",
                    systemImage: "checkmark.seal.fill",
                    description: Text("Every album has high-quality artwork.")
                )
            } else {
                problemList
            }
        }
        .navigationTitle("Artwork Fixer")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Fix All") { Task { await fixAll() } }
                    .disabled(problems.isEmpty || isFixingAll)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await scan() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isScanning || isFixingAll)
            }
        }
        .overlay(alignment: .bottom) {
            if isFixingAll {
                VStack(spacing: 8) {
                    ProgressView(value: fixProgress)
                    Text(fixStatus.isEmpty
                         ? "Fetching artwork… \(Int(fixProgress * 100))%"
                         : fixStatus)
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
        .task { await scan() }
    }

    private var problemList: some View {
        List(problems) { problem in
            ArtworkProblemRow(problem: problem) { album in
                selectedAlbum = album
            }
            .swipeActions(edge: .trailing) {
                Button("Auto-Fix") {
                    Task { await autoFix(id: problem.id) }
                }
                .tint(accent)
                .disabled(isFixingAll)
            }
        }
        .sheet(item: $selectedAlbum) { album in
            CoverPicker(album: album) {
                problems.removeAll { $0.album.id == album.id }
            }
        }
    }

    // MARK: - Scan
    private func scan() async {
        await MainActor.run { isScanning = true }
        let albums = await MainActor.run { library.albums }
        var found: [ArtworkProblem] = []
        // autoreleasepool per album so any transient ImageIO allocations are
        // released as we go rather than piling up until the loop ends. With a
        // 6000-track library this loop runs several hundred times.
        for album in albums {
            autoreleasepool {
                if let p = checkArtwork(album: album) { found.append(p) }
            }
        }
        let sorted = found.sorted { $0.severity.sortPriority > $1.severity.sortPriority }
        await MainActor.run {
            problems = sorted
            isScanning = false
        }
    }

    private func checkArtwork(album: Album) -> ArtworkProblem? {
        guard let key = album.artworkCacheKey else {
            return ArtworkProblem(album: album, severity: .missing)
        }
        // Read the dimensions from the file header. Decoding the image here
        // (fullImage) allocates ~4 MB per album and kills large libraries.
        guard let size = ArtworkCache.shared.pixelSize(forKey: key) else {
            return ArtworkProblem(album: album, severity: .missing)
        }
        if size.width < minResolution || size.height < minResolution {
            return ArtworkProblem(
                album: album,
                severity: .lowResolution(width: Int(size.width), height: Int(size.height))
            )
        }
        return nil
    }

    // MARK: - Fix
    /// Single-row fix. Updates status in-place so the row reflects what's
    /// happening, and removes the row on success after a brief delay.
    private func autoFix(id: UUID) async {
        guard let idx = problems.firstIndex(where: { $0.id == id }) else { return }
        let album = problems[idx].album
        problems[idx].status = .fetching
        // A small cover stays until there is a bigger one.
        var width: CGFloat = 0
        if case .lowResolution(let current, _) = problems[idx].severity { width = CGFloat(current) }
        let outcome = await ArtworkApplier.fetchAndApply(album: album, library: library, minimumWidth: width)
        if let i = problems.firstIndex(where: { $0.id == id }) {
            if outcome == .found {
                problems[i].status = .applied
                try? await Task.sleep(nanoseconds: 700_000_000)
                problems.removeAll { $0.id == id }
            } else {
                problems[i].status = outcome == .unavailable ? .unreachable : .notFound
            }
        }
    }

    private func fix(_ ids: [UUID]) async {
        for (i, id) in ids.enumerated() {
            if let p = problems.first(where: { $0.id == id }) {
                fixStatus = "\(i + 1) of \(ids.count): \(p.album.title)"
            }
            await autoFix(id: id)
            fixProgress = Double(i + 1) / Double(ids.count)
        }
    }

    private func fixAll() async {
        isFixingAll = true
        fixProgress = 0
        // Snapshot the IDs so we don't iterate over rows being removed mid-flight.
        let ids = problems.filter { [.pending, .notFound, .unreachable].contains($0.status) }.map { $0.id }
        await fix(ids)
        // The services are often only busy for a moment.
        await fix(problems.filter { $0.status == .unreachable }.map { $0.id })
        fixStatus = "Done."
        try? await Task.sleep(nanoseconds: 600_000_000)
        isFixingAll = false
        fixStatus = ""
    }
}

// MARK: - ArtworkApplier
/// Shared helper that fetches artwork for an album and stamps the key onto every
/// track. Used by both ArtworkFixerView and the per-album fix in AlbumDetailView.
enum ArtworkApplier {
    @discardableResult
    static func fetchAndApply(album: Album, library: LibraryViewModel,
                              minimumWidth: CGFloat = 0) async -> ArtworkFetchService.Outcome {
        let key = key(for: album)
        // A cover that's there but wrong probably came from the server, so then look elsewhere.
        let askServer = minimumWidth > 0 || !ArtworkCache.shared.hasArtwork(forKey: key)
        let source = await MainActor.run {
            askServer ? album.trackIDs.first.flatMap { library.track(for: $0)?.source } : nil
        }
        let outcome = await ArtworkFetchService.shared.fetch(
            artist: album.artist, album: album.title, cacheKey: key, isUrgent: true,
            minimumWidth: minimumWidth, source: source)
        if outcome == .found { await use(key, for: album, library: library) }
        return outcome
    }

    static func apply(_ imageData: Data, to album: Album, library: LibraryViewModel) async {
        let key = key(for: album)
        ArtworkCache.shared.store(imageData: imageData, forKey: key)
        await use(key, for: album, library: library)
    }

    private static func key(for album: Album) -> String {
        album.artworkCacheKey ?? ArtworkFetchService.generateCacheKey(artist: album.artist, album: album.title)
    }

    @MainActor private static func use(_ key: String, for album: Album, library: LibraryViewModel) {
        if album.artworkCacheKey != key { library.setArtworkCacheKey(key, forAlbumID: album.id) }
    }
}

// MARK: - ArtworkProblem
struct ArtworkProblem: Identifiable {
    let id = UUID()
    let album: Album
    let severity: Severity
    var status: Status = .pending

    enum Status: Equatable {
        case pending
        case fetching
        case applied
        case notFound
        case unreachable
        case error(String)
    }

    enum Severity {
        case missing
        case lowResolution(width: Int, height: Int)

        var sortPriority: Int {
            switch self {
            case .missing:         return 2
            case .lowResolution:   return 1
            }
        }

        var label: String {
            switch self {
            case .missing:          "Missing"
            case .lowResolution:    "Low Resolution"
            }
        }

        var color: Color {
            switch self {
            case .missing:         .red
            case .lowResolution:   .orange
            }
        }
    }
}

// MARK: - ArtworkProblemRow
struct ArtworkProblemRow: View {
    @Environment(\.kAccent) private var accent
    let problem: ArtworkProblem
    let onTap: (Album) -> Void

    var body: some View {
        HStack(spacing: 12) {
            MiniArtworkView(cacheKey: problem.album.artworkCacheKey)

            VStack(alignment: .leading, spacing: 2) {
                Text(problem.album.title)
                    .font(.subheadline.bold())
                    .lineLimit(1)
                Text(problem.album.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                statusLine
            }
            Spacer()
            trailingControl
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var statusLine: some View {
        switch problem.status {
        case .pending:
            HStack(spacing: 4) {
                Circle()
                    .fill(problem.severity.color)
                    .frame(width: 6, height: 6)
                Text(severityDetail)
                    .font(.caption2)
                    .foregroundStyle(problem.severity.color)
            }
        case .fetching:
            Label("Fetching…", systemImage: "arrow.down.circle")
                .font(.caption2).foregroundStyle(.secondary)
        case .applied:
            Label("Applied", systemImage: "checkmark.circle.fill")
                .font(.caption2).foregroundStyle(.green)
        case .notFound:
            Label("Not found. Tap the picture to choose one", systemImage: "questionmark.circle")
                .font(.caption2).foregroundStyle(.orange)
        case .unreachable:
            Label("No answer from the cover services. Try again later", systemImage: "wifi.exclamationmark")
                .font(.caption2).foregroundStyle(.orange)
        case .error(let msg):
            Text(msg).font(.caption2).foregroundStyle(.red).lineLimit(2)
        }
    }

    @ViewBuilder
    private var trailingControl: some View {
        switch problem.status {
        case .fetching:
            ProgressView().scaleEffect(0.7)
        case .applied:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        default:
            Button {
                onTap(problem.album)
            } label: {
                Image(systemName: "photo.badge.plus")
                    .foregroundStyle(accent)
            }
            .buttonStyle(.plain)
        }
    }

    private var severityDetail: String {
        switch problem.severity {
        case .missing:
            return "No artwork"
        case .lowResolution(let w, let h):
            return "\(w)×\(h)px, below the 500px minimum"
        }
    }
}

// MARK: - CoverPicker
/// Covers found online for any words, or a picture from Photos.
struct CoverPicker: View {
    let album: Album
    var onChosen: () -> Void = {}

    @EnvironmentObject private var library: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var words = ""
    @State private var covers: [CoverChoice] = []
    @State private var state = SearchState.searching
    @State private var saving: CoverChoice.ID?
    @State private var saveFailed = false
    @State private var photo: PhotosPickerItem?
    /// Changes with each search, so the one before stops.
    @State private var search = 0

    private enum SearchState { case searching, done, failed }

    var body: some View {
        NavigationStack {
            ScrollView {
                switch state {
                case .searching:
                    ProgressView().padding(.top, 60)
                case .failed:
                    ContentUnavailableView("No Answer", systemImage: "wifi.exclamationmark",
                                           description: Text("Check your connection, or try again in a minute."))
                case .done where covers.isEmpty:
                    ContentUnavailableView("Nothing Found", systemImage: "photo",
                                           description: Text("Try fewer words, or choose a picture from Photos."))
                case .done:
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 14, alignment: .top)], spacing: 16) {
                        ForEach(covers) { cover in
                            Button { Task { await use(cover) } } label: { cell(cover) }
                                .buttonStyle(.plain)
                                .disabled(saving != nil)
                        }
                    }
                    .padding(20)
                }
            }
            .searchable(text: $words, placement: .navigationBarDrawer(displayMode: .always), prompt: "Artist and album")
            .onSubmit(of: .search) { search += 1 }
            .navigationTitle("Choose a Cover")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    PhotosPicker(selection: $photo, matching: .images) {
                        Label("Choose from Photos", systemImage: "photo.on.rectangle")
                    }
                }
            }
            .alert("Couldn't Get This Cover", isPresented: $saveFailed) {} message: {
                Text("Try again, or choose another one.")
            }
        }
        .onAppear {
            guard words.isEmpty else { return }
            let title = AlbumTitle(album.title)
            let artist = AlbumMatch.isRealArtist(album.artist) ? AlbumMatch.mainArtist(album.artist) : ""
            words = [artist, title.name].filter { !$0.isEmpty }.joined(separator: " ")
            search += 1
        }
        .task(id: search) { if search > 0 { await find() } }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), UIImage(data: data) != nil {
                    await finish(with: data)
                } else {
                    saveFailed = true
                }
                photo = nil
            }
        }
    }

    private func cell(_ cover: CoverChoice) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            AsyncImage(url: cover.thumbnail) { $0.resizable().scaledToFit() } placeholder: {
                Color.primary.opacity(0.08)
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            // White covers would have no edge.
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12)) }
            .overlay { if saving == cover.id { ProgressView().controlSize(.large) } }
            Text(cover.title).font(.caption.bold()).lineLimit(2)
            Text(cover.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func find() async {
        state = .searching
        do {
            let found = try await ArtworkFetchService.shared.covers(for: words)
            guard !Task.isCancelled else { return }
            covers = found
            state = .done
        } catch {
            if !Task.isCancelled { state = .failed }
        }
    }

    private func use(_ cover: CoverChoice) async {
        saving = cover.id
        defer { saving = nil }
        guard let data = try? await ArtworkFetchService.shared.download(cover), UIImage(data: data) != nil else {
            saveFailed = true
            return
        }
        await finish(with: data)
    }

    private func finish(with data: Data) async {
        await ArtworkApplier.apply(data, to: album, library: library)
        onChosen()
        dismiss()
    }
}
