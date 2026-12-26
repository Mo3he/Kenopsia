import AVFoundation

// MARK: - SongDownload
/// Downloads one song to a file that can already be read while it is still arriving.
/// Picks up where it was after a lost connection, and can fetch a part further on first,
/// for a jump forward or for a file that keeps its table of contents at the end.
final class SongDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// Where the song is once it is complete.
    let fileURL: URL

    private var request: URLRequest
    private let renewURL: (@Sendable (URL) async -> URL?)?
    private let session: URLSession
    private let partURL: URL
    private let cellular: Bool
    private let file: Int32

    // Everything below is only touched with `condition` locked.
    private let condition = NSCondition()
    private var task: URLSessionDataTask?
    private var response: URLResponse?
    /// Bytes that have arrived from the start, without gaps.
    private var received: Int64 = 0
    private var writeOffset: Int64 = 0
    /// Size of the whole file, when the server says so.
    private var total: Int64?
    private var canSkipAhead = false
    /// False for replies that may be an error message instead of a song.
    private var looksLikeAudio = false
    private var pieces = Set<Int64>()
    private var piecesOnTheWay = Set<Int64>()
    private var nextPieceAllowed = Date.distantPast
    private var attemptsWithoutProgress = 0
    private var result: Result<URL, Error>?
    private var waiters: [CheckedContinuation<URL, Error>] = []

    private static let pieceSize: Int64 = 64 * 1024
    /// Closer than this, waiting for the download to get there is as fast.
    private static let skipDistance: Int64 = 1024 * 1024

    /// Starts downloading. With `cellular` false, fails rather than use mobile data.
    /// `renewURL` is asked after a lost connection whether the song is somewhere else now.
    init(from url: URL, session: URLSession, to destination: URL, cellular: Bool = true,
         renewURL: (@Sendable (URL) async -> URL?)? = nil) {
        var request = RemoteFileFetcher.request(for: url)
        request.allowsCellularAccess = cellular
        // How long nothing may arrive before trying again.
        request.timeoutInterval = 30
        // Otherwise the size of the song isn't known.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        self.request = request
        self.session = session
        self.renewURL = renewURL
        self.cellular = cellular
        fileURL = destination
        partURL = destination.appendingPathExtension("part")
        file = open(partURL.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        super.init()
        condition.withLock { startTask() }
    }

    deinit { if file >= 0 { close(file) } }

    // MARK: For the player
    /// The finished file.
    func finishedFile() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let done = condition.withLock {
                if result == nil { waiters.append(continuation) }
                return result
            }
            if let done { continuation.resume(with: done) }
        }
    }

    var isRunning: Bool { condition.withLock { result == nil } }
    var isComplete: Bool { condition.withLock { (try? result?.get()) != nil } }

    func cancel() { finish(.failure(CancellationError())) }

    /// Whether reading at `offset` would mean waiting for more than a moment.
    func isFarAhead(_ offset: Int64) -> Bool {
        condition.withLock { result == nil && offset > received + Self.skipDistance }
    }

    /// Wakes anyone waiting in `read` so they notice they are no longer needed.
    func wake() { condition.withLock { condition.broadcast() } }

    /// Size of the file, or `guess` when the server doesn't say. Waits for its first answer.
    func size(orGuess guess: Int64, isCancelled: () -> Bool) throws -> Int64 {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if isCancelled() { throw CancellationError() }
            if let result { _ = try result.get(); return received }
            if looksLikeAudio { return total ?? guess }
            condition.wait()
        }
    }

    /// Reads `count` bytes, waiting for them to arrive. Fewer come back only at the end of the file.
    func read(at offset: Int64, count: Int, into target: UnsafeMutableRawPointer, isCancelled: () -> Bool) throws -> Int {
        condition.lock()
        defer { condition.unlock() }
        var done = 0
        while done < count {
            if isCancelled() { throw CancellationError() }
            let at = offset + Int64(done)
            var available = max(0, received - at)
            if !looksLikeAudio, (try? result?.get()) == nil { available = 0 }
            let piece = at / Self.pieceSize
            if available == 0, pieces.contains(piece) {
                available = min((piece + 1) * Self.pieceSize, total ?? .max) - at
            }
            if available > 0 {
                let n = pread(file, target + done, min(count - done, Int(available)), at)
                guard n > 0 else { throw CocoaError(.fileReadUnknown) }
                done += n
                continue
            }
            if let total, at >= total { break }
            if let result { _ = try result.get(); break }
            if canSkipAhead, at > received + Self.skipDistance, !piecesOnTheWay.contains(piece), nextPieceAllowed < .now {
                fetch(piece: piece)
            }
            condition.wait(until: .now + 1)
        }
        return done
    }

    // MARK: Fetching
    /// Call with `condition` locked.
    private func startTask() {
        var request = request
        if received > 0 { request.setValue("bytes=\(received)-", forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: request)
        task.delegate = self
        self.task = task
        task.resume()
    }

    private func carryOn(from url: URL?) {
        condition.withLock {
            guard result == nil else { return }
            if let url { request.url = url }
            startTask()
        }
    }

    /// Call with `condition` locked.
    private func fetch(piece: Int64) {
        piecesOnTheWay.insert(piece)
        // The connection is for the part that's needed now.
        task?.suspend()
        let start = piece * Self.pieceSize
        let end = min(start + Self.pieceSize, total ?? .max)
        var request = request
        request.setValue("bytes=\(start)-\(end - 1)", forHTTPHeaderField: "Range")
        session.dataTask(with: request) { [weak self] data, response, _ in
            guard let self else { return }
            self.condition.withLock {
                self.piecesOnTheWay.remove(piece)
                if let data, (response as? HTTPURLResponse)?.statusCode == 206, data.count == Int(end - start),
                   self.write(data, at: start) {
                    self.pieces.insert(piece)
                } else {
                    self.nextPieceAllowed = .now + 2
                }
                self.task?.resume()
                self.condition.broadcast()
            }
        }.resume()
    }

    private func write(_ data: Data, at offset: Int64) -> Bool {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let n = pwrite(file, bytes.baseAddress! + done, bytes.count - done, offset + Int64(done))
                guard n > 0 else { return false }
                done += n
            }
            return true
        }
    }

    private func finish(_ outcome: Result<URL, Error>) {
        condition.lock()
        guard result == nil else { return condition.unlock() }
        result = outcome
        let waiting = waiters
        waiters = []
        let task = task
        self.task = nil
        condition.broadcast()
        condition.unlock()
        if case .failure = outcome {
            task?.cancel()
            try? FileManager.default.removeItem(at: partURL)
        }
        waiting.forEach { $0.resume(with: outcome) }
    }

    // MARK: URLSessionDataDelegate
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        condition.lock()
        defer { condition.unlock() }
        guard dataTask === task else { return completionHandler(.cancel) }
        if received > 0 {
            // Carrying on after a lost connection. The rest must be of the same file.
            let size = http?.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }
            if status == 206, size == total {
                writeOffset = received
            } else if status == 200, response.expectedContentLength == total {
                writeOffset = 0
            } else {
                return completionHandler(.cancel)
            }
            return completionHandler(.allow)
        }
        self.response = response
        writeOffset = 0
        total = status == 200 && response.expectedContentLength > 0 ? response.expectedContentLength : nil
        canSkipAhead = total != nil && http?.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes"
        looksLikeAudio = (200...299).contains(status) && !RemoteFileFetcher.mayBeMessage(response)
        condition.broadcast()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.lock()
        guard dataTask === task, result == nil else { return condition.unlock() }
        let written = write(data, at: writeOffset)
        if written {
            writeOffset += Int64(data.count)
            received = max(received, writeOffset)
            attemptsWithoutProgress = 0
            condition.broadcast()
        }
        condition.unlock()
        // Most likely the device is full.
        if !written { finish(.failure(CocoaError(.fileWriteOutOfSpace))) }
    }

    func urlSession(_ session: URLSession, task finished: URLSessionTask, didCompleteWithError error: Error?) {
        condition.lock()
        guard finished === task, result == nil else { return condition.unlock() }
        let isShort = total.map { received < $0 } ?? false
        if error != nil || isShort, canSkipAhead, attemptsWithoutProgress < 8 {
            // About a minute in all, for a phone that moves between networks.
            attemptsWithoutProgress += 1
            let wait = Double(min(1 << (attemptsWithoutProgress - 1), 10))
            let old = request.url
            condition.unlock()
            Task { [weak self, renewURL] in
                try? await Task.sleep(for: .seconds(wait))
                let url = if let old { await renewURL?(old) } else { URL?.none }
                self?.carryOn(from: url)
            }
            return
        }
        let response = response
        condition.unlock()
        if let error {
            let isBlocked = !cellular && NetworkStatus.shared.isCellular
            finish(.failure(isBlocked ? SourceError.wifiOnly : error))
        } else if isShort {
            finish(.failure(URLError(.networkConnectionLost)))
        } else {
            do {
                if let response { try RemoteFileFetcher.validate(response: response, fileURL: partURL) }
                try? FileManager.default.removeItem(at: fileURL)
                try FileManager.default.moveItem(at: partURL, to: fileURL)
                finish(.success(fileURL))
            } catch {
                finish(.failure(error))
            }
        }
    }
}

