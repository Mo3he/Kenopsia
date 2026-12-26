import SwiftUI
import CryptoKit

// MARK: - SourcesView
struct SourcesView: View {
    @EnvironmentObject var sources: SourceViewModel
    @EnvironmentObject var player: PlayerViewModel
    @State private var isAddingSource = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(sources.sources.filter { $0.kind != .wifiTransfer }) { source in
                    NavigationLink(destination: SourceDetailView(source: source)) {
                        SourceRowView(source: source)
                    }
                }
                .onDelete { offsets in
                    let visible = sources.sources.filter { $0.kind != .wifiTransfer }
                    offsets.forEach { sources.delete(sourceID: visible[$0].id) }
                }
                Section("Wi-Fi Transfer") {
                    WiFiTransferRow()
                }
                Section {
                    NavigationLink { LidarrView() } label: {
                        Label("Lidarr", systemImage: "square.and.arrow.down.on.square")
                    }
                } header: { Text("Music Collection") } footer: {
                    Text("Manage the albums you want with your own Lidarr server.")
                }
            }
            .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
            .navigationTitle("Sources")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { isAddingSource = true } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $isAddingSource) { AddSourceView() }
        }
    }
}

// MARK: - SourceRowView
struct SourceRowView: View {
    let source: MusicSource
    @EnvironmentObject var sources: SourceViewModel
    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(source.kind.tintColor.gradient)
                    .frame(width: 40, height: 40)
                Image(systemName: source.kind.systemImage)
                    .font(.system(size: 18))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(source.displayName).font(.subheadline).fontWeight(.semibold)
                Text(source.kind.displayName).font(.caption).foregroundStyle(.secondary)
                status.font(.caption)
            }
            Spacer()
            if !source.isEnabled {
                Image(systemName: "pause.circle.fill").foregroundStyle(.tertiary).font(.caption)
                    .accessibilityLabel("Turned off")
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// Second line: what the source is doing, what went wrong, or what it holds.
    @ViewBuilder
    private var status: some View {
        switch sources.scanStatus[source.id] {
        case .scanning:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Scanning…").foregroundStyle(.secondary)
            }
        case .failed(let message):
            Text(message).foregroundStyle(.red)
        case nil:
            if let date = source.lastScanDate {
                Text("\(source.trackCount) track\(source.trackCount == 1 ? "" : "s") · scanned \(date, format: .relative(presentation: .named))")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - WiFiTransferRow
struct WiFiTransferRow: View {
    @EnvironmentObject var sources: SourceViewModel
    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.teal.gradient)
                    .frame(width: 40, height: 40)
                Image(systemName: "wifi")
                    .font(.system(size: 18))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Receive Files via Wi-Fi").font(.subheadline).fontWeight(.semibold)
                if sources.wifiTransferActive, let url = sources.wifiTransferURL {
                    Text(url).font(.caption).foregroundStyle(.green)
                } else {
                    Text("Open a browser on the same network to upload").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { sources.wifiTransferActive },
                set: { active in
                    if active { sources.startWiFiTransfer() }
                    else      { sources.stopWiFiTransfer()  }
                }
            ))
            .labelsHidden()
            .accessibilityLabel("Receive Files via Wi-Fi")
        }
        .padding(.vertical, 2)
    }
}

// MARK: - WiFiTransferPasswordRow
struct WiFiTransferPasswordRow: View {
    @EnvironmentObject var sources: SourceViewModel

    private var wifiConfig: WiFiTransferConfig? {
        sources.sources.first(where: { $0.kind == .wifiTransfer }).flatMap {
            if case .wifiTransfer(let c) = $0.config { return c } else { return nil }
        }
    }

    @State private var requiresPassword: Bool = false
    @State private var password: String = ""

    var body: some View {
        Group {
            Toggle("Require Upload Password", isOn: $requiresPassword)
                .onChange(of: requiresPassword) { _, newVal in
                    sources.updateWiFiTransferConfig(requiresPassword: newVal, password: password)
                }
            if requiresPassword {
                SecureField("Upload Password", text: $password)
                    .onSubmit {
                        sources.updateWiFiTransferConfig(requiresPassword: requiresPassword, password: password)
                    }
            }
        }
        .onAppear {
            if let cfg = wifiConfig {
                requiresPassword = cfg.requiresPassword
                password = cfg.requiresPassword
                    ? ((try? KeychainHelper.shared.read(key: cfg.keychainKey)) ?? "")
                    : ""
            }
        }
    }
}

