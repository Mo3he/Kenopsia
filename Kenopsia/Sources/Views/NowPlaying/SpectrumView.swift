import SwiftUI

// MARK: - VisualizerStyle
enum VisualizerStyle: String, CaseIterable {
    case retro, mirror, wave, scope

    static let settingKey = "visualizerStyle"

    var displayName: String {
        switch self {
        case .retro: "Retro"
        case .mirror: "Mirror"
        case .wave: "Wave"
        case .scope: "Scope"
        }
    }

    /// Whether it goes from low notes to high ones. The scope shows the sound wave itself.
    var showsFrequencies: Bool { self != .scope }

    var next: VisualizerStyle {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

// MARK: - VisualizerView
/// The visualizer in Now Playing. A tap shows the next style; the dots say there are more.
struct VisualizerView: View {
    let meter: SpectrumMeter
    let isPlaying: Bool

    @AppStorage(VisualizerStyle.settingKey) private var style = VisualizerStyle.retro
    @State private var showsName = false
    /// Goes up with every tap, so the name stays for a moment after the last one.
    @State private var taps = 0

    var body: some View {
        Button {
            style = style.next
            taps += 1
        } label: {
            VStack(spacing: 4) {
                SpectrumView(meter: meter, isPlaying: isPlaying, style: style)
                    .frame(height: 40)
                    .overlay {
                        if showsName {
                            Text(style.displayName)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(.black.opacity(0.75), in: Capsule())
                                .transition(.opacity)
                        }
                    }
                frequencies.opacity(style.showsFrequencies ? 1 : 0)
                HStack(spacing: 5) {
                    ForEach(VisualizerStyle.allCases, id: \.self) { other in
                        Circle()
                            .fill(.white.opacity(other == style ? 0.7 : 0.2))
                            .frame(width: 4, height: 4)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Visualizer")
        .accessibilityValue(style.displayName)
        .accessibilityHint("Shows the next style")
        .task(id: taps) {
            guard taps > 0 else { return }
            withAnimation(.easeOut(duration: 0.15)) { showsName = true }
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { withAnimation(.easeIn(duration: 0.3)) { showsName = false } }
        }
    }

    private var frequencies: some View {
        HStack(alignment: .top, spacing: 0) {
            Text("32").frame(maxWidth: .infinity, alignment: .leading)
            Text("100").frame(maxWidth: .infinity)
            Text("500").frame(maxWidth: .infinity)
            Text("2K").frame(maxWidth: .infinity)
            Text("8K").frame(maxWidth: .infinity)
            Text("16K").frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.system(size: 7, weight: .semibold, design: .monospaced))
        .tracking(0.3)
        .foregroundStyle(.white.opacity(0.2))
    }
}

// MARK: - SpectrumView
/// Draws the sound in one of the styles. It draws itself, so the rest of Now Playing doesn't
/// have to redraw with every movement.
struct SpectrumView: View {
    let meter: SpectrumMeter
    let isPlaying: Bool
    let style: VisualizerStyle
    @Environment(\.kAccent) private var accent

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
                    bars.advance(to: now, magnitudes: isPlaying ? meter.levels(at: now) : [],
                                 wave: isPlaying && style == .scope ? meter.wave(at: now) : [])
                }
                switch style {
                case .retro: Self.drawRetro(bars, in: &context, size: size)
                case .mirror: Self.drawMirror(bars, in: &context, size: size, accent: accent)
                case .wave: Self.drawWave(bars, in: &context, size: size, accent: accent)
                case .scope: Self.drawScope(bars, in: &context, size: size, accent: accent)
                }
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

    /// Round bars that grow from the middle, up and down.
    private static func drawMirror(_ bars: SpectrumBars, in context: inout GraphicsContext, size: CGSize, accent: Color) {
        // Twice as many as there are bands, with the ones in between halfway.
        let heights = (0..<(bars.levels.count * 2 - 1)).map { index in
            (bars.levels[index / 2] + bars.levels[(index + 1) / 2]) / 2
        }
        let step = size.width / CGFloat(heights.count), width = step * 0.55
        var path = Path()
        for (index, level) in heights.enumerated() {
            let height = max(width, level * size.height)
            path.addRoundedRect(in: CGRect(x: (CGFloat(index) + 0.5) * step - width / 2, y: (size.height - height) / 2,
                                           width: width, height: height),
                                cornerSize: CGSize(width: width / 2, height: width / 2))
        }
        context.fill(path, with: .linearGradient(Gradient(colors: [accent.opacity(0.45), accent, accent.opacity(0.45)]),
                                                 startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
    }

    /// A smooth hill over all the bands.
    private static func drawWave(_ bars: SpectrumBars, in context: inout GraphicsContext, size: CGSize, accent: Color) {
        let floor = size.height - 1
        let points = bars.levels.enumerated().map { index, level in
            CGPoint(x: size.width * CGFloat(index) / CGFloat(bars.levels.count - 1), y: floor - level * (size.height - 3))
        }
        let line = smoothLine(through: points)
        var area = line
        area.addLine(to: CGPoint(x: size.width, y: size.height))
        area.addLine(to: CGPoint(x: 0, y: size.height))
        area.closeSubpath()
        context.fill(area, with: .linearGradient(Gradient(colors: [accent.opacity(0.55), accent.opacity(0.05)]),
                                                 startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
        context.stroke(line, with: .color(accent), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
    }

    /// The sound wave itself, as on an oscilloscope.
    private static func drawScope(_ bars: SpectrumBars, in context: inout GraphicsContext, size: CGSize, accent: Color) {
        let middle = size.height / 2
        let points = bars.wave.enumerated().map { index, value in
            CGPoint(x: size.width * CGFloat(index) / CGFloat(bars.wave.count - 1), y: middle - value * (middle - 2))
        }
        var line = Path()
        line.addLines(points)
        context.stroke(line, with: .color(accent.opacity(0.25)), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
        context.stroke(line, with: .color(accent), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
    }

    private static func smoothLine(through points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        for index in 0..<(points.count - 1) {
            // Each bend follows from the points on either side.
            let before = points[max(0, index - 1)], a = points[index]
            let b = points[index + 1], after = points[min(points.count - 1, index + 2)]
            path.addCurve(to: b, control1: CGPoint(x: a.x + (b.x - before.x) / 6, y: a.y + (b.y - before.y) / 6),
                          control2: CGPoint(x: b.x - (after.x - a.x) / 6, y: b.y - (after.y - a.y) / 6))
        }
        return path
    }

    private static let segments = 10

    /// The LED bars of an old hi-fi.
    private static func drawRetro(_ bars: SpectrumBars, in context: inout GraphicsContext, size: CGSize) {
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
    /// The sound wave, -1 to 1. Sinks to a flat line when the sound stops.
    private(set) var wave = [CGFloat](repeating: 0, count: SpectrumMeter.wavePoints)
    private var last: CFTimeInterval?

    /// A fixed picture for App Store screenshots.
    func freeze() {
        levels = [0.52, 0.68, 0.78, 0.84, 0.73, 0.62, 0.68, 0.56, 0.47, 0.42, 0.37, 0.32, 0.27, 0.22]
        peaks = levels.map { min(1, $0 + 0.06) }
        wave = wave.indices.map { index in
            let x = Double(index) / 128 * 2 * .pi
            return CGFloat(0.5 * sin(x * 3) + 0.25 * sin(x * 7 + 1) + 0.12 * sin(x * 13))
        }
    }

    func advance(to time: CFTimeInterval, magnitudes: [Float], wave sound: [Float] = []) {
        let passed = min(0.1, max(0, time - (last ?? time)))
        last = time
        let rise = 1 - exp(-passed / 0.025), fall = 1 - exp(-passed / 0.13)
        for point in wave.indices {
            // Quiet music should move too, and loud music stay inside.
            let target = point < sound.count ? CGFloat(tanh(sound[point] * 2)) : 0
            wave[point] = sound.isEmpty ? wave[point] * (1 - fall) : target
        }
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