// MARK: - SongReader
/// Turns a song that may still be arriving into sound. Waits when it gets ahead of the
/// download, so use it away from the main thread.
final class SongReader {
    private final class Input {
        let download: SongDownload
        let sizeGuess: Int64
        let isCancelled: () -> Bool
        var error: Error?
        /// Where in the file the player thinks it starts.
        var start: Int64 = 0
        var isMP3Opening = false
        init(_ download: SongDownload, _ sizeGuess: Int64, _ isCancelled: @escaping () -> Bool) {
            self.download = download
            self.sizeGuess = sizeGuess
            self.isCancelled = isCancelled
        }
    }

    private let input: Input
    private var audioFile: AudioFileID?
    private var converter: ExtAudioFileRef?
    private let format: AVAudioFormat
    private let isMono: Bool
    private let fileSampleRate: Double
    /// Length in seconds, as well as the file can tell without reading all of it.
    let duration: Double

    /// Nil for files iOS can't open this way. Throws when the download failed.
    /// `format` is what the player wants, `seconds` where to begin.
    init?(_ download: SongDownload, format: AVAudioFormat, expectedDuration: Double, from seconds: Double = 0,
          isCancelled: @escaping () -> Bool) throws {
        // Only for servers that make a smaller file on the spot, and don't know its size yet.
        input = Input(download, Int64((expectedDuration + 30) * 40_000), isCancelled)
        self.format = format
        var hint: AudioFileTypeID = 0
        switch download.fileURL.pathExtension.lowercased() {
        case "mp3":
            hint = kAudioFileMP3Type
            input.start = try Self.farStart(in: input, seconds: seconds, duration: expectedDuration)
            input.isMP3Opening = true
        case "m4a", "mp4", "alac": hint = kAudioFileM4AType
        case "aac": hint = kAudioFileAAC_ADTSType
        case "flac": hint = kAudioFileFLACType
        case "wav": hint = kAudioFileWAVEType
        case "aif", "aiff": hint = kAudioFileAIFFType
        default: break
        }
        let opened = AudioFileOpenWithCallbacks(Unmanaged.passUnretained(input).toOpaque(), { context, offset, count, target, actual in
            let input = Unmanaged<Input>.fromOpaque(context).takeUnretainedValue()
            actual.pointee = 0
            // iOS looks for a tag at the very end of an MP3. Not worth waiting for.
            let isJump = offset > 128 * 1024
            let offset = offset + input.start
            if input.isMP3Opening, isJump, input.download.isFarAhead(offset) {
                memset(target, 0, Int(count))
                actual.pointee = count
                return noErr
            }
            do {
                actual.pointee = UInt32(try input.download.read(at: offset, count: Int(count), into: target, isCancelled: input.isCancelled))
                return noErr
            } catch {
                input.error = error
                return kAudioFilePositionError
            }
        }, nil, { context in
            let input = Unmanaged<Input>.fromOpaque(context).takeUnretainedValue()
            do { return try input.download.size(orGuess: input.sizeGuess, isCancelled: input.isCancelled) - input.start } catch {
                input.error = error
                return 0
            }
        }, nil, hint, &audioFile)

        var source = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var length = 0.0
        if opened == noErr, let audioFile, ExtAudioFileWrapAudioFileID(audioFile, false, &converter) == noErr, let converter,
           ExtAudioFileGetProperty(converter, kExtAudioFileProperty_FileDataFormat, &size, &source) == noErr {
            size = UInt32(MemoryLayout<Double>.size)
            AudioFileGetProperty(audioFile, kAudioFilePropertyEstimatedDuration, &size, &length)
        }
        input.isMP3Opening = false
        // Of only the last part of a file it says nothing.
        duration = input.start == 0 ? length : expectedDuration
        fileSampleRate = source.mSampleRate
        isMono = source.mChannelsPerFrame == 1
        guard let converter, source.mSampleRate > 0,
              let client = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                         channels: isMono ? 1 : format.channelCount, interleaved: false) else {
            dispose()
            if let error = input.error { throw error }
            return nil
        }
        var wanted = client.streamDescription.pointee
        guard ExtAudioFileSetProperty(converter, kExtAudioFileProperty_ClientDataFormat,
                                      UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &wanted) == noErr else {
            dispose()
            return nil
        }
        if seconds > 0, input.start == 0 { try seek(to: seconds) }
    }

    /// Finding the exact place in an MP3 takes everything before it. When that hasn't arrived
    /// yet, this works out about where it must be. Zero means: look for the exact place.
    private static func farStart(in input: Input, seconds: Double, duration: Double) throws -> Int64 {
        guard seconds > 0, duration > seconds else { return 0 }
        let size = try input.download.size(orGuess: 0, isCancelled: input.isCancelled)
        // The tag at the front can hold a large picture.
        var tag = [UInt8](repeating: 0, count: 10)
        guard size > 0, try input.download.read(at: 0, count: 10, into: &tag, isCancelled: input.isCancelled) == 10 else { return 0 }
        let audio: Int64 = tag.starts(with: Array("ID3".utf8)) ? 10 + tag[6...9].reduce(0) { $0 << 7 | Int64($1 & 0x7F) } : 0
        let place = audio + Int64(Double(size - audio) * seconds / duration)
        guard audio < size, input.download.isFarAhead(place) else { return 0 }
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = try input.download.read(at: place, count: bytes.count, into: &bytes, isCancelled: input.isCancelled)
        return MP3Frame.first(in: bytes.prefix(count)).map { place + Int64($0) } ?? 0
    }

    deinit { dispose() }

    private func dispose() {
        if let converter { ExtAudioFileDispose(converter) }
        if let audioFile { AudioFileClose(audioFile) }
        converter = nil
        audioFile = nil
    }

    private func seek(to seconds: Double) throws {
        guard let converter, ExtAudioFileSeek(converter, Int64(seconds * fileSampleRate)) == noErr else {
            throw input.error ?? CocoaError(.fileReadUnknown)
        }
    }

    /// The next bit of sound, or nil at the end of the song.
    func next(frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        guard let converter, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        // A mono song fills the first channel, which then goes to the others too.
        if isMono { list.count = 1 }
        var count = frames
        let status = ExtAudioFileRead(converter, &count, list.unsafeMutablePointer)
        list.count = Int(format.channelCount)
        if let error = input.error { throw error }
        guard status == noErr else { throw CocoaError(.fileReadCorruptFile) }
        guard count > 0 else { return nil }
        buffer.frameLength = count
        if isMono, let channels = buffer.floatChannelData {
            for i in 1..<max(1, Int(format.channelCount)) { channels[i].update(from: channels[0], count: Int(count)) }
        }
        return buffer
    }
}

