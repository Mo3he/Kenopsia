import SwiftUI

// MARK: - Lidarr Settings
struct LidarrSettingsView: View {
    /// Called when the user has connected or disconnected Lidarr.
    var onChange: () -> Void = {}
    @State private var address = ""
    @State private var apiKey = ""
    @State private var connected: String?
    @State private var count: Int?
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        Form {
            if let connected {
                Section {
                    Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    LabeledContent("Address", value: connected)
                    if let count { LabeledContent("Artists with a picture", value: count.formatted()) }
                    Button("Disconnect", role: .destructive) {
                        Task {
                            await ArtworkFetchService.shared.disconnectLidarr()
                            self.connected = nil
                            count = nil
                            onChange()
                        }
                    }
                } footer: {
                    Text("Artists that Lidarr has no picture of get one from Wikimedia Commons, if there is one.")
                }
            } else {
                Section {
                    TextField("Address", text: $address, prompt: Text(verbatim: "http://192.168.1.10:8686"))
                        .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                    SecureField("API key", text: $apiKey)
                } footer: {
                    Text("See what your own Lidarr is missing and downloading, add artists and albums to it, and use its artist pictures. The API key is in Lidarr under Settings, General. It stays on this device.")
                }
                Section {
                    Button { Task { await connect() } } label: {
                        if isLoading {
                            ProgressView().frame(maxWidth: .infinity)
                        } else {
                            Text("Connect").frame(maxWidth: .infinity)
                        }
                    }
                    .disabled(address.isEmpty || apiKey.isEmpty || isLoading)
                }
                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red) }
                }
            }
        }
        .navigationTitle("Lidarr")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { connected = Lidarr.saved()?.address }
    }

    private func connect() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let lidarr = Lidarr(address: address, apiKey: apiKey)
        do {
            count = try await ArtworkFetchService.shared.connect(lidarr)
            connected = lidarr.address
            apiKey = ""
            onChange()
        } catch SourceError.authenticationFailed {
            errorMessage = "Lidarr didn\u{2019}t accept the API key. Copy it again from Settings, General."
        } catch {
            errorMessage = SourceError.message(for: error)
        }
    }
}
