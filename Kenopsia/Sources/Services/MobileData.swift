import Foundation
import Network

// MARK: - MobileData
/// What the user allows over mobile data for songs from servers and the cloud.
enum MobileData: String, CaseIterable {
    case original, smaller, wifiOnly

    static let settingKey = "mobileDataMode"
    static var setting: MobileData {
        UserDefaults.standard.string(forKey: settingKey).flatMap(MobileData.init) ?? .original
    }

    var displayName: String {
        switch self {
        case .original: "Original Quality"
        case .smaller:  "Smaller Files"
        case .wifiOnly: "Wi-Fi Only"
        }
    }

    var explanation: String {
        switch self {
        case .original: "Songs from servers and the cloud always download in full quality."
        case .smaller:  "On mobile data, Navidrome and Subsonic servers send smaller MP3 files (192 kbps). Other sources can't do this and send the original. Songs pinned for offline download on Wi-Fi."
        case .wifiOnly: "Songs from servers and the cloud only download on Wi-Fi. Songs already on this device always play. Doesn't affect web radio or Apple Music."
        }
    }

    /// Highest bitrate to ask a Subsonic server for right now, or nil for the original file.
    static var maxBitrateNow: Int? { setting == .smaller && NetworkStatus.shared.isCellular ? 192 : nil }
}

// MARK: - NetworkStatus
/// Knows whether the connection in use is mobile data.
final class NetworkStatus: @unchecked Sendable {
    static let shared = NetworkStatus()
    private let monitor = NWPathMonitor()
    var isCellular: Bool { monitor.currentPath.usesInterfaceType(.cellular) }

    /// Goes up whenever the phone joins or leaves a network, or a VPN goes on or off.
    var changes: Int { lock.withLock { count } }
    private var count = 0
    private let lock = NSLock()

    private init() {
        monitor.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            lock.withLock { self.count += 1 }
        }
        monitor.start(queue: DispatchQueue(label: "net.mohome.kenopsia.network"))
    }
}