// MARK: - MP3Frame
/// MP3 sound comes in frames of a few hundred bytes. Playing can only begin at one.
enum MP3Frame {
    private static let bitrates1 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
    private static let bitrates2 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]

    /// Length of the frame that begins at `i`, or nil if none does.
    static func length(in bytes: ArraySlice<UInt8>, at i: Int) -> Int? {
        guard i + 3 < bytes.endIndex, bytes[i] == 0xFF, bytes[i + 1] & 0xE6 == 0xE2 else { return nil }
        let version = bytes[i + 1] >> 3 & 3, rate = Int(bytes[i + 2] >> 2 & 3), bitrate = Int(bytes[i + 2] >> 4)
        guard version != 1, rate < 3, (1...14).contains(bitrate) else { return nil }
        let isVersion1 = version == 3
        let hertz = [44100, 48000, 32000][rate] / (isVersion1 ? 1 : version == 2 ? 2 : 4)
        let kbps = (isVersion1 ? bitrates1 : bitrates2)[bitrate]
        return (isVersion1 ? 144_000 : 72_000) * kbps / hertz + Int(bytes[i + 2] >> 1 & 1)
    }

    /// Where the first frame begins: the pattern can also turn up by chance, so two more have to follow.
    static func first(in bytes: ArraySlice<UInt8>) -> Int? {
        bytes.indices.first { i in
            guard let one = length(in: bytes, at: i), let two = length(in: bytes, at: i + one) else { return false }
            return length(in: bytes, at: i + one + two) != nil
        }
    }
}
