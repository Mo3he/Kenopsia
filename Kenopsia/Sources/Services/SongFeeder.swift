import AVFoundation

// MARK: - SongFeeder
/// Gives a song that is still downloading to a player, a quarter of a second at a time.
/// When the download can't keep up, it pauses the player before the sound runs out, and
/// carries on by itself once there is enough.
final class SongFeeder: @unchecked Sendable {
    private let player: AVAudioPlayerNode
    private let download: SongDownload
    private let format: AVAudioFormat
    /// Player calls can wait for the callbacks to return, so those only leave a note here.
    private let control = DispatchQueue(label: "net.mohome.kenopsia.feeder")
    private let reading = DispatchQueue(label: "net.mohome.kenopsia.feeder.read", qos: .userInitiated)
    private let space = DispatchSemaphore(value: 0)

    // Everything below is only touched with `lock` locked, and so is the player.
    private let lock = NSLock()
    private var isCancelled = false
    /// True until `play()`, and while the user has paused.
    private var isHeld = true
    /// True while there isn't enough sound yet.
    private var isWaiting = true
    private var isAtEnd = false
    private var failure: Error?
    /// Frames given to the player that it hasn't played.
    private var ahead = 0
    private var secondsNeeded = 1.0
    private var ready: CheckedContinuation<Double?, Error>?
    private var outcome: Result<Double?, Error>?
    private var duration = 0.0

    /// Playing has stopped to wait for the download (true), or goes on (false).
    var onWaiting: ((Bool) -> Void)?
    var onEnd: (() -> Void)?
    /// The download failed for good, and everything that did arrive has been played.
    var onFailure: ((Error) -> Void)?

    private static let secondsAhead = 20.0
    private var piece: Int { Int(format.sampleRate / 4) }

    init(player: AVAudioPlayerNode, download: SongDownload) {
        self.player = player
        self.download = download
        format = player.outputFormat(forBus: 0)
    }

    func start(at seconds: Double, expectedDuration: Double) {
        reading.async { [self] in
            do {
                guard let reader = try SongReader(download, format: format, expectedDuration: expectedDuration, from: seconds,
                                                  isCancelled: { [weak self] in self?.lock.withLock { self?.isCancelled } ?? true })
                else { lock.withLock { _ = settle(.success(nil)) }; return }
                lock.withLock { duration = expectedDuration > 0 ? expectedDuration : reader.duration }
                while let buffer = try reader.next(frames: AVAudioFrameCount(piece)) {
                    guard add(buffer) else { return }
                }
                finish(with: nil)
            } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                // At the start: another player may manage once the file is complete.
                // Further on: play what there is, as with a finished file.
                if !lock.withLock({ settle(.success(nil)) }) { finish(with: nil) }
            } catch {
                finish(with: error)
            }
        }
    }

    /// Waits until there is enough to begin. Gives the song's length, or nil if iOS can't
    /// play this kind of file before it is complete.
    func enoughToPlay() async throws -> Double? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    if let outcome { continuation.resume(with: outcome) } else { ready = continuation }
                }
            }
        } onCancel: { cancel() }
    }

    /// Plays, now or as soon as there is enough. False when it still has to wait.
    @discardableResult
    func play() -> Bool {
        lock.withLock {
            isHeld = false
            if !isWaiting { startPlayer() }
            return !isWaiting
        }
    }

    func pause() {
        lock.withLock {
            isHeld = true
            if !isCancelled { player.pause() }
        }
    }

    /// After this the feeder never touches the player again.
    func cancel() {
        lock.withLock {
            isCancelled = true
            settle(.failure(CancellationError()))
        }
        download.wake()
        space.signal()
    }

    // MARK: With `lock` locked
    private func startPlayer() {
        // play() crashes when the engine has just stopped, for instance because headphones
        // were unplugged. PlaybackService starts the song again in that case.
        guard !isCancelled, let engine = player.engine, engine.isRunning,
              !engine.outputConnectionPoints(for: player, outputBus: 0).isEmpty else { return }
        player.play()
    }

    @discardableResult
    private func settle(_ result: Result<Double?, Error>) -> Bool {
        guard outcome == nil else { return false }
        outcome = result
        ready?.resume(with: result)
        ready = nil
        return true
    }

    private func carryOnIfEnough() {
        guard isWaiting, isAtEnd || Double(ahead) >= secondsNeeded * format.sampleRate else { return }
        isWaiting = false
        let isFirst = outcome == nil
        settle(.success(duration))
        if !isHeld { startPlayer() }
        if !isFirst { onWaiting?(false) }
    }

    // MARK: Reading
    private func add(_ buffer: AVAudioPCMBuffer) -> Bool {
        let frames = Int(buffer.frameLength)
        lock.lock()
        guard !isCancelled else { lock.unlock(); return false }
        ahead += frames
        player.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { [weak self] _ in
            self?.control.async { self?.played(frames) }
        }
        carryOnIfEnough()
        while Double(ahead) > Self.secondsAhead * format.sampleRate, !isCancelled {
            lock.unlock()
            space.wait()
            lock.lock()
        }
        let goOn = !isCancelled
        lock.unlock()
        return goOn
    }

    private func finish(with error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled else { return }
        if let error, outcome == nil { settle(.failure(error)); return }
        failure = error
        isAtEnd = true
        // One silent frame after the last sound tells when the song is over.
        if let mark = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1) {
            mark.frameLength = 1
            player.scheduleBuffer(mark, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.control.async { self?.ended() }
            }
        }
        carryOnIfEnough()
    }

    private func played(_ frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        ahead -= frames
        space.signal()
        guard !isCancelled, !isWaiting, !isAtEnd, ahead <= piece else { return }
        isWaiting = true
        // A connection that was too slow once will be again, so gather more this time.
        secondsNeeded = 5
        player.pause()
        onWaiting?(true)
    }

    private func ended() {
        let (skip, error) = lock.withLock { (isCancelled, failure) }
        guard !skip else { return }
        if let error { onFailure?(error) } else { onEnd?() }
    }
}
