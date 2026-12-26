import Foundation

// MARK: - ServerAddress
/// Picks the address of a music server that works right now: the one at home when it answers,
/// otherwise the one for away from home. Looks again when the network changes.
actor ServerAddress {
    /// How to recognise the server without telling whoever answers who you are.
    struct Check {
        let path: String
        let expects: String
        static let subsonic = Check(path: "/rest/ping.view?v=1.16.1&c=Kenopsia&f=json", expects: "subsonic-response")
        static let jellyfin = Check(path: "/System/Info/Public", expects: "ServerName")
    }

    nonisolated let home: String
    nonisolated let away: String?
    private let session: URLSession
    private let check: Check
    private var found: (address: String, network: Int, date: Date)?
    private var search: (task: Task<String?, Never>, network: Int)?
    /// How long home gets to answer when the other address already has.
    private static let headStart = 1.5

    init(config: SubsonicSourceConfig, session: URLSession, check: Check) {
        home = config.serverURL
        away = config.usableAwayURL
        self.session = session
        self.check = check
    }

    func current() async -> String {
        // With only one address there is nothing to look for.
        guard away != nil else { return home }
        let network = NetworkStatus.shared.changes
        if let found, found.network == network, Date.now.timeIntervalSince(found.date) < 600 { return found.address }
        // Many requests can start at once, and they share one search.
        let task: Task<String?, Never>
        if let search, search.network == network {
            task = search.task
        } else {
            task = Task { await look() }
            search = (task, network)
        }
        let address = await task.value
        if search?.task == task {
            search = nil
            found = address.map { ($0, network, .now) }
        }
        // When neither answers, the request itself reports the problem.
        return address ?? home
    }

    /// Looks again next time, because a request failed.
    func forget() { found = nil }

    /// The same thing at the address that works now.
    func moved(_ url: URL) async -> URL {
        let new = Self.withoutSlash(await current()), text = url.absoluteString
        guard let old = [home, away ?? ""].map(Self.withoutSlash).first(where: { !$0.isEmpty && text.hasPrefix($0 + "/") })
        else { return url }
        return URL(string: new + text.dropFirst(old.count)) ?? url
    }

    private static func withoutSlash(_ address: String) -> String {
        var address = address
        while address.hasSuffix("/") { address.removeLast() }
        return address
    }

    private enum Event { case home(Bool), away(Bool), waitedEnough }

    private nonisolated func look() async -> String? {
        await withTaskGroup(of: Event.self) { group in
            group.addTask { .home(await self.answers(self.home)) }
            group.addTask { .away(await self.answers(self.away ?? "")) }
            group.addTask { try? await Task.sleep(for: .seconds(Self.headStart)); return .waitedEnough }
            defer { group.cancelAll() }
            var isHomeOut = false, isAwayOut = false, isAwayReady = false, hasWaited = false
            for await event in group {
                switch event {
                case .home(true):   return home
                case .home(false):  isHomeOut = true
                case .away(true):   isAwayReady = true
                case .away(false):  isAwayOut = true
                case .waitedEnough: hasWaited = true
                }
                if isAwayReady, isHomeOut || hasWaited { return away }
                if isHomeOut, isAwayOut { return nil }
            }
            return nil
        }
    }

    /// Whether the music server is at this address.
    nonisolated func answers(_ address: String) async -> Bool {
        guard let url = URL(string: Self.withoutSlash(address) + check.path), url.host != nil else { return false }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        guard let (data, _) = try? await session.data(for: request) else { return false }
        return String(decoding: data.prefix(100_000), as: UTF8.self).contains(check.expects)
    }
}
