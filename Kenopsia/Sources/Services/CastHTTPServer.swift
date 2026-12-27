#if canImport(GoogleCast)
import Foundation
import Network

// MARK: - CastHTTPServer
/// Minimal HTTP/1.1 server that serves songs and covers that are only on this device over
/// the local network, so a Chromecast receiver (which requires a reachable URL) can fetch them.
/// Only what was registered can be fetched.
///
/// The server binds on all interfaces at a fixed port (9087). The Chromecast and
/// the iPhone must be on the same Wi-Fi network for the URL to be reachable.
actor CastHTTPServer {

    // MARK: - Singleton
    static let shared = CastHTTPServer()

    // MARK: - Constants
    private let port: UInt16 = 9087

    // MARK: - State
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    /// What can be fetched, by path.
    private var servedFiles: [String: (fileURL: URL, mimeType: String)] = [:]

    // MARK: - Lifecycle

    func start() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        guard let l = try? NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!) else { return }
        l.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection) }
        }
        // iOS closes it while the app sleeps. The next song then opens a new one.
        l.stateUpdateHandler = { [weak self, weak l] state in
            switch state {
            case .failed, .waiting: Task { if let l { await self?.drop(l) } }
            default: break
            }
        }
        l.start(queue: .global(qos: .userInitiated))
        listener = l
    }

    private func drop(_ old: NWListener) {
        old.cancel()
        if listener === old { listener = nil }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        servedFiles = [:]
    }

    // MARK: - File registration

    /// Makes a file available under `name` and returns the address for the speaker. Returns
    /// nil if the phone has no address on the network (e.g. not connected to Wi-Fi).
    func register(_ fileURL: URL, name: String, mimeType: String) -> URL? {
        guard let ip = localIPv4Address() else { return nil }
        let path = "/cast/\(name)"
        servedFiles[path] = (fileURL, mimeType)
        return URL(string: "http://\(ip):\(port)\(path)")
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { await self?.remove(id: id) }
            default:
                break
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
        receiveRequest(on: connection, id: id)
    }

    private func remove(id: ObjectIdentifier) {
        connections.removeValue(forKey: id)
    }

    private func receiveRequest(on connection: NWConnection, id: ObjectIdentifier) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            Task { await self?.handleRequest(data: data, connection: connection, id: id) }
        }
    }

    private func handleRequest(data: Data?, connection: NWConnection, id: ObjectIdentifier) {
        guard let data, let request = String(data: data, encoding: .utf8) else {
            connection.cancel(); remove(id: id); return
        }

        // Parse method and path from the first request line ("GET /path HTTP/1.1").
        let lines = request.components(separatedBy: "\r\n")
        let firstLine = lines.first ?? ""
        let parts = firstLine.components(separatedBy: " ")
        guard parts.count >= 2 else { connection.cancel(); remove(id: id); return }

        let method = parts[0]
        let requestPath = parts[1]

        // Parse optional Range header (e.g. "Range: bytes=0-1023").
        var rangeStart: Int? = nil
        var rangeEnd: Int? = nil
        for line in lines {
            let lower = line.lowercased()
            if lower.hasPrefix("range: bytes=") {
                let rangeStr = line.dropFirst("range: bytes=".count)
                let rangeParts = rangeStr.components(separatedBy: "-")
                rangeStart = Int(rangeParts[0].trimmingCharacters(in: .whitespaces))
                if rangeParts.count > 1, !rangeParts[1].trimmingCharacters(in: .whitespaces).isEmpty {
                    rangeEnd = Int(rangeParts[1].trimmingCharacters(in: .whitespaces))
                }
            }
        }

        guard let (fileURL, mimeType) = servedFiles[requestPath] else {
            send(status: 404, headers: [], body: nil, on: connection, id: id)
            return
        }

        if method == "HEAD" {
            let fileSize = fileSizeBytes(at: fileURL)
            send(status: 200,
                 headers: ["Content-Length: \(fileSize)", "Content-Type: \(mimeType)",
                           "Accept-Ranges: bytes", "Access-Control-Allow-Origin: *"],
                 body: nil,
                 on: connection,
                 id: id)
        } else {
            sendFile(at: fileURL, mimeType: mimeType,
                     rangeStart: rangeStart, rangeEnd: rangeEnd,
                     on: connection, id: id)
        }
    }

    // MARK: - Response helpers

    private func sendFile(
        at fileURL: URL,
        mimeType: String,
        rangeStart: Int?,
        rangeEnd: Int?,
        on connection: NWConnection,
        id: ObjectIdentifier
    ) {
        Task.detached(priority: .userInitiated) { [weak self] in
            // .mappedIfSafe uses memory-mapped I/O so the OS pages file data on
            // demand rather than loading the entire file into the heap at once.
            guard let fileData = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else {
                await self?.send(status: 404, headers: [], body: nil, on: connection, id: id)
                return
            }
            let totalSize = fileData.count
            let start = rangeStart ?? 0
            let end = min(rangeEnd ?? (totalSize - 1), totalSize - 1)
            guard start <= end, start < totalSize else {
                await self?.send(status: 416, headers: ["Content-Range: bytes */\(totalSize)"], body: nil, on: connection, id: id)
                return
            }
            let slice = fileData[start...end]
            let body = Data(slice)

            if rangeStart != nil {
                await self?.send(
                    status: 206,
                    headers: [
                        "Content-Length: \(body.count)",
                        "Content-Type: \(mimeType)",
                        "Content-Range: bytes \(start)-\(end)/\(totalSize)",
                        "Accept-Ranges: bytes",
                        "Access-Control-Allow-Origin: *"
                    ],
                    body: body,
                    on: connection,
                    id: id
                )
            } else {
                await self?.send(
                    status: 200,
                    headers: [
                        "Content-Length: \(body.count)",
                        "Content-Type: \(mimeType)",
                        "Accept-Ranges: bytes",
                        "Access-Control-Allow-Origin: *"
                    ],
                    body: body,
                    on: connection,
                    id: id
                )
            }
        }
    }

    private func send(
        status: Int,
        headers: [String],
        body: Data?,
        on connection: NWConnection,
        id: ObjectIdentifier
    ) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 206: reason = "Partial Content"
        case 404: reason = "Not Found"
        case 416: reason = "Range Not Satisfiable"
        default:  reason = "Error"
        }
        var headerLines = "HTTP/1.1 \(status) \(reason)\r\n"
        for h in headers { headerLines += "\(h)\r\n" }
        headerLines += "Connection: close\r\n\r\n"

        var responseData = headerLines.data(using: .utf8)!
        if let body { responseData.append(body) }

        connection.send(content: responseData, isComplete: true, completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            Task { await self?.remove(id: id) }
        })
    }

    // MARK: - Network helpers

    private func fileSizeBytes(at url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// Returns the device's primary IPv4 address on Wi-Fi (en0) or the first
    /// active non-loopback IPv4 interface as fallback.
    private func localIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String? = nil
        var ptr = ifaddr
        while let current = ptr {
            let iface = current.pointee
            if iface.ifa_addr.pointee.sa_family == UInt8(AF_INET),
               let name = String(validatingUTF8: iface.ifa_name), name != "lo0" {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(iface.ifa_addr,
                            socklen_t(iface.ifa_addr.pointee.sa_len),
                            &host, socklen_t(host.count),
                            nil, 0,
                            NI_NUMERICHOST)
                let ip = String(cString: host)
                if name == "en0" { return ip }   // prefer Wi-Fi
                if fallback == nil { fallback = ip }
            }
            ptr = current.pointee.ifa_next
        }
        return fallback
    }
}

#endif // canImport(GoogleCast)
