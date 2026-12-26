import SwiftUI

// MARK: - SpectrumView
/// The retro LED spectrum analyser. It draws itself, so the rest of Now Playing doesn't have
/// to redraw with every movement of the bars.
struct SpectrumView: View {
    let meter: SpectrumMeter
    let isPlaying: Bool

    @State private var bars = SpectrumBars()
    /// Stops drawing once the bars have come down after a pause.
    @State private var isAtRest = false

    var body: some View {
        let isFrozen = isInDemoMode
        TimelineView(.animation(minimumInterval: 1 / SpectrumMeter.framesPerSecond, paused: isAtRest)) { timeline in
            Canvas { context, size in
                if isFrozen { bars.freeze() } else {
                    // Using the frame's own time also tells SwiftUI that there is something new to draw.
                    let now = CACurrentMediaTime() + timeline.date.timeIntervalSinceNow
                    bars.advance(to: now, magnitudes: isPlaying ? meter.levels(at: now) : [])
                }
                Self.draw(bars, in: &context, size: size)
            }
        }
        .accessibilityHidden(true)
        .onAppear { meter.startWatching() }
        .onDisappear { meter.stopWatching() }
        .task(id: isPlaying) {
            isAtRest = false
            guard !isPlaying else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { isAtRest = true }
        }
    }

    private var isInDemoMode: Bool {
        #if DEBUG
        return DemoDataProvider.isActive
        #else
        return false
        #endif
    }

    private static let segments = 10

    private static func draw(_ bars: SpectrumBars, in context: inout GraphicsContext, size: CGSize) {
        let count = bars.levels.count
        let width = (size.width - CGFloat(count - 1) * 3) / CGFloat(count)
        let height = (size.height - CGFloat(segments - 1)) / CGFloat(segments)
        // One path per colour: a few fills instead of 140.
        var unlit = Path(), lit = [Path](repeating: Path(), count: 3), held = lit
        for bar in 0..<count {
            let litCount = Int(bars.levels[bar] * CGFloat(segments))
            let peak = min(Int(bars.peaks[bar] * CGFloat(segments)), segments - 1)
            for segment in 0..<segments {
                let rect = CGRect(x: CGFloat(bar) * (width + 3),
                                  y: size.height - CGFloat(segment + 1) * height - CGFloat(segment),
                                  width: width, height: height)
                if segment < litCount { lit[tone(segment)].addRect(rect) }
                else if segment == peak, peak > litCount { held[tone(segment)].addRect(rect) }
                else { unlit.addRect(rect) }
            }
        }
        context.fill(unlit, with: .color(.white.opacity(0.05)))
        for (index, colour) in colours.enumerated() {
            context.fill(lit[index], with: .color(colour))
            context.fill(held[index], with: .color(colour.opacity(0.75)))
        }
    }

    /// Phosphor green, amber, red.
    private static let colours = [Color(red: 0.10, green: 0.95, blue: 0.30),
                                  Color(red: 1.00, green: 0.75, blue: 0.00),
                                  Color(red: 1.00, green: 0.20, blue: 0.10)]

    private static func tone(_ segment: Int) -> Int {
        let height = CGFloat(segment) / CGFloat(segments - 1)
        return height < 0.60 ? 0 : height < 0.85 ? 1 : 2
    }
}

// MARK: - SpectrumBars
/// Heights of the bars, 0 to 1. They rise fast, fall slowly, and leave their peak behind.
/// Goes by time, so it looks the same at any frame rate.
final class SpectrumBars {
    private(set) var levels = [CGFloat](repeating: 0, count: SpectrumMeter.bandCount)
    private(set) var peaks = [CGFloat](repeating: 0, count: SpectrumMeter.bandCount)
    private var heldSince = [CFTimeInterval](repeating: 0, count: SpectrumMeter.bandCount)
    private var last: CFTimeInterval?

    /// A fixed picture for App Store screenshots.
    func freeze() {
        levels = [0.52, 0.68, 0.78, 0.84, 0.73, 0.62, 0.68, 0.56, 0.47, 0.42, 0.37, 0.32, 0.27, 0.22]
        peaks = levels.map { min(1, $0 + 0.06) }
    }

    func advance(to time: CFTimeInterval, magnitudes: [Float]) {
        let passed = min(0.1, max(0, time - (last ?? time)))
        last = time
        let rise = 1 - exp(-passed / 0.025), fall = 1 - exp(-passed / 0.13)
        for bar in levels.indices {
            let target = bar < magnitudes.count ? Self.height(magnitudes[bar], band: bar) : 0
            levels[bar] += (target - levels[bar]) * (target > levels[bar] ? rise : fall)
            if levels[bar] >= peaks[bar] {
                peaks[bar] = levels[bar]
                heldSince[bar] = time
            } else if time - heldSince[bar] > 0.8 {
                peaks[bar] = max(levels[bar], peaks[bar] - 0.4 * passed)
            }
        }
    }

    /// 54 dB from bottom to top. Music gets quieter towards the high notes, so higher bands
    /// are lifted a little; otherwise the right side would hardly move.
    static func height(_ magnitude: Float, band: Int) -> CGFloat {
        guard magnitude > 0 else { return 0 }
        let decibels = 20 * log10(magnitude) + 1.5 * Float(band)
        return CGFloat(max(0, min(1, (decibels + 60) / 54)))
    }
}
