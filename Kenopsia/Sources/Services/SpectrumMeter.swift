import Accelerate
import AVFoundation
import QuartzCore

// MARK: - SpectrumMeter
/// Works out the spectrum of what is playing, for the analyser in Now Playing.
///
/// iOS hands over the sound in blocks of about a tenth of a second. Each block is cut into
/// 60 spectra a second, and they are shown one after the other while the next block plays,
/// so the bars move smoothly and about one block behind.
final class SpectrumMeter: @unchecked Sendable {
    static let bandCount = 14
    static let framesPerSecond = 60.0

    /// One picture of the sound.
    private struct Frame {
        let time: CFTimeInterval
        let bands: [Float]
        let wave: [Float]
    }

    /// Points in the picture of the sound wave.
    static let wavePoints = 128

    /// 14 log-spaced bands: 32 Hz to 16 kHz.
    private let bandEdges: [Float] = [20, 40, 63, 100, 160, 250, 400, 630,
                                      1000, 1600, 2500, 4000, 6300, 10000, 20000]
    private let size = 2048
    private let log2Size = vDSP_Length(11)
    private let setup: FFTSetup
    private let window: [Float]
    /// Keeps the work off the audio thread. Owns `recent`.
    private let queue = DispatchQueue(label: "kenopsia.metering", qos: .userInitiated)
    private var recent: [Float]

    private let lock = NSLock()
    private var frames: [Frame] = []
    private var watchers = 0
    private var lastBlock: CFTimeInterval = 0
    private var soundDelay: Double = 0

    init() {
        setup = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2))!
        var hann = [Float](repeating: 0, count: size)
        vDSP_hann_window(&hann, vDSP_Length(size), Int32(vDSP_HANN_NORM))
        window = hann
        recent = [Float](repeating: 0, count: size)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    // MARK: - Reading
    /// Nothing is calculated while nobody is looking.
    func startWatching() { lock.withLock { watchers += 1 } }
    func stopWatching() {
        lock.withLock {
            watchers = max(0, watchers - 1)
            if watchers == 0 { frames = [] }
        }
    }

    /// Magnitude per band, 0 to 1, for this moment (`CACurrentMediaTime`).
    func levels(at time: CFTimeInterval) -> [Float] {
        frame(at: time)?.bands ?? [Float](repeating: 0, count: Self.bandCount)
    }

    /// The sound wave itself, -1 to 1, for this moment. Empty when nothing plays.
    func wave(at time: CFTimeInterval) -> [Float] { frame(at: time)?.wave ?? [] }

    private func frame(at time: CFTimeInterval) -> Frame? {
        lock.withLock {
            guard let index = frames.lastIndex(where: { $0.time <= time }),
                  time - frames[index].time < 0.25 else { return nil }
            frames.removeFirst(index)
            return frames[0]
        }
    }

    /// How much later the sound is heard than it is played: little on the phone itself, up to
    /// two seconds with AirPlay. The bars wait for it.
    func setSoundDelay(_ seconds: Double) { lock.withLock { soundDelay = min(max(0, seconds), 3) } }

    /// Seconds since the engine last handed over sound.
    func silence(at time: CFTimeInterval) -> Double { lock.withLock { time - lastBlock } }

    // MARK: - Writing
    /// Called on the audio thread with what was just played.
    func add(_ buffer: AVAudioPCMBuffer) {
        let now = CACurrentMediaTime()
        let (isWatched, delay) = lock.withLock { () -> (Bool, Double) in
            lastBlock = now
            return (watchers > 0, soundDelay)
        }
        guard isWatched, let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let count = Int(buffer.frameLength)
        var mono = [Float](repeating: 0, count: count)
        let used = min(Int(buffer.format.channelCount), 2)
        for channel in 0..<used { vDSP_vadd(mono, 1, channels[channel], 1, &mono, 1, vDSP_Length(count)) }
        var share = 1 / Float(used)
        vDSP_vsmul(mono, 1, &share, &mono, 1, vDSP_Length(count))
        let rate = buffer.format.sampleRate
        queue.async { [weak self] in self?.process(mono, sampleRate: rate, arrivedAt: now + delay) }
    }

    func reset() {
        lock.withLock { frames = [] }
        queue.async { [weak self] in
            guard let self else { return }
            recent = [Float](repeating: 0, count: size)
        }
    }

    /// `arrivedAt` is when the block's first spectrum is due on screen.
    func process(_ block: [Float], sampleRate: Double, arrivedAt: CFTimeInterval) {
        let samples = recent + block
        let hop = max(1, Int(sampleRate / Self.framesPerSecond))
        var new: [Frame] = []
        for end in stride(from: min(hop, block.count), through: block.count, by: hop) {
            let latest = samples[end..<(end + size)]
            new.append(Frame(time: arrivedAt + Double(end - min(hop, block.count)) / sampleRate,
                             bands: spectrum(of: latest, sampleRate: Float(sampleRate)), wave: Self.wave(of: latest)))
        }
        recent = Array(samples.suffix(size))
        lock.withLock {
            guard let first = new.first?.time else { return }
            // Blocks don't arrive exactly on time; the newest one wins.
            frames.removeAll { $0.time >= first }
            frames.append(contentsOf: new)
        }
    }

    /// Starts where the wave rises through the middle, so that it doesn't jump about.
    private static func wave(of samples: ArraySlice<Float>) -> [Float] {
        let step = 8, length = wavePoints * step
        let latestStart = samples.endIndex - length
        let start = (samples.startIndex + 1..<latestStart).first { samples[$0 - 1] < 0 && samples[$0] >= 0 } ?? latestStart
        return (0..<wavePoints).map { vDSP.mean(samples[(start + $0 * step)..<(start + ($0 + 1) * step)]) }
    }

    private func spectrum(of samples: ArraySlice<Float>, sampleRate: Float) -> [Float] {
        let half = size / 2
        var windowed = [Float](repeating: 0, count: size)
        samples.withUnsafeBufferPointer { vDSP_vmul($0.baseAddress!, 1, window, 1, &windowed, 1, vDSP_Length(size)) }

        var real = [Float](repeating: 0, count: half), imaginary = real, magnitudes = real
        real.withUnsafeMutableBufferPointer { r in
            imaginary.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                windowed.withUnsafeBufferPointer {
                    $0.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2Size, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &magnitudes, 1, vDSP_Length(half))
            }
        }
        // A full-scale tone is about 1.
        var scale = 2 / Float(size)
        vDSP_vsmul(magnitudes, 1, &scale, &magnitudes, 1, vDSP_Length(half))

        let perBin = sampleRate / Float(size)
        return (0..<Self.bandCount).map { band in
            let low = max(1, Int(bandEdges[band] / perBin))
            let high = min(half - 1, Int(bandEdges[band + 1] / perBin))
            guard high >= low else { return 0 }
            return vDSP.mean(magnitudes[low...high])
        }
    }
}
