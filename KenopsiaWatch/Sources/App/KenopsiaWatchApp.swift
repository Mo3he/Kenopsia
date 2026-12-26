import SwiftUI

@main
struct KenopsiaWatchApp: App {
    @StateObject private var phone = PhoneConnectivityService.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if DEBUG
        if CommandLine.arguments.contains("--demo-mode") {
            PhoneConnectivityService.shared.showDemo()
            return
        }
        #endif
        PhoneConnectivityService.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(phone)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { phone.refresh() }
        }
    }
}

extension Color {
    static let kenopsiaCyan = Color(red: 0, green: 0.85, blue: 0.90)
}
