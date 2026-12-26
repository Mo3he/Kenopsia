import Foundation

// MARK: - RemoteFileFetcher
/// Downloads one finite audio file from a server and checks that what arrived
/// really is audio. Shared by playback and the offline cache so that an error page
/// or a JSON error reply is never saved, or played, as if it were a song.
enum RemoteFileFetcher {

    /// Builds the request for a resolved media URL. Backblaze B2 tokens travel as an
    /// `Authorization` query item inside the app; move them into the header so they
    /// don't end up in server logs or URL caches.
    static func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems,
              let token = items.first(where: { $0.name == "Authorization" })?.value else {
            return request
        }
        let rest = items.filter { $0.name != "Authorization" }
        comps.queryItems = rest.isEmpty ? nil : rest
        request.url = comps.url ?? url
        request.setValue(token, forHTTPHeaderField: "Authorization")
        return request
    }

    /// File extension for a downloaded track. Subsonic URLs end in `stream.view`, which
    /// AVAudioFile can't use as a type hint, so only trust extensions we recognise.
    static func fileExtension(for url: URL, format: AudioFormat) -> String {
        // A server asked for a smaller MP3 sends one whatever the original was.
        if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .contains(URLQueryItem(name: "format", value: "mp3")) == true { return "mp3" }
        return AudioFormat(fileExtension: url.pathExtension) != nil ? url.pathExtension : format.fileExtension
    }

    /// Downloads `url` to `destination`, replacing anything already there.
    /// Throws a `SourceError` when the server answered but not with audio.
    /// With `cellular` false, fails rather than use mobile data.
    static func download(from url: URL, session: URLSession, to destination: URL, cellular: Bool = true) async throws {
        var request = request(for: url)
        request.allowsCellularAccess = cellular
        let tempURL: URL, response: URLResponse
        do {
            (tempURL, response) = try await session.download(for: request)
        } catch let error as URLError where !cellular && NetworkStatus.shared.isCellular && error.code != .cancelled {
            throw SourceError.wifiOnly
        }
        do {
            try validate(response: response, fileURL: tempURL)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: tempURL, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    /// Rejects HTTP errors, empty files, and text replies (Subsonic servers report
    /// errors as HTTP 200 with a JSON or XML body).
    static func validate(response: URLResponse, fileURL: URL) throws {
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200...299).contains(status) {
            switch status {
            case 401, 403: throw SourceError.authenticationFailed
            case 404, 410: throw SourceError.fileNotFound
            default:       throw SourceError.serverError(status: status)
            }
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
        guard size > 0 else { throw SourceError.notAudio }

        guard mayBeMessage(response) else { return }
        // An error reply is small. Some servers label real audio as text/plain, so a
        // large file still gets the benefit of the doubt.
        guard size < 64 * 1024 else { return }
        let body = (try? Data(contentsOf: fileURL)) ?? Data()
        if let code = subsonicErrorCode(in: body) {
            switch code {
            case 40, 41, 50: throw SourceError.authenticationFailed
            case 70:         throw SourceError.fileNotFound
            default:         break
            }
        }
        throw SourceError.notAudio
    }

    /// Whether the reply says it is text, as error messages do.
    static func mayBeMessage(_ response: URLResponse) -> Bool {
        let mime = response.mimeType?.lowercased() ?? ""
        return mime.hasPrefix("text/") || mime.hasSuffix("json") || mime.hasSuffix("xml")
    }

    /// Reads the error code out of a Subsonic JSON or XML error reply.
    static func subsonicErrorCode(in body: Data) -> Int? {
        guard let text = String(data: body, encoding: .utf8), text.contains("subsonic-response"),
              let match = text.firstMatch(of: /"?code"?\s*[:=]\s*"?(\d+)/) else { return nil }
        return Int(match.1)
    }
}
