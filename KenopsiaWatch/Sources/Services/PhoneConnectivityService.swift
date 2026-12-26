import Foundation
import WatchConnectivity
import WatchKit

// MARK: - PhoneConnectivityService
/// Watch side of the link to the iPhone: holds the player's state, sends commands and asks
/// for lists from the library.
@MainActor
final class PhoneConnectivityService: NSObject, ObservableObject {
    static let shared = PhoneConnectivityService()

    @Published private(set) var status = "stopped"
    @Published private(set) var durationSeconds: Double = 0
    @Published private(set) var title = ""
    @Published private(set) var artist = ""
    @Published private(set) var album = ""
    @Published private(set) var artworkData: Data?
    @Published private(set) var isFavourite = false
    @Published private(set) var isShuffled = false
    @Published private(set) var repeatMode = "off"
    /// Why the current song can't play, from the phone.
    @Published private(set) var playbackError = ""
    /// Changes when Up Next does.
    @Published private(set) var queueVersion = 0
    /// The last thing we asked didn't reach the phone.
    @Published private(set) var isDisconnected = false

    private var position: Double = 0
    private var positionDate = Date()
    private var lastSentAt: Double = 0
    private var isDemo = false

    var isPlaying: Bool { status == "playing" }
    var isLoading: Bool { status == "buffering" }
    var hasSong: Bool { !title.isEmpty }

    /// The phone only reports changes; in between, the Watch counts on.
    func position(at date: Date) -> Double {
        let now = position + (isPlaying ? max(0, date.timeIntervalSince(positionDate)) : 0)
        return durationSeconds > 0 ? min(now, durationSeconds) : now
    }

    // MARK: - Talking to the phone

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func refresh() {
        guard !isDemo, WCSession.default.activationState == .activated else { return }
        Task { try? await ask(.state) }
    }

    /// Runs a command on the phone, with a tap on the wrist to say how it went.
    func send(_ command: WatchLink.Command, _ extras: [String: Any] = [:]) {
        if command == .togglePlayPause, hasSong { toggleAtOnce() }
        Task {
            do {
                let reply = try await ask(command, extras)
                WKInterfaceDevice.current().play(reply["failed"] == nil ? .click : .failure)
            } catch {
                WKInterfaceDevice.current().play(.failure)
            }
        }
    }

    func play(_ list: WatchList, song: String? = nil, shuffle: Bool = false) {
        guard let request = try? JSONEncoder().encode(WatchPlayRequest(list: list, songID: song, shuffle: shuffle)) else { return }
        send(.play, ["request": request])
    }

    func page(of list: WatchList, from offset: Int) async throws -> WatchPage {
        #if DEBUG
        if isDemo { return Self.demoPage(list) }
        #endif
        let reply = try await ask(.browse, ["list": try JSONEncoder().encode(list), "offset": offset])
        guard let data = reply["page"] as? Data else { throw URLError(.cannotParseResponse) }
        return try JSONDecoder().decode(WatchPage.self, from: data)
    }

    /// Sending wakes the iPhone app if it isn't running, so there's no need to check first.
    @discardableResult
    private func ask(_ command: WatchLink.Command, _ extras: [String: Any] = [:]) async throws -> [String: Any] {
        if isDemo { return [:] }
        // Right after a start the link needs a moment; asking too early fails at once.
        for _ in 0..<20 where WCSession.default.activationState != .activated {
            try await Task.sleep(for: .milliseconds(200))
        }
        var message = extras
        message["command"] = command.rawValue
        do {
            let reply: [String: Any] = try await withCheckedThrowingContinuation { continuation in
                WCSession.default.sendMessage(message,
                                              replyHandler: { continuation.resume(returning: $0) },
                                              errorHandler: { continuation.resume(throwing: $0) })
            }
            isDisconnected = false
            apply(reply)
            return reply
        } catch {
            isDisconnected = true
            // Undo a guess the phone never heard about.
            apply(WCSession.default.receivedApplicationContext, evenIfOlder: true)
            throw error
        }
    }

    private func toggleAtOnce() {
        position = position(at: Date())
        positionDate = Date()
        status = isPlaying ? "paused" : "playing"
    }

    fileprivate func apply(_ state: [String: Any], evenIfOlder: Bool = false) {
        guard let newStatus = state["status"] as? String else { return }
        // A message and the context carry the same news and can arrive in either order.
        let sentAt = state["sentAt"] as? Double ?? 0
        guard evenIfOlder || sentAt >= lastSentAt else { return }
        lastSentAt = sentAt
        position = state["position"] as? Double ?? 0
        positionDate = sentAt > 0 ? min(Date(timeIntervalSince1970: sentAt), Date()) : Date()
        func set<T: Equatable>(_ path: ReferenceWritableKeyPath<PhoneConnectivityService, T>, _ value: T) {
            if self[keyPath: path] != value { self[keyPath: path] = value }
        }
        set(\.status, newStatus)
        set(\.durationSeconds, state["duration"] as? Double ?? 0)
        set(\.title, state["title"] as? String ?? "")
        set(\.artist, state["artist"] as? String ?? "")
        set(\.album, state["album"] as? String ?? "")
        set(\.artworkData, state["artwork"] as? Data)
        set(\.isFavourite, state["favourite"] as? Bool ?? false)
        set(\.isShuffled, state["shuffle"] as? Bool ?? false)
        set(\.repeatMode, state["repeat"] as? String ?? "off")
        set(\.playbackError, state["error"] as? String ?? "")
        set(\.queueVersion, state["queueVersion"] as? Int ?? 0)
        objectWillChange.send()   // the position isn't published by itself
    }

    // MARK: - Demo

    #if DEBUG
    func showDemo() {
        isDemo = true
        apply(["status": "playing", "position": 87.0, "duration": 210.0, "title": "Idea",
               "artist": "Kai Engel", "album": "Idea", "favourite": true])
    }

    private static func demoPage(_ list: WatchList) -> WatchPage {
        let rows: [WatchItem] = switch list {
        case .playlists: ["Morning Run", "Late Night", "Focus"].map { WatchItem(id: $0, title: $0, opens: .playlist($0)) }
        default: [("Endless Story About Sun and Moon", "Kai Engel"), ("Cylinder One", "Chris Zabriskie"),
                  ("Blackout", "Lee Rosevere"), ("Shake It!", "Jahzzar")]
            .map { WatchItem(id: $0.0, title: $0.0, subtitle: $0.1) }
        }
        return WatchPage(items: rows, total: rows.count)
    }
    #endif
}

// MARK: - WCSessionDelegate
extension PhoneConnectivityService: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        Task { @MainActor in self.apply(context) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in
            self.isDisconnected = false
            self.apply(message)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor in
            // What the phone last said, straight away; then ask for the latest.
            self.apply(WCSession.default.receivedApplicationContext)
            self.refresh()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in if WCSession.default.isReachable { self.refresh() } }
    }
}
