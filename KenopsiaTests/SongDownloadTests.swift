import AVFoundation
import XCTest
@testable import Kenopsia

/// A server that sends a file bit by bit, and can hang up halfway.
private final class SlowServer: URLProtocol {
    static var body = Data()
    static var bytesPerSecond = 1_000_000
    /// Hangs up here, once.
    static var hangUpAt: Int?
    static var ranges: [String] = []
    private var isStopped = false

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SlowServer.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { isStopped = true }

    override func startLoading() {
        var range = 0..<Self.body.count
        var headers = ["Accept-Ranges": "bytes", "Content-Type": "audio/wav"]
        let asked = request.value(forHTTPHeaderField: "Range")
        if let asked, let match = asked.wholeMatch(of: /bytes=(\d+)-(\d*)/) {
            Self.ranges.append(asked)
            range = Int(match.1)!..<(Int(match.2).map { $0 + 1 } ?? Self.body.count)
            headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(Self.body.count)"
        }
        headers["Content-Length"] = "\(range.count)"
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: asked == nil ? 200 : 206,
                                                              httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        send(range)
    }

    private func send(_ rest: Range<Int>) {
        guard !isStopped else { return }
        guard !rest.isEmpty else { client?.urlProtocolDidFinishLoading(self); return }
        if let stop = Self.hangUpAt, rest.lowerBound >= stop {
            Self.hangUpAt = nil
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let end = min(rest.upperBound, rest.lowerBound + Self.bytesPerSecond / 20)
        client?.urlProtocol(self, didLoad: Self.body[rest.lowerBound..<end])
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { self.send(end..<rest.upperBound) }
    }
}

final class SongDownloadTests: XCTestCase {
    private let destination = FileManager.default.temporaryDirectory.appendingPathComponent("song-download-test.wav")

    override func setUp() {
        SlowServer.hangUpAt = nil
        SlowServer.ranges = []
        try? FileManager.default.removeItem(at: destination)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: destination) }

    private func download() -> SongDownload {
        SongDownload(from: URL(string: "https://s.test/a.wav")!, session: SlowServer.session(), to: destination)
    }

    private func bytes(_ download: SongDownload, at offset: Int64, count: Int) throws -> Data {
        var data = Data(count: count)
        let n = try data.withUnsafeMutableBytes { try download.read(at: offset, count: count, into: $0.baseAddress!, isCancelled: { false }) }
        return data.prefix(n)
    }

    private func randomBody(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255) }) }

    func testReadsWhileDownloadingAndSkipsAhead() async throws {
        SlowServer.body = randomBody(4_000_000)
        SlowServer.bytesPerSecond = 2_000_000
        let download = download()
        XCTAssertEqual(try bytes(download, at: 0, count: 1000), SlowServer.body.prefix(1000))
        // Far ahead, across two pieces, and past the end.
        XCTAssertEqual(try bytes(download, at: 3_199_000, count: 90_000), SlowServer.body[3_199_000..<3_289_000])
        XCTAssertEqual(try bytes(download, at: 3_999_990, count: 100), SlowServer.body.suffix(10))
        XCTAssertTrue(download.isRunning)
        XCTAssertFalse(SlowServer.ranges.isEmpty)
        let url = try await download.finishedFile()
        XCTAssertEqual(try Data(contentsOf: url), SlowServer.body)
        XCTAssertTrue(download.isComplete)
    }

    func testCarriesOnAfterALostConnection() async throws {
        SlowServer.body = randomBody(1_000_000)
        SlowServer.bytesPerSecond = 4_000_000
        SlowServer.hangUpAt = 400_000
        let url = try await download().finishedFile()
        XCTAssertEqual(try Data(contentsOf: url), SlowServer.body)
        XCTAssertEqual(SlowServer.ranges.count, 1)
    }

    func testCancelLeavesNothing() async throws {
        SlowServer.body = randomBody(1_000_000)
        SlowServer.bytesPerSecond = 100_000
        let download = download()
        _ = try bytes(download, at: 0, count: 10)
        download.cancel()
        XCTAssertThrowsError(try bytes(download, at: 900_000, count: 10))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path + ".part"))
    }

    func testErrorRepliesAreNotSongs() async {
        for (status, mime, body, expected) in [
            (404, "text/html", "no", SourceError.fileNotFound),
            (200, "application/json", #"{"subsonic-response":{"status":"failed","error":{"code":40}}}"#, .authenticationFailed),
        ] {
            StubProtocol.handler = { _, _ in (status, mime, Data(body.utf8)) }
            let download = SongDownload(from: URL(string: "https://s.test/a.wav")!, session: StubProtocol.session(), to: destination)
            do {
                _ = try await download.finishedFile()
                XCTFail("expected an error")
            } catch { XCTAssertEqual(error as? SourceError, expected) }
            XCTAssertThrowsError(try bytes(download, at: 0, count: 10))
        }
    }

    func testFindsMP3Frames() {
        // 128 kbps at 44.1 kHz: 417 bytes a frame.
        let frame: [UInt8] = [0xFF, 0xFB, 0x90, 0x00] + Array(repeating: 1, count: 413)
        let bytes: [UInt8] = [0, 0xFF, 0xFB, 0x90, 0x00, 5, 5] + frame + frame + frame
        XCTAssertEqual(MP3Frame.length(in: bytes[...], at: 7), 417)
        XCTAssertEqual(MP3Frame.first(in: bytes[...]), 7)
        XCTAssertNil(MP3Frame.first(in: bytes.prefix(500)))
    }

    /// Plays a song that arrives slower than it plays: it has to wait, and still play to the end.
    func testPlaysASongThatArrivesTooSlowly() async throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44100, channels: 1, interleaved: true)!
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("song-source.wav")
        do {
            let file = try AVAudioFile(forWriting: source, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44100 * 4)!
            buffer.frameLength = buffer.frameCapacity
            try file.write(from: buffer)
        }
        SlowServer.body = try Data(contentsOf: source)
        try FileManager.default.removeItem(at: source)
        SlowServer.bytesPerSecond = 60_000     // plays 88,200 a second

        let engine = AudioEngine()
        engine.crossfadeDuration = 0
        defer { engine.stop() }
        let paused = expectation(description: "waits"), resumed = expectation(description: "goes on"), ended = expectation(description: "ends")
        engine.onWaitingForDownload = { $0 ? paused.fulfill() : resumed.fulfill() }
        engine.onTrackDidFinish = { ended.fulfill() }
        let feeder = try engine.prepare(download: download(), expectedDuration: 0, replayGainDB: nil, at: 0)
        let duration = try await feeder.enoughToPlay()
        XCTAssertEqual(try XCTUnwrap(duration), 4, accuracy: 0.1)
        XCTAssertTrue(feeder.play())
        await fulfillment(of: [paused, resumed, ended], timeout: 20, enforceOrder: true)
    }
}