// MARK: - SourceDetailView  (edit existing source)
struct SourceDetailView: View {
    @State var source: MusicSource
    @EnvironmentObject var sources: SourceViewModel
    @EnvironmentObject var player: PlayerViewModel
    @State private var isScanningNow = false
    @State private var scanResult: String?
    @State private var showingFilePicker = false
    @State private var serverScan: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                TextField("Display Name", text: $source.displayName)
                Toggle("Enabled", isOn: $source.isEnabled)
                Toggle("Pin for Offline", isOn: $source.isPinnedOffline)
            }
            configSection
            if source.kind != .wifiTransfer && source.kind != .appleMusic {
                Section {
                    Button {
                        isScanningNow = true
                        sources.scan(source: source) { result in
                            isScanningNow = false; scanResult = result
                        }
                    } label: {
                        if isScanningNow {
                            HStack { ProgressView(); Text("Scanning…").foregroundStyle(.secondary) }
                        } else {
                            Label("Scan Now", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(isScanningNow)
                    if source.config.server != nil, !isScanningNow {
                        Button {
                            isScanningNow = true
                            scanResult = "Your server is looking for new files. This can take a while."
                            serverScan = Task {
                                let result = await sources.scanServer(source)
                                guard !Task.isCancelled else { return }
                                isScanningNow = false; scanResult = result
                            }
                        } label: {
                            Label("Scan Server Now", systemImage: "externaldrive.badge.plus")
                        }
                    }
                    if isScanningNow {
                        Button("Cancel Scan", role: .destructive) {
                            serverScan?.cancel()
                            sources.cancelScan(for: source.id)
                            isScanningNow = false
                            scanResult = "Scan cancelled"
                        }
                        .font(.subheadline)
                    }
                    if let result = scanResult {
                        Text(result).font(.caption).foregroundStyle(.secondary)
                    }
                } footer: {
                    if source.config.server != nil {
                        Text("Kenopsia looks for new music by itself when you open it. Scan Server Now makes your server look for new files first, which only its administrator can do.")
                    }
                }
            }
        }
        .contentMargins(.bottom, player.state.status != .stopped ? MiniPlayerView.clearance : 0, for: .scrollContent)
        .navigationTitle(source.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: source) { _, newSource in sources.update(source: newSource) }
        .fileImporter(isPresented: $showingFilePicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            _ = url.startAccessingSecurityScopedResource()
            if let bookmark = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
                var cfg = LocalSourceConfig()
                if case .local(let old) = source.config { cfg = old }
                cfg.bookmarkData = bookmark
                source.config = .local(cfg)
                sources.update(source: source)
                isScanningNow = true
                sources.scan(source: source) { result in
                    isScanningNow = false; scanResult = result
                }
            }
            url.stopAccessingSecurityScopedResource()
        }
    }

    @ViewBuilder
    private var configSection: some View {
        switch source.config {
        case .local(let cfg):
            Section {
                if cfg.bookmarkData != nil {
                    Label("Folder selected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Text("No folder selected").foregroundStyle(.secondary)
                }
                Button("Choose Folder") { showingFilePicker = true }
                Toggle("Watch for Changes", isOn: Binding(
                    get: { guard case .local(let c) = source.config else { return true }; return c.watchForChanges },
                    set: { v in guard case .local(var c) = source.config else { return }; c.watchForChanges = v; source.config = .local(c) }
                ))
            } header: { Text("Folder") } footer: { Text(LocalSourceConfig.watchExplanation) }
        case .subsonic, .jellyfin:
            Section("Server") {
                TextField("Address", text: subsonicURLBinding, prompt: Text(verbatim: "https://music.example.com"))
                    .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                TextField("Username", text: subsonicUsernameBinding)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                SecureField("Password", text: subsonicPasswordBinding)
            }
            AwayAddressSection(address: Binding(
                get: { source.config.server?.awayURL ?? "" },
                set: { source.config.server?.awayURL = $0.isEmpty ? nil : $0 }
            ), config: source.config.server, isJellyfin: source.kind == .jellyfin)
            Section {
                Toggle("Sync Favourites and Playlists", isOn: Binding(
                    get: { source.config.server?.syncsWithServer != false },
                    set: { source.config.server?.syncsWithServer = $0 }
                ))
            } footer: {
                Text("Hearts and playlists stay the same in Kenopsia and on your server. Changes in either place show up in the other.")
            }
            Section("Security") {
                Toggle(isOn: Binding(
                    get: { source.config.server?.allowsSelfSignedCertificate == true },
                    set: { source.config.server?.allowsSelfSignedCertificate = $0 }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow self-signed certificate")
                        Text("Only for your own server at home. Leave this off for servers on the internet.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        case .nas(let cfg):
            Section("Protocol") {
                Picker("Protocol", selection: nasProtocolBinding) {
                    Text("DLNA / UPnP").tag(NASSourceConfig.NASProtocol.dlna)
                    Text("SMB / Network Drive").tag(NASSourceConfig.NASProtocol.smb)
                }
                .pickerStyle(.segmented)
            }
            if cfg.protocol_ == .dlna {
                Section("Connection") {
                    TextField("192.168.1.100 or hostname (leave blank to auto-discover)", text: nasHostBinding)
                        .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                    HStack {
                        Text("Port"); Spacer()
                        TextField("8200", value: nasPortBinding, format: .number.grouping(.never))
                            .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                    }
                }
                Section {
                    NASFolderPickerSection(source: $source)
                }
            } else {
                Section("Music Folder") {
                    SMBFolderPickerSection(source: $source)
                }
            }
        case .webRadio(let cfg):
            Section("Stations (\(cfg.stations.count))") {
                ForEach(cfg.stations) { station in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(station.name).font(.subheadline)
                        Text(station.streamURL).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .onDelete { offsets in
                    guard case .webRadio(var c) = source.config else { return }
                    c.stations.remove(atOffsets: offsets)
                    source.config = .webRadio(c)
                }
                NavigationLink("Add Station") { AddRadioStationView(source: $source) }
            }
        case .cloud(let cfg):
            Section(cfg.provider.displayName) {
                if cfg.provider == .iCloud {
                    // Added before iCloud sources had a folder: they could never find anything.
                    Text("Choose the iCloud Drive folder that holds your music.")
                        .foregroundStyle(.secondary)
                    Button("Choose Folder") { showingFilePicker = true }
                } else if cfg.isConnected {
                    Label("Key saved", systemImage: "key.fill").foregroundStyle(.secondary)
                    if !cfg.accountID.isEmpty {
                        Text(cfg.accountID).font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Disconnect", role: .destructive) {
                        guard case .cloud(var c) = source.config else { return }
                        c.isConnected = false; c.accountID = ""
                        KeychainHelper.shared.delete(key: c.keychainKey)
                        c.keychainKey = ""
                        source.config = .cloud(c)
                    }
                } else if cfg.provider == .backblaze {
                    LabeledContent("Key ID") {
                        Text(cfg.accountID.isEmpty ? "Not set" : cfg.accountID)
                            .foregroundStyle(cfg.accountID.isEmpty ? .red : .primary)
                    }
                    LabeledContent("App Key") {
                        Text(cfg.keychainKey.isEmpty ? "Not set" : "••••••••")
                            .foregroundStyle(cfg.keychainKey.isEmpty ? .red : .primary)
                    }
                }
            }
        case .wifiTransfer:
            Section("Security") {
                WiFiTransferPasswordRow()
            }
        case .appleMusic:
            AppleMusicDetailSection(source: source)
        }
    }

    private var subsonicURLBinding: Binding<String> {
        Binding(
            get: { source.config.server?.serverURL ?? "" },
            set: { source.config.server?.serverURL = $0 }
        )
    }
    private var subsonicUsernameBinding: Binding<String> {
        Binding(
            get: { source.config.server?.username ?? "" },
            set: { source.config.server?.username = $0 }
        )
    }
    private var subsonicPasswordBinding: Binding<String> {
        Binding(
            get: { guard let c = source.config.server else { return "" }; return (try? KeychainHelper.shared.read(key: c.keychainKey)) ?? "" },
            set: { val in
                guard var c = source.config.server else { return }
                let key = c.keychainKey.isEmpty ? "sub_\(source.id.rawValue)" : c.keychainKey
                try? KeychainHelper.shared.save(key: key, value: val)
                c.keychainKey = key; source.config.server = c
            }
        )
    }
    private var nasHostBinding: Binding<String> {
        Binding(
            get: { guard case .nas(let c) = source.config else { return "" }; return c.host },
            set: { v in guard case .nas(var c) = source.config else { return }; c.host = v; source.config = .nas(c) }
        )
    }
    private var nasPortBinding: Binding<Int> {
        Binding(
            get: { guard case .nas(let c) = source.config else { return 8200 }; return c.port },
            set: { v in guard case .nas(var c) = source.config else { return }; c.port = v; source.config = .nas(c) }
        )
    }
    private var nasProtocolBinding: Binding<NASSourceConfig.NASProtocol> {
        Binding(
            get: { guard case .nas(let c) = source.config else { return .dlna }; return c.protocol_ },
            set: { v in guard case .nas(var c) = source.config else { return }; c.protocol_ = v; source.config = .nas(c) }
        )
    }
}

// MARK: - AddRadioStationView
struct AddRadioStationView: View {
    @Binding var source: MusicSource
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var urlString = ""
    @State private var genre = ""

    var body: some View {
        Form {
            Section("Station Info") {
                TextField("e.g. BBC Radio 6 Music", text: $name)
                TextField("Stream URL (http/https)", text: $urlString)
                    .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                TextField("Genre (optional)", text: $genre)
            }
            Section {
                Text("Paste the direct stream URL. MP3, AAC, HLS and Icecast all work.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Add Station")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save") {
                    guard !name.isEmpty, !urlString.isEmpty else { return }
                    if case .webRadio(var cfg) = source.config {
                        cfg.stations.append(WebRadioSourceConfig.RadioStation(
                            id: UUID(), name: name, streamURL: urlString, genre: genre
                        ))
                        source.config = .webRadio(cfg)
                    }
                    dismiss()
                }
                .disabled(name.isEmpty || urlString.isEmpty)
                .fontWeight(.semibold)
            }
            ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
        }
    }
}

// MARK: - AddSourceView  (step 1 wrapper)
struct AddSourceView: View {
    // Read outside the NavigationStack, so it closes the whole sheet. Inside a pushed
    // screen, dismiss() would only go back one step.
    @Environment(\.dismiss) private var closeSheet
    var body: some View {
        NavigationStack { SourceTypePickerView(onAdded: { closeSheet() }) }
    }
}

// MARK: - SourceTypePickerView  (step 1: choose kind)
struct SourceTypePickerView: View {
    let onAdded: () -> Void
    @Environment(\.dismiss) private var dismiss

    private struct SourceOption: Identifiable {
        var id: MusicSourceKind { kind }
        let kind: MusicSourceKind
        let headline: String
        let detail: String
    }

    private let options: [SourceOption] = [
        .init(kind: .local,      headline: "Music on This Device",  detail: "Play files stored on your iPhone or iPad"),
        .init(kind: .appleMusic, headline: "Apple Music",           detail: "Play from your Apple Music library"),
        .init(kind: .nas,        headline: "NAS / DLNA Server",      detail: "Stream from a home server or network drive"),
        .init(kind: .subsonic,   headline: "Subsonic / Navidrome",   detail: "Self-hosted music server with API access"),
        .init(kind: .jellyfin,   headline: "Jellyfin",               detail: "The music on your Jellyfin server"),
        .init(kind: .webRadio,   headline: "Web Radio",              detail: "Internet radio via stream URL"),
        .init(kind: .cloud,      headline: "Cloud Drive",            detail: "iCloud Drive and Backblaze B2"),
    ]

    var body: some View {
        List(options) { option in
            NavigationLink(destination: AddSourceConfigView(kind: option.kind, onAdded: onAdded)) {
                HStack(spacing: 16) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(option.kind.tintColor.gradient)
                            .frame(width: 50, height: 50)
                        Image(systemName: option.kind.systemImage)
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(option.headline).font(.headline)
                        Text(option.detail).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Add Music Source")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
        }
    }
}

// MARK: - AwayAddressSection
/// A second address for a server, for when the phone isn't at home.
struct AwayAddressSection: View {
    @Binding var address: String
    let config: SubsonicSourceConfig?
    let isJellyfin: Bool
    @State private var isChecking = false
    @State private var results: [(name: String, isWorking: Bool)] = []

    var body: some View {
        Section {
            TextField("Address away from home", text: $address, prompt: Text(verbatim: "https://music.example.com (optional)"))
                .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                .onChange(of: address) { _, _ in results = [] }
            if let config, config.usableAwayURL != nil {
                Button { Task { await check(config) } } label: {
                    if isChecking {
                        HStack { ProgressView(); Text("Checking…").foregroundStyle(.secondary) }
                    } else {
                        Label("Check Both Addresses", systemImage: "network")
                    }
                }
                .disabled(isChecking)
                ForEach(results, id: \.name) { result in
                    Label(result.isWorking ? "\(result.name) address works" : "\(result.name) address doesn\u{2019}t answer from here",
                          systemImage: result.isWorking ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(result.isWorking ? .green : .orange).font(.subheadline)
                }
            }
        } header: { Text("Away From Home") } footer: {
            Text("The address of the same server when you\u{2019}re out, for example over a VPN. Kenopsia uses the first address when it answers, and this one when it doesn\u{2019}t. Leave it empty if one address works everywhere.")
        }
    }

    private func check(_ config: SubsonicSourceConfig) async {
        isChecking = true
        defer { isChecking = false }
        let server = ServerAddress(config: config, session: SubsonicSourceAdapter.makeSession(for: config),
                                   check: isJellyfin ? .jellyfin : .subsonic)
        async let home = server.answers(server.home), away = server.answers(server.away ?? "")
        results = await [("Home", home), ("Away", away)]
    }
}

// MARK: - AddSourceConfigView  (step 2: configure, then add)
struct AddSourceConfigView: View {
    let kind: MusicSourceKind
    let onAdded: () -> Void
    @EnvironmentObject var sources: SourceViewModel

    @State private var displayName = ""

    // Folder picker dispatch (a single .fileImporter handles both kinds;
    // stacking two .fileImporter modifiers on the same view causes one to be
    // silently ignored by SwiftUI).
    private enum FolderPickerTarget { case local, smb }
    @State private var folderPickerTarget: FolderPickerTarget = .local
    // Separate from the target: SwiftUI turns this off before it reports the chosen
    // folder, and the target must still be known at that point.
    @State private var isPickingFolder = false

    // Local
    @State private var localBookmark: Data?
    @State private var localFolderName = ""
    @State private var watchForChanges = true

    // Subsonic
    @State private var subURL = ""
    @State private var subAwayURL = ""
    @State private var subUsername = ""
    @State private var subPassword = ""
    @State private var subAllowsSelfSigned = false

    // NAS
    @State private var nasHost = ""
    @State private var nasPort = 8200
    @State private var nasProtocol: NASSourceConfig.NASProtocol = .dlna
    @State private var nasDiscoveredServers: [URL] = []
    @State private var isDiscovering = false
    @State private var nasBookmark: Data? = nil
    @State private var nasFolderName = ""

    // Cloud
    @State private var cloudProvider: CloudProvider = .iCloud
    @State private var b2AccountID = ""
    @State private var b2AppKey = ""

    // Connection test
    enum ConnectionStatus { case idle, testing, success(String), failure(String) }
    @State private var connectionStatus: ConnectionStatus = .idle

    var body: some View {
        Form {
            Section("Name") {
                TextField(defaultName, text: $displayName)
            }
            configFields
            if isServer || (kind == .nas && nasProtocol == .dlna) {
                testConnectionSection
            }
            Section {
                Button { addSource(); onAdded() } label: {
                    HStack {
                        Spacer()
                        Text("Add \(kind.displayName)").fontWeight(.semibold)
                        Spacer()
                    }
                }
                .disabled(!isValid)
            }
        }
        .navigationTitle("Configure")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $isPickingFolder,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            _ = url.startAccessingSecurityScopedResource()
            let bookmark = try? url.bookmarkData(
                options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil
            )
            switch folderPickerTarget {
            case .local:
                localFolderName = url.lastPathComponent
                localBookmark = bookmark
            case .smb:
                nasFolderName = url.lastPathComponent
                nasBookmark = bookmark
            }
            url.stopAccessingSecurityScopedResource()
        }
    }

    @ViewBuilder
    private var configFields: some View {
        switch kind {
        case .local:
            Section {
                if localBookmark != nil {
                    Label(localFolderName.isEmpty ? "Folder selected" : localFolderName,
                          systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
                Button(localBookmark == nil ? "Choose Folder" : "Change Folder") {
                    pickFolder(for: .local)
                }
                Toggle("Watch for Changes", isOn: $watchForChanges)
            } header: { Text("Folder") } footer: { Text(LocalSourceConfig.watchExplanation) }

        case .subsonic, .jellyfin:
            Section("Server") {
                TextField("Address", text: $subURL, prompt: Text(verbatim: "https://music.example.com"))
                    .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .onChange(of: subURL) { _, _ in connectionStatus = .idle }
                TextField("Username", text: $subUsername)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .onChange(of: subUsername) { _, _ in connectionStatus = .idle }
                SecureField("Password", text: $subPassword)
                    .onChange(of: subPassword) { _, _ in connectionStatus = .idle }
            }
            AwayAddressSection(address: $subAwayURL, config: serverConfig(keychainKey: ""), isJellyfin: kind == .jellyfin)
                .onChange(of: subAwayURL) { _, _ in connectionStatus = .idle }
            Section {
                Toggle("Allow self-signed certificate", isOn: $subAllowsSelfSigned)
                    .onChange(of: subAllowsSelfSigned) { _, _ in connectionStatus = .idle }
            } footer: {
                Text("Only for your own server at home. Leave this off for servers on the internet.")
            }

        case .nas:
            Section("Protocol") {
                Picker("Protocol", selection: $nasProtocol) {
                    Text("DLNA / UPnP").tag(NASSourceConfig.NASProtocol.dlna)
                    Text("SMB / Network Drive").tag(NASSourceConfig.NASProtocol.smb)
                }
                .pickerStyle(.segmented)
            }
            if nasProtocol == .dlna {
                Section("Connection") {
                    TextField("192.168.1.100 or hostname (optional)", text: $nasHost)
                        .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                        .onChange(of: nasHost) { _, _ in connectionStatus = .idle }
                    HStack {
                        Text("Port"); Spacer()
                        TextField("8200", value: $nasPort, format: .number.grouping(.never))
                            .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                    }
                }
                Section {
                    Button {
                        isDiscovering = true
                        nasDiscoveredServers = []
                        Task {
                            let browser = DLNABrowser()
                            nasDiscoveredServers = await browser.discoverServers(timeout: 5)
                            isDiscovering = false
                        }
                    } label: {
                        if isDiscovering {
                            HStack { ProgressView(); Text("Scanning network\u{2026}").foregroundStyle(.secondary) }
                        } else {
                            Label("Scan Network", systemImage: "network")
                        }
                    }
                    .disabled(isDiscovering)
                    ForEach(nasDiscoveredServers, id: \.absoluteString) { url in
                        Button {
                            nasHost = url.host ?? ""
                            nasPort = url.port ?? 8200
                            connectionStatus = .idle
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url.host ?? url.absoluteString).font(.subheadline)
                                Text(url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                } header: {
                    Text("Auto-Discover")
                } footer: {
                    Text("Tap a discovered server to fill in its address, or type it manually above.")
                        .font(.caption)
                }
            } else {
                Section {
                    if nasBookmark != nil {
                        Label(nasFolderName.isEmpty ? "Folder selected" : nasFolderName,
                              systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    Button(nasBookmark == nil ? "Choose Folder" : "Change Folder") {
                        pickFolder(for: .smb)
                    }
                } header: {
                    Text("Music Folder")
                } footer: {
                    Text("First connect to your NAS in the Files app (tap \u{2026} > Connect to Server, enter smb://address), then choose the music folder here.")
                        .font(.caption)
                }
            }

        case .webRadio:
            Section {
                Label(
                    "Add the source first, then open it to add your favourite stations.",
                    systemImage: "info.circle"
                )
                .font(.subheadline).foregroundStyle(.secondary)
            }

        case .cloud:
            Section("Provider") {
                Picker("Service", selection: $cloudProvider) {
                    Text("iCloud Drive").tag(CloudProvider.iCloud)
                    Text("Backblaze B2").tag(CloudProvider.backblaze)
                }
            }
            if cloudProvider == .iCloud {
                Section {
                    if localBookmark != nil {
                        Label(localFolderName.isEmpty ? "Folder selected" : localFolderName,
                              systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    Button(localBookmark == nil ? "Choose Folder" : "Change Folder") {
                        pickFolder(for: .local)
                    }
                } header: {
                    Text("Music Folder")
                } footer: {
                    Text("Pick the iCloud Drive folder that holds your music. Songs that aren't on this device yet download when you play them.")
                }
            } else if cloudProvider == .backblaze {
                Section("Backblaze B2 Credentials") {
                    TextField("Key ID (e.g. 00aabbcc…)", text: $b2AccountID)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    SecureField("Application Key", text: $b2AppKey)
                }
                Section {
                    Text("Find your Key ID and Application Key in the Backblaze B2 console under App Keys.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

        case .wifiTransfer:
            EmptyView()

        case .appleMusic:
            Section {
                Label("Kenopsia will request access to your Apple Music library when you tap Add.", systemImage: "music.note")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var testConnectionSection: some View {
        Section {
            Button {
                Task {
                    if kind == .subsonic { await testSubsonicConnection() }
                    else if kind == .jellyfin { await testJellyfinConnection() }
                    else if kind == .nas { await testNASConnection() }
                }
            } label: {
                if case .testing = connectionStatus {
                    HStack { ProgressView(); Text("Testing…").foregroundStyle(.secondary) }
                } else {
                    Label("Test Connection", systemImage: "network")
                }
            }
            .disabled({
                if case .testing = connectionStatus { return true }
                if isServer { return subURL.isEmpty || subUsername.isEmpty || subPassword.isEmpty }
                if kind == .nas { return nasHost.isEmpty }
                return true
            }())

            switch connectionStatus {
            case .success(let msg):
                Label(msg, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.subheadline)
            case .failure(let msg):
                Label(msg, systemImage: "xmark.circle.fill").foregroundStyle(.red).font(.subheadline)
            default: EmptyView()
            }
        }
    }

    private var isValid: Bool {
        switch kind {
        case .local:        return localBookmark != nil
        case .subsonic, .jellyfin: return !subURL.isEmpty && !subUsername.isEmpty && !subPassword.isEmpty
        case .nas:
            switch nasProtocol {
            case .dlna: return true   // host is optional — SSDP discovers if left empty
            case .smb:  return nasBookmark != nil
            }
        case .webRadio, .wifiTransfer, .appleMusic: return true
        case .cloud:
            switch cloudProvider {
            case .iCloud:    return localBookmark != nil
            case .backblaze: return !b2AccountID.isEmpty && !b2AppKey.isEmpty
            }
        }
    }

    private var isServer: Bool { kind == .subsonic || kind == .jellyfin }

    private var defaultName: String {
        kind == .cloud ? cloudProvider.displayName : kind.defaultDisplayName
    }

    private func pickFolder(for target: FolderPickerTarget) {
        folderPickerTarget = target
        isPickingFolder = true
    }

    private func addSource() {
        let name = displayName.isEmpty ? defaultName : displayName
        let config: MusicSourceConfig
        switch kind {
        case .local:
            config = .local(LocalSourceConfig(bookmarkData: localBookmark, watchForChanges: watchForChanges))
        case .subsonic, .jellyfin:
            let key = "sub_\(UUID().uuidString)"
            try? KeychainHelper.shared.save(key: key, value: subPassword)
            let server = serverConfig(keychainKey: key)
            config = kind == .jellyfin ? .jellyfin(server) : .subsonic(server)
        case .nas:
            var nasCfg = NASSourceConfig()
            nasCfg.host = nasHost
            nasCfg.port = nasPort
            nasCfg.protocol_ = nasProtocol
            if nasProtocol == .smb {
                nasCfg.smbBookmarkData = nasBookmark
                nasCfg.smbFolderName = nasFolderName
            }
            config = .nas(nasCfg)
        case .webRadio:
            config = .webRadio(WebRadioSourceConfig(stations: []))
        case .cloud:
            var cfg = CloudSourceConfig(provider: cloudProvider)
            switch cloudProvider {
            case .iCloud:
                // iOS only lets an app read the iCloud Drive folders the user picks, so
                // this is a chosen folder like any other.
                config = .local(LocalSourceConfig(bookmarkData: localBookmark))
            case .backblaze:
                let key = "b2_\(UUID().uuidString)"
                try? KeychainHelper.shared.save(key: key, value: b2AppKey)
                cfg.accountID = b2AccountID
                cfg.keychainKey = key
                cfg.isConnected = true
                config = .cloud(cfg)
            }
        case .wifiTransfer:
            config = .wifiTransfer(WiFiTransferConfig())
        case .appleMusic:
            config = .appleMusic(AppleMusicSourceConfig())
        }
        let newSource = MusicSource(kind: kind, displayName: name, config: config)
        sources.add(source: newSource)
        // Kick off authorisation + initial library scan for Apple Music.
        if kind == .appleMusic {
            Task { await sources.connectAppleMusic(source: newSource) }
        }
    }

    private func serverConfig(keychainKey: String) -> SubsonicSourceConfig {
        SubsonicSourceConfig(
            serverURL: subURL.trimmingCharacters(in: .whitespacesAndNewlines),
            username: subUsername,
            keychainKey: keychainKey,
            allowsSelfSignedCertificate: subAllowsSelfSigned,
            awayURL: subAwayURL.isEmpty ? nil : subAwayURL
        )
    }

    // MARK: - Network tests

    private func testJellyfinConnection() async {
        connectionStatus = .testing
        do {
            let adapter = JellyfinSourceAdapter(sourceID: MusicSourceID(), config: serverConfig(keychainKey: ""),
                                                password: subPassword)
            let count = try await adapter.testSignIn()
            connectionStatus = count > 0
                ? .success("Connected, \(count) \(count == 1 ? "song" : "songs")")
                : .failure("Connected, but this user can\u{2019}t see any music. Add a music library in Jellyfin first.")
        } catch {
            connectionStatus = .failure(SourceError.message(for: error))
        }
    }

    private func testSubsonicConnection() async {
        connectionStatus = .testing
        // Test the same way the source will connect, self-signed setting included.
        let config = serverConfig(keychainKey: "")
        let session = SubsonicSourceAdapter.makeSession(for: config)
        let address = await ServerAddress(config: config, session: session, check: .subsonic).current()
        guard var comps = URLComponents(string: address) else {
            connectionStatus = .failure("Invalid URL"); return
        }
        // Preserve any existing base path for reverse-proxy servers (e.g. example.com/music).
        let base = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = (base == "/" ? "" : base) + "/rest/ping.view"
        let salt = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let token = Insecure.MD5.hash(data: Data((subPassword + salt).utf8))
            .map { String(format: "%02x", $0) }.joined()
        comps.queryItems = [
            URLQueryItem(name: "u", value: subUsername),
            URLQueryItem(name: "t", value: token),
            URLQueryItem(name: "s", value: salt),
            URLQueryItem(name: "v", value: "1.16.1"),
            URLQueryItem(name: "c", value: "Kenopsia"),
            URLQueryItem(name: "f", value: "json"),
        ]
        guard let url = comps.url else { connectionStatus = .failure("Could not build request URL"); return }
        do {
            let (data, response) = try await session.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                connectionStatus = .failure(SourceError.serverError(status: status).localizedDescription); return
            }
            struct Ping: Decodable {
                struct Body: Decodable { let status: String; let version: String }
                let subsonicResponse: Body
                enum CodingKeys: String, CodingKey { case subsonicResponse = "subsonic-response" }
            }
            if let p = try? JSONDecoder().decode(Ping.self, from: data), p.subsonicResponse.status == "ok" {
                connectionStatus = .success("Connected")
            } else {
                connectionStatus = .failure("Wrong username or password")
            }
        } catch {
            connectionStatus = .failure(SourceError.message(for: error))
        }
    }

    private func testNASConnection() async {
        connectionStatus = .testing
        // First attempt SSDP — it returns the canonical LOCATION URL (correct path).
        let browser = DLNABrowser()
        let discovered = await browser.discoverServers(timeout: 3)
        let hostMatch = nasHost.isEmpty ? discovered.first : discovered.first(where: { $0.host == nasHost })
        if let match = hostMatch {
            do {
                let (_, response) = try await URLSession.shared.data(from: match)
                if let http = response as? HTTPURLResponse, http.statusCode < 400 {
                    connectionStatus = .success("Server reachable (\(match.lastPathComponent))")
                    return
                }
            } catch { }
        }
        // SSDP not available or no match — try well-known description paths.
        guard !nasHost.isEmpty else {
            connectionStatus = .failure("No servers found via SSDP. Type a host address manually.")
            return
        }
        let paths = ["/rootDesc.xml", "/description.xml", "/DeviceDescription.xml"]
        for path in paths {
            guard let url = URL(string: "http://\(nasHost):\(nasPort)\(path)") else { continue }
            do {
                let (_, response) = try await URLSession.shared.data(from: url)
                if let http = response as? HTTPURLResponse, http.statusCode < 400 {
                    connectionStatus = .success("Server reachable at \(path)")
                    return
                }
            } catch { }
        }
        connectionStatus = .failure("Cannot reach \(nasHost):\(nasPort) \u{2014} check host and port")
    }
}

// MARK: - MusicSourceKind UI helpers
extension MusicSourceKind {
    var tintColor: Color {
        switch self {
        case .local:        .blue
        case .nas:          .indigo
        case .subsonic:     .purple
        case .jellyfin:     .green
        case .webRadio:     .orange
        case .cloud:        .cyan
        case .wifiTransfer: .teal
        case .appleMusic:   .pink
        }
    }

    var defaultDisplayName: String {
        switch self {
        case .local:        UIDevice.current.userInterfaceIdiom == .pad ? "On This iPad" : "On This iPhone"
        case .nas:          "My NAS"
        case .subsonic:     "Navidrome"
        case .jellyfin:     "Jellyfin"
        case .webRadio:     "Web Radio"
        case .cloud:        "Cloud Drive"
        case .wifiTransfer: "Wi-Fi Transfer"
        case .appleMusic:   "Apple Music"
        }
    }
}

// MARK: - AppleMusicDetailSection
/// Shown in SourceDetailView for an Apple Music source. Displays authorisation
/// status and a button to re-sync the library.
struct AppleMusicDetailSection: View {
    let source: MusicSource
    @EnvironmentObject var sources: SourceViewModel
    @State private var isSyncing = false
    @State private var syncResult: String?

    private var config: AppleMusicSourceConfig? {
        guard case .appleMusic(let c) = source.config else { return nil }
        return c
    }

    var body: some View {
        Section("Apple Music") {
            LabeledContent("Status") {
                if config?.isAuthorised == true {
                    Label("Authorised", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("Not authorised", systemImage: "xmark.circle.fill")
                        .foregroundStyle(.red)
                }
            }
            if let count = config?.lastFetchedCount, count > 0 {
                LabeledContent("Songs in library") {
                    Text("\(count)")
                }
            }
        }
        Section {
            Button {
                isSyncing = true
                Task {
                    await sources.connectAppleMusic(source: source)
                    isSyncing = false
                    syncResult = config?.isAuthorised == true ? "Library synced" : "Authorisation denied"
                }
            } label: {
                if isSyncing {
                    HStack { ProgressView(); Text("Syncing library…").foregroundStyle(.secondary) }
                } else {
                    Label("Sync Library Now", systemImage: "arrow.clockwise")
                }
            }
            .disabled(isSyncing)
            if let result = syncResult {
                Text(result).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - NASFolderPickerSection
/// Lets the user drill into DLNA containers and choose a folder to scan.
struct NASFolderPickerSection: View {
    @Binding var source: MusicSource
    @EnvironmentObject var sources: SourceViewModel
    @State private var showingPicker = false
    @State private var containers: [DLNAItem] = []
    @State private var isLoading = false
    @State private var currentParent = "0"
    @State private var breadcrumb: [(id: String, name: String)] = [("0", "Root")]
    @State private var error: String?

    private var config: NASSourceConfig? {
        guard case .nas(let c) = source.config else { return nil }
        return c
    }

    var body: some View {
        if let cfg = config, !cfg.browseRootName.isEmpty {
            LabeledContent("Selected") {
                Text(cfg.browseRootName)
            }
        }
        Button(config?.browseRootName.isEmpty != false ? "Choose Folder" : "Change Folder") {
            currentParent = "0"
            breadcrumb = [("0", "Root")]
            containers = []
            error = nil
            showingPicker = true
            loadContainers(parentID: "0")
        }
        .sheet(isPresented: $showingPicker) {
            NavigationStack {
                folderList
                    .navigationTitle("Select Folder")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Cancel") { showingPicker = false }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Use This Folder") { selectCurrent() }
                                .fontWeight(.semibold)
                        }
                    }
            }
        }
        if config?.browseRoot != "0" && config?.browseRoot.isEmpty == false {
            Button("Reset to Root") {
                guard case .nas(var c) = source.config else { return }
                c.browseRoot = "0"
                c.browseRootName = ""
                source.config = .nas(c)
            }
            .foregroundStyle(.red)
        }
    }

    private var folderList: some View {
        List {
            if breadcrumb.count > 1 {
                Button {
                    breadcrumb.removeLast()
                    let parent = breadcrumb.last?.id ?? "0"
                    currentParent = parent
                    loadContainers(parentID: parent)
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
            }
            if isLoading {
                HStack { ProgressView(); Text("Loading...").foregroundStyle(.secondary) }
            } else if let err = error {
                Text(err).foregroundStyle(.red).font(.caption)
            } else if containers.isEmpty {
                Text("No subfolders").foregroundStyle(.secondary)
            } else {
                ForEach(containers, id: \.id) { container in
                    Button {
                        currentParent = container.id
                        breadcrumb.append((container.id, container.title))
                        loadContainers(parentID: container.id)
                    } label: {
                        Label(container.title, systemImage: "folder")
                    }
                    .foregroundStyle(.primary)
                }
            }
        }
    }

    private func selectCurrent() {
        guard case .nas(var c) = source.config else { return }
        c.browseRoot = currentParent
        c.browseRootName = breadcrumb.last?.name ?? "Root"
        source.config = .nas(c)
        showingPicker = false
        containers = []
        error = nil
    }

    private func loadContainers(parentID: String) {
        isLoading = true
        error = nil
        containers = []
        Task {
            guard let adapter = await sources.resolver(for: source.id) as? NASSourceAdapter else {
                error = "NAS adapter not available. Save connection settings first."
                isLoading = false
                return
            }
            do {
                containers = try await adapter.listContainers(parentID: parentID)
                isLoading = false
            } catch {
                self.error = SourceError.message(for: error)
                isLoading = false
            }
        }
    }
}

// MARK: - SMBFolderPickerSection
/// Lets the user pick a folder on an SMB share that is already connected in the Files app.
struct SMBFolderPickerSection: View {
    @Binding var source: MusicSource
    @State private var showingPicker = false

    private var config: NASSourceConfig? {
        guard case .nas(let c) = source.config else { return nil }
        return c
    }

    var body: some View {
        Group {
            if let cfg = config, !cfg.smbFolderName.isEmpty {
                LabeledContent("Selected") { Text(cfg.smbFolderName) }
            }
            Button(config?.smbFolderName.isEmpty != false ? "Choose Folder" : "Change Folder") {
                showingPicker = true
            }
            if config?.smbFolderName.isEmpty == false {
                Button("Reset to None", role: .destructive) {
                    guard case .nas(var c) = source.config else { return }
                    c.smbBookmarkData = nil
                    c.smbFolderName = ""
                    source.config = .nas(c)
                }
            }
        }
        .fileImporter(
            isPresented: $showingPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            _ = url.startAccessingSecurityScopedResource()
            let name = url.lastPathComponent
            let bookmark = try? url.bookmarkData(
                options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil
            )
            url.stopAccessingSecurityScopedResource()
            guard case .nas(var c) = source.config else { return }
            c.smbBookmarkData = bookmark
            c.smbFolderName = name
            source.config = .nas(c)
        }
    }
}
