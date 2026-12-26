import SwiftUI

// MARK: - VisualizerStyle
enum VisualizerStyle: String, CaseIterable {
    case retro, rainbow, threads, pulse, dots, wave, scope

    static let settingKey = "visualizerStyle"

    var displayName: String {
        switch self {
        case .retro: "Retro"
        case .rainbow: "Rainbow"
        case .threads: "Threads"
        case .pulse: "Pulse"
        case .dots: "Dots"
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
                Self.draw(style, bars, in: &context, size: size, accent: accent)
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

    static func draw(_ style: VisualizerStyle, _ bars: SpectrumBars, in context: inout GraphicsContext, size: CGSize, accent: Color) {
        switch style {
        case .retro: drawRetro(bars, in: &context, size: size)
        case .rainbow: drawRainbow(bars, in: &context, size: size)
        case .threads: drawThreads(bars, in: &context, size: size)
        case .pulse: drawPulse(bars, in: &context, size: size)
        case .dots: drawDots(bars, in: &context, size: size)
        case .wave: drawWave(bars, in: &context, size: size, accent: accent)
        case .scope: drawScope(bars, in: &context, size: size, accent: accent)
        }
    }

    /// From low notes to high ones.
    private static let rainbow = [Color(red: 0.95, green: 0.25, blue: 0.60), Color(red: 1.00, green: 0.55, blue: 0.15),
                                  Color(red: 0.98, green: 0.85, blue: 0.20), Color(red: 0.45, green: 0.88, blue: 0.35),
                                  Color(red: 0.15, green: 0.82, blue: 0.75), Color(red: 0.25, green: 0.60, blue: 1.00),
                                  Color(red: 0.62, green: 0.38, blue: 1.00)]

    /// The level at a place between 0 and 1, with a smooth way from one band to the next.
    private static func level(_ levels: [CGFloat], at place: CGFloat) -> CGFloat {
        let position = min(max(place, 0), 1) * CGFloat(levels.count - 1)
        let band = min(Int(position), levels.count - 2), part = position - CGFloat(band)
        return levels[band] + (levels[band + 1] - levels[band]) * (1 - cos(part * .pi)) / 2
    }

    /// One hill for every two bands, with a dip on either side.
    private static func hills(_ levels: [CGFloat]) -> [CGFloat] {
        let tops = stride(from: 0, to: levels.count - 1, by: 2).map { max(levels[$0], levels[$0 + 1]) }
        var heights = [CGFloat(0)]
        for (index, top) in tops.enumerated() {
            heights.append(top)
            heights.append(index == tops.count - 1 ? 0 : min(top, tops[index + 1]) * 0.3)
        }
        return heights
    }

    /// Bars in all colours, with their peaks in violet and a reflection below.
    private static func drawRainbow(_ bars: SpectrumBars, in context: inout GraphicsContext, size: CGSize) {
        let count = max(1, Int(size.width / 6)), step = size.width / CGFloat(count), width = step * 0.7
        let floor = size.height * 0.72
        var lit = Path(), held = Path(), mirrored = Path()
        for index in 0..<count {
            let place = (CGFloat(index) + 0.5) / CGFloat(count), x = (CGFloat(index) + 0.5) * step - width / 2
            let height = max(1, level(bars.levels, at: place) * floor), peak = max(height, level(bars.peaks, at: place) * floor)
            lit.addRect(CGRect(x: x, y: floor - height, width: width, height: height))
            held.addRect(CGRect(x: x, y: floor - peak, width: width, height: peak - height))
            mirrored.addRect(CGRect(x: x, y: floor + 1, width: width, height: height * 0.38))
        }
        let colours = GraphicsContext.Shading.linearGradient(Gradient(colors: rainbow), startPoint: .zero,
                                                             endPoint: CGPoint(x: size.width, y: 0))
        context.fill(held, with: .color(rainbow[6].opacity(0.6)))
        context.fill(lit, with: colours)
        context.opacity = 0.3
        context.fill(mirrored, with: colours)
    }

    /// Fine lines that swell up and down, one bundle for every two bands.
    private static func drawThreads(_ bars: SpectrumBars, in context: inout GraphicsContext, size: CGSize) {
        let middle = size.height / 2, bundles = bars.levels.count / 2, lines = 6
        let step = size.width / CGFloat(bundles)
        for bundle in 0..<bundles {
            let height = max(bars.levels[bundle * 2], bars.levels[bundle * 2 + 1]) * (middle - 1)
            let centre = (CGFloat(bundle) + 0.5) * step, reach = step * 0.62
            var path = Path()
            for line in 1...lines {
                let top = height * CGFloat(line) / CGFloat(lines)
                for side in [-top, top] {
                    path.move(to: CGPoint(x: centre - reach, y: middle))
                    path.addCurve(to: CGPoint(x: centre, y: middle + side), control1: CGPoint(x: centre - reach * 0.45, y: middle),
                                  control2: CGPoint(x: centre - reach * 0.4, y: middle + side))
                    path.addCurve(to: CGPoint(x: centre + reach, y: middle), control1: CGPoint(x: centre + reach * 0.4, y: middle + side),
                                  control2: CGPoint(x: centre + reach * 0.45, y: middle))
                }
            }
            context.stroke(path, with: .color(rainbow[bundle % rainbow.count]), lineWidth: 0.8)
        }
    }

    /// Two soft shapes around the middle: the sound, and behind it the peaks.
    private static func drawPulse(_ bars: SpectrumBars, in context: inout GraphicsContext, size: CGSize) {
        let middle = size.height / 2
        func shape(_ levels: [CGFloat]) -> Path {
            let heights = hills(levels).map { max(0.02, $0) * (middle - 1) }
            let step = size.width / CGFloat(heights.count - 1)
            let top = heights.enumerated().map { CGPoint(x: CGFloat($0) * step, y: middle - $1) }
            // In one go along the top and back along the bottom: two halves would leave a line.
            return smoothLine(through: top + top.reversed().map { CGPoint(x: $0.x, y: size.height - $0.y) })
        }
        let across = CGPoint(x: size.width, y: 0)
        context.fill(shape(bars.peaks), with: .linearGradient(Gradient(colors: [Color(red: 0.90, green: 0.10, blue: 0.42), rainbow[6].opacity(0.5)]),
                                                              startPoint: .zero, endPoint: across))
        context.fill(shape(bars.levels), with: .linearGradient(Gradient(colors: [Color(red: 0.80, green: 0.35, blue: 1), rainbow[5]]),
                                                               startPoint: .zero, endPoint: across))
    }

    /// A grid of dots that get smaller towards the edge of the sound.
    private static func drawDots(_ bars: SpectrumBars, in context: inout GraphicsContext, size: CGSize) {
        let step: CGFloat = size.width > 500 ? 5 : 4, columns = Int(size.width / step), rows = Int(size.height / 2 / step)
        guard columns > 1 else { return }
        let hills = hills(bars.levels)
        let left = (size.width - CGFloat(columns - 1) * step) / 2, middle = size.height / 2
        var path = Path()
        for column in 0..<columns {
            let height = level(hills, at: CGFloat(column) / CGFloat(columns - 1)) * CGFloat(rows) + 0.5
            for row in 0...rows {
                let share = min(1, height - CGFloat(row))
                guard share > 0.1 else { break }
                let width = step * 0.8 * (0.35 + 0.65 * share), x = left + CGFloat(column) * step - width / 2
                for y in row == 0 ? [middle] : [middle - CGFloat(row) * step, middle + CGFloat(row) * step] {
                    path.addEllipse(in: CGRect(x: x, y: y - width / 2, width: width, height: width))
                }
            }
        }
        context.fill(path, with: .linearGradient(Gradient(colors: [rainbow[1], rainbow[2]]), startPoint: .zero,
                                                 endPoint: CGPoint(x: size.width, y: 0)))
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
