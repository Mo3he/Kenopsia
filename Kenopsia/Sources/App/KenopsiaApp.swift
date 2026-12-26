import SwiftUI
import WatchConnectivity

@main
struct KenopsiaApp: App {
    @StateObject private var player = PlayerViewModel()
    @StateObject private var library = LibraryViewModel()
    @StateObject private var sources: SourceViewModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var openMessage: FileOpener.Message?
    @AppStorage("hasLaunchedBefore") private var hasLaunchedBefore = false

    init() {
        // Must be called before PlaybackService or any view accesses
        // ChromecastService.shared, so that GCKCastContext is configured first.
        #if canImport(GoogleCast)
        ChromecastService.setup()
        #endif
        // Both right away, not with the first screen: CarPlay and the Watch can start the app
        // without one, and playing from a server or a chosen folder needs the sources.
        let sources = SourceViewModel()
        _sources = StateObject(wrappedValue: sources)
        WatchConnectivityService.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .modifier(NewPlaylistPrompt(library: library, sources: sources))
                .environmentObject(player)
                .environmentObject(player.clock)
                .environmentObject(library)
                .environmentObject(sources)
                .sheet(isPresented: Binding(
                    get: {
                        #if DEBUG
                        return !hasLaunchedBefore && !DemoDataProvider.isActive
                        #else
                        return !hasLaunchedBefore
                        #endif
                    },
                    set: { if !$0 { hasLaunchedBefore = true } }
                )) {
                    OnboardingView()
                        .environmentObject(sources)
                        .environmentObject(player)
                .environmentObject(player.clock)
                        .interactiveDismissDisabled()
                }
                .onOpenURL { url in
                    Task { openMessage = await FileOpener.open(url, sources: sources) }
                }
                .alert(openMessage?.title ?? "", isPresented: Binding(
                    get: { openMessage != nil }, set: { if !$0 { openMessage = nil } }
                )) {} message: { Text(openMessage?.text ?? "") }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active { sources.checkForChanges() }
                    // Siri only recognises playlist names it has been told about.
                    if phase == .background { KenopsiaShortcuts.updateAppShortcutParameters() }
                }
                .task { await activateDemoModeIfNeeded() }
        }
    }

    @MainActor
    private func activateDemoModeIfNeeded() async {
#if DEBUG
        guard DemoDataProvider.isActive else { return }
        // Brief yield so the SwiftUI layout pass completes before we inject data.
        try? await Task.sleep(for: .milliseconds(300))
        DemoDataProvider.load()
#endif
    }
}
