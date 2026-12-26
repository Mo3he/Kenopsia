import SwiftUI
import AVKit
import MediaPlayer

// MARK: - NowPlayingView
struct NowPlayingView: View {
    @EnvironmentObject var player: PlayerViewModel
    @StateObject private var castService = ChromecastService.shared
    @Environment(\.kAccent) var accent
    @AppStorage("vuMeterEnabled") var vuMeterEnabled = true
    @State private var showingLyrics = false
    @State private var showingEQ = false
    @State private var showingTagEditor = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.kBackground.ignoresSafeArea()
            GeometryReader { geo in
                let isWide = geo.size.width > geo.size.height
                content(isWide: isWide, isShort: isWide && geo.size.height < 480)
            }
        }
        .foregroundStyle(.white)
        .sheet(isPresented: $showingEQ) {
            EQView().environmentObject(player)
        }
        .sheet(isPresented: $player.showingQueue) {
            QueueView().environmentObject(player)
        }
        .sheet(isPresented: $showingTagEditor) {
            if let track = player.queue.currentTrack {
                NavigationStack {
                    TagEditorView(track: track)
                }
            }
        }
    }

    /// One column, or the cover beside the controls where there is more width than height.
    /// `isShort` is a phone on its side: only what fits is shown.
    private func content(isWide: Bool, isShort: Bool) -> some View {
        // The same views in either layout, so turning or unfolding keeps lyrics in place.
        let columns = isWide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return VStack(spacing: 0) {
            if !isShort { handleBar }
            breadcrumb(showsClose: isShort)
                .padding(.top, 4)

            columns {
                cover(isWide: isWide)
                controls(isWide: isWide, isShort: isShort)
            }
        }
    }

    private func cover(isWide: Bool) -> some View {
        Group {
            if showingLyrics {
                lyricsDisplay
            } else {
                artworkDisplay(isWide: isWide)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var lyricsDisplay: some View {
        VStack(spacing: 0) {
            HStack {
                Text("LYRICS")
                    .font(.system(size: 12, weight: .bold))
                    .tracking(1.5)
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                Button(action: toggleLyrics) {
                    Label("Show Cover", systemImage: "photo")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.white.opacity(0.12), in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            .padding(.horizontal, 24)

            Group {
                if !player.lyrics.isEmpty {
                    TimedLyricsView(lines: player.lyrics)
                        // A new song starts at its own first line.
                        .id(player.lyrics.first?.id)
                } else if player.isLoadingLyrics {
                    ProgressView("Looking for lyrics…")
                        .tint(.white)
                        .foregroundStyle(.white.opacity(0.6))
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "quote.bubble")
                            .font(.system(size: 32))
                            .foregroundStyle(.white.opacity(0.4))
                        Text("No lyrics found for this song")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .transition(.opacity)
    }

    private func toggleLyrics() {
        withAnimation(.easeInOut(duration: 0.25)) { showingLyrics.toggle() }
    }

    private func controls(isWide: Bool, isShort: Bool) -> some View {
        VStack(spacing: 0) {
            // Beside the cover: in the middle. Upright, the cover gets all the room that is left.
            if isWide { Spacer(minLength: 0) }

            trackInfo
                .padding(.top, isShort ? 0 : 14)

            if let problem = player.playbackError {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 6)
            }

            if !isShort || player.playbackError == nil {
                audioInfoRow
            }

            progressSection
                .padding(.horizontal, 24)
                .padding(.bottom, 8)

            if vuMeterEnabled, !isShort, !isAppleMusicTrack, !castService.isCasting, player.canShowSpectrum {
                VisualizerView(meter: player.meter, isPlaying: player.state.status == .playing)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 14)
            }

            TransportControls()
                .environmentObject(player)
                .padding(.horizontal, 24)
                .padding(.bottom, isShort ? 6 : 12)

            volumeRow
                .padding(.horizontal, 32)
                .padding(.bottom, isShort ? 4 : 8)

            bottomToolbar
                .padding(.vertical, isShort ? 4 : 14)

            if isWide { Spacer(minLength: 0) }
        }
        .frame(maxWidth: isWide ? 480 : .infinity)
    }

    // MARK: - Sub-views

    private var handleBar: some View {
        RoundedRectangle(cornerRadius: 2.5)
            .fill(Color.white.opacity(0.18))
            .frame(width: 36, height: 4)
            .padding(.top, 12)
            .padding(.bottom, 6)
    }

    private func breadcrumb(showsClose: Bool) -> some View {
        HStack(spacing: 6) {
            // On its side a phone shows this full screen, with no edge to pull down.
            if showsClose {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 44, height: 32, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close")
            }
            Text("NOW PLAYING")
                .foregroundStyle(.white.opacity(0.75))
            Spacer()
            SleepTimerMenu()
        }
        .font(.system(size: 12, weight: .bold))
        .tracking(1.5)
        .padding(.horizontal, 24)
        .padding(.bottom, 10)
    }

    private func artworkDisplay(isWide: Bool) -> some View {
        AlbumArtView(
            cacheKey: player.queue.currentTrack?.artworkCacheKey ?? player.state.nowPlayingArtworkCacheKey
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, isWide ? 24 : 40)
        .padding(.bottom, isWide ? 16 : 0)
        .onTapGesture(perform: toggleLyrics)
        .transition(.opacity)
    }

    private var trackInfo: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text(player.queue.currentTrack?.title ?? "NOT PLAYING")
                    .font(.system(.title3, design: .default).bold())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text((player.queue.currentTrack?.artist ?? "").uppercased())
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1.0)
                        .foregroundStyle(.white.opacity(0.4))
                    if let year = player.queue.currentTrack?.year {
                        Text("·").foregroundStyle(.white.opacity(0.2))
                        Text(String(year))
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(0.5)
                            .foregroundStyle(.white.opacity(0.3))
                    }
                }
            }
            Spacer()
            Button {
                player.toggleFavourite()
            } label: {
                Image(systemName: player.queue.currentTrack?.isFavourited == true ? "heart.fill" : "heart")
                    .foregroundStyle(
                        player.queue.currentTrack?.isFavourited == true ? accent : Color.white.opacity(0.35)
                    )
            }
            .font(.title2)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 6)
    }

    private var progressSection: some View {
        VStack(spacing: 6) {
            ScrubBar()
                .environmentObject(player)
            PlaybackTimes(duration: player.state.durationSeconds)
        }
    }

    private var audioInfoRow: some View {
        Group {
            if let track = player.queue.currentTrack {
                HStack(spacing: 8) {
                    FormatBadge(track: track)
                    if track.isLossless {
                        audioChip("LOSSLESS")
                    } else if let bps = track.bitrateBps, bps > 0 {
                        audioChip("\(bps / 1000) KBPS")
                    }
                    if let rate = track.sampleRateHz {
                        audioChip(String(format: "%.1f KHZ", Double(rate) / 1000.0))
                    }
                    if let depth = track.bitDepth {
                        audioChip("\(depth)-BIT")
                    }
                    if let channels = track.channelCount {
                        audioChip(channels == 1 ? "MONO" : "STEREO")
                    }
                    Spacer()
                }
                .padding(.horizontal, 24)
                .padding(.top, 4)
                .padding(.bottom, 10)
            }
        }
    }

    private func audioChip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 8, weight: .semibold, design: .monospaced))
            .tracking(0.5)
            .foregroundStyle(.white.opacity(0.3))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .overlay(
                RoundedRectangle(cornerRadius: 2)
                    .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
            )
    }

    private var volumeRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.35))
            if castService.isCasting {
                // When casting, MPVolumeView controls the phone — not the Cast device.
                // Use a real slider wired directly to the Cast session volume instead.
                Slider(
                    value: Binding(
                        get: { Double(castService.castDeviceVolume) },
                        set: { castService.setVolume(Float($0)) }
                    ),
                    in: 0...1
                )
                .tint(accent)
                .frame(height: 28)
            } else if isInDemoMode {
                // MPVolumeView is always blank on the simulator; show a static fake slider.
                Slider(value: .constant(0.72))
                    .tint(accent)
                    .frame(height: 28)
                    .allowsHitTesting(false)
            } else {
                SystemVolumeSlider(tintColor: UIColor(accent))
                    .frame(height: 28)
            }
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.35))
        }
    }

    private var bottomToolbar: some View {
        HStack {
            Button(action: toggleLyrics) {
                VStack(spacing: 3) {
                    Image(systemName: showingLyrics ? "quote.bubble.fill" : "quote.bubble").frame(height: 22)
                    Text("LYRICS")
                        .font(.system(size: 8, weight: .bold))
                        .tracking(1)
                }
                .foregroundStyle(showingLyrics ? accent : .white.opacity(0.45))
            }
            .accessibilityLabel("Lyrics")
            .accessibilityValue(showingLyrics ? "On" : "Off")
            Spacer()
            Button { showingEQ.toggle() } label: {
                VStack(spacing: 3) {
                    Image(systemName: "slider.horizontal.3").frame(height: 22)
                    Text("EQ")
                        .font(.system(size: 8, weight: .bold))
                        .tracking(1)
                }
            }
            Spacer()
            Button { player.showingQueue.toggle() } label: {
                VStack(spacing: 3) {
                    Image(systemName: "list.bullet").frame(height: 22)
                    Text("QUEUE")
                        .font(.system(size: 8, weight: .bold))
                        .tracking(1)
                }
            }
            Spacer()
            Button {
                guard player.queue.currentTrack != nil else { return }
                showingTagEditor = true
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: "tag").frame(height: 22)
                    Text("TAG")
                        .font(.system(size: 8, weight: .bold))
                        .tracking(1)
                }
            }
            .disabled(player.queue.currentTrack == nil)
            Spacer()
            VStack(spacing: 3) {
                AirPlayButtonView()
                    .frame(width: 22, height: 22)
                Text("OUTPUT")
                    .font(.system(size: 8, weight: .bold))
                    .tracking(1)
                    .foregroundStyle(.white.opacity(0.45))
            }
            Spacer()
            VStack(spacing: 3) {
                CastButtonView(tintColor: castService.isCasting ? UIColor(accent) : .white.withAlphaComponent(0.45))
                    .frame(width: 22, height: 22)
                Text(castService.isCasting ? "CASTING" : "CAST")
                    .font(.system(size: 8, weight: .bold))
                    .tracking(1)
                    .foregroundStyle(castService.isCasting ? accent : .white.opacity(0.45))
            }
            Spacer()
            ShareLink(
                item: shareText,
                subject: Text("Listening to")
            ) {
                VStack(spacing: 3) {
                    Image(systemName: "square.and.arrow.up").frame(height: 22)
                    Text("SHARE")
                        .font(.system(size: 8, weight: .bold))
                        .tracking(1)
                }
            }
        }
        .font(.system(size: 18))
        .foregroundStyle(.white.opacity(0.45))
        .padding(.horizontal, 24)
    }

    private var shareText: String {
        guard let track = player.queue.currentTrack else { return "" }
        if track.artist.isEmpty { return track.title }
        return "\(track.title) by \(track.artist)"
    }

    private var isInDemoMode: Bool {
        #if DEBUG
        return DemoDataProvider.isActive
        #else
        return false
        #endif
    }

    private var isAppleMusicTrack: Bool {
        if case .appleMusicID = player.queue.currentTrack?.uri { return true }
        return false
    }
}

// MARK: - TimedLyricsView
private struct TimedLyricsView: View {
    @EnvironmentObject var clock: PlaybackClock
    let lines: [LyricsLine]

    var body: some View { LyricsView(lines: lines, position: clock.seconds) }
}

// MARK: - PlaybackTimes
/// Time played and time left.
private struct PlaybackTimes: View {
    @EnvironmentObject var clock: PlaybackClock
    @Environment(\.kAccent) var accent
    let duration: Double

    var body: some View {
        HStack {
            Text(format(clock.seconds))
                .foregroundStyle(accent)
            Spacer()
            Text("-\(format(max(duration - clock.seconds, 0)))")
                .foregroundStyle(.white.opacity(0.3))
        }
        .font(.system(size: 11, design: .monospaced))
    }

    private func format(_ seconds: Double) -> String {
        let s = Int(seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - SleepTimerMenu
/// A moon button; while the timer runs it shows how long is left.
struct SleepTimerMenu: View {
    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.kAccent) var accent

    var body: some View {
        Menu {
            Section("Stop Playing") {
                ForEach([15, 30, 45, 60], id: \.self) { minutes in
                    Button("In \(minutes) Minutes") {
                        player.setSleepTimer(.at(.now.addingTimeInterval(Double(minutes) * 60)))
                    }
                }
                Button("At End of Song") { player.setSleepTimer(.endOfSong) }
            }
            if player.sleepTimer != nil {
                Button("Turn Off Timer", systemImage: "xmark", role: .destructive) { player.setSleepTimer(nil) }
            }
        } label: {
            HStack(spacing: 5) {
                switch player.sleepTimer {
                case .at(let date):
                    Text(timerInterval: min(.now, date)...date, countsDown: true)
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 62, alignment: .trailing)
                case .endOfSong:
                    Text("END OF SONG")
                case nil:
                    EmptyView()
                }
                Image(systemName: player.sleepTimer == nil ? "moon.zzz" : "moon.zzz.fill")
                    .font(.system(size: 16))
            }
            .foregroundStyle(player.sleepTimer == nil ? Color.white.opacity(0.6) : accent)
            .frame(minWidth: 44, minHeight: 32, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Sleep Timer")
    }
}

// MARK: - FormatBadge
struct FormatBadge: View {
    let track: Track
    @Environment(\.kAccent) var accent
    var body: some View {
        Text(track.format.displayName)
            .font(.system(size: 8, weight: .bold))
            .tracking(0.8)
            .foregroundStyle(track.isLossless ? accent : Color.white.opacity(0.4))
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(
                        track.isLossless ? accent.opacity(0.5) : Color.white.opacity(0.2),
                        lineWidth: 0.75
                    )
            )
    }
}

// MARK: - ScrubBar
/// Progress bar with drag-to-seek. Displays the drag position while scrubbing
/// so the position timer doesn't fight the gesture.
struct ScrubBar: View {
    @EnvironmentObject var player: PlayerViewModel
    @EnvironmentObject var clock: PlaybackClock
    @Environment(\.kAccent) var accent
    @State private var isDragging = false
    @State private var dragRatio: Double = 0

    private var displayRatio: Double {
        isDragging ? dragRatio : clock.progress(of: player.state.durationSeconds)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.1))
                Capsule()
                    .fill(accent)
                    .frame(width: max(0, geo.size.width * CGFloat(displayRatio)))
            }
            .frame(height: isDragging ? 5 : 3)
            .animation(.easeInOut(duration: 0.1), value: isDragging)
            // The bar is thin; make the area around it draggable too.
            .frame(height: 36)
            .contentShape(Rectangle())
            .frame(height: 10)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        isDragging = true
                        dragRatio = min(1, max(0, Double(v.location.x / geo.size.width)))
                    }
                    .onEnded { v in
                        let ratio = min(1, max(0, Double(v.location.x / geo.size.width)))
                        player.seek(to: player.state.durationSeconds * ratio)
                        isDragging = false
                    }
            )
        }
        .frame(height: 10)
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue(Text(Duration.seconds(clock.seconds)
            .formatted(.units(allowed: [.minutes, .seconds], width: .wide))))
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 15.0 : -15.0
            player.seek(to: max(0, clock.seconds + step))
        }
    }
}

// MARK: - AlbumArtView
struct AlbumArtView: View {
    let cacheKey: String?
    @State private var artworkImage: UIImage?

    var body: some View {
        Group {
            if let image = artworkImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.white.opacity(0.07))
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: 48))
                            .foregroundStyle(.white.opacity(0.2))
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .shadow(color: .black.opacity(0.45), radius: 28, x: 0, y: 10)
        .onAppear { loadArtwork() }
        .onChange(of: cacheKey) { _, _ in loadArtwork() }
        .onReceive(NotificationCenter.default.publisher(for: ArtworkCache.artworkDidUpdate)) { notification in
            guard let updatedKey = notification.userInfo?["key"] as? String,
                  updatedKey == cacheKey else { return }
            loadArtwork()
        }
    }

    private func loadArtwork() {
        guard let key = cacheKey else { artworkImage = nil; return }
        artworkImage = ArtworkCache.shared.fullImage(forKey: key)
    }
}

// MARK: - AirPlayButtonView
struct AirPlayButtonView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = UIColor.white.withAlphaComponent(0.45)
        picker.activeTintColor = UIColor(red: 0.0, green: 0.85, blue: 0.90, alpha: 1.0)
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - SystemVolumeSlider
struct SystemVolumeSlider: UIViewRepresentable {
    let tintColor: UIColor
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView()
        // showsRouteButton is deprecated in iOS 13; suppress via KVC to avoid the warning.
        view.setValue(false, forKey: "showsRouteButton")
        view.tintColor = tintColor
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        uiView.tintColor = tintColor
    }
}

// MARK: - TransportControls
struct TransportControls: View {
    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.kAccent) var accent

    var body: some View {
        HStack(spacing: 0) {
            Button { player.queue.toggleShuffle() } label: {
                Image(systemName: "shuffle")
                    .opacity(player.queue.shuffleMode == .on ? 1 : 0.35)
                    .foregroundStyle(player.queue.shuffleMode == .on ? accent : .white)
            }
            .accessibilityLabel("Shuffle")
            .accessibilityValue(player.queue.shuffleMode == .on ? "On" : "Off")
            Spacer()
            Button { player.previous() } label: {
                Image(systemName: "backward.fill")
                    .font(.title)
                    .foregroundStyle(.white)
            }
            .accessibilityLabel("Previous")
            Spacer()
            Button { player.togglePlayPause() } label: {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.08))
                        .frame(width: 72, height: 72)
                    if player.state.status == .buffering {
                        ProgressView().tint(.white).controlSize(.large)
                    } else {
                        Image(systemName: player.state.status == .playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(.white)
                            .offset(x: player.state.status == .playing ? 0 : 2)
                    }
                }
            }
            .accessibilityLabel(player.state.status == .playing ? "Pause"
                                : player.state.status == .buffering ? "Loading" : "Play")
            Spacer()
            Button { player.next() } label: {
                Image(systemName: "forward.fill")
                    .font(.title)
                    .foregroundStyle(.white)
            }
            .accessibilityLabel("Next")
            Spacer()
            Button {
                let modes: [RepeatMode] = [.off, .all, .one]
                let idx = ((modes.firstIndex(of: player.queue.repeatMode) ?? 0) + 1) % modes.count
                player.queue.repeatMode = modes[idx]
            } label: {
                Image(systemName: player.queue.repeatMode == .one ? "repeat.1" : "repeat")
                    .opacity(player.queue.repeatMode == .off ? 0.35 : 1)
                    .foregroundStyle(player.queue.repeatMode == .off ? .white : accent)
            }
            .accessibilityLabel("Repeat")
            .accessibilityValue(player.queue.repeatMode == .one ? "One song"
                                : player.queue.repeatMode == .all ? "All" : "Off")
        }
        .font(.title2)
        // The round button has a fixed size; larger icons would crowd it.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
}

// MARK: - ProgressSlider (retained for backward compatibility)
struct ProgressSlider: View {
    let value: Double
    let total: Double
    let onSeek: (Double) -> Void
    @State private var isDragging = false
    @State private var dragValue: Double = 0

    var displayValue: Double { isDragging ? dragValue : value }

    var body: some View {
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { displayValue },
                    set: { dragValue = $0; isDragging = true }
                ),
                in: 0...max(total, 1)
            ) { editing in
                if !editing { onSeek(dragValue); isDragging = false }
            }
            .tint(.kCyan)
            HStack {
                Text(formatTime(displayValue))
                Spacer()
                Text("-\(formatTime(max(total - displayValue, 0)))")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.5))
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        let s = Int(seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - VolumeSlider (retained for backward compatibility)
struct VolumeSlider: View {
    let volume: Float
    let onChange: (Float) -> Void
    @Environment(\.kAccent) var accent

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "speaker.fill")
                .foregroundStyle(.white.opacity(0.4))
            Slider(
                value: Binding(get: { Double(volume) }, set: { onChange(Float($0)) }),
                in: 0...1
            )
            .tint(accent)
            Image(systemName: "speaker.wave.3.fill")
                .foregroundStyle(.white.opacity(0.4))
        }
        .font(.caption)
    }
}

// MARK: - TrackMetadataRow (retained for potential external use)
struct TrackMetadataRow: View {
    let track: Track?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(track?.title ?? "Not Playing")
                    .font(.title3.bold())
                    .lineLimit(1)
                Text(track?.artist ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
            Spacer()
            Button {
                guard var t = track else { return }
                t.isFavourited.toggle()
                LibraryStore.shared.update(track: t)
            } label: {
                Image(systemName: track?.isFavourited == true ? "heart.fill" : "heart")
                    .font(.title2)
                    .foregroundStyle(track?.isFavourited == true ? Color.kCyan : Color.white.opacity(0.6))
            }
        }
    }
}

// MARK: - SpinningArtworkView (stub - retained to avoid breaking existing references)
struct SpinningArtworkView: View {
    let cacheKey: String?
    let isPlaying: Bool

    var body: some View {
        AlbumArtView(cacheKey: cacheKey)
    }
}

// MARK: - UIImage dominant colour helper (retained for potential use)
extension UIImage {
    func dominantColor() -> UIColor {
        let size = CGSize(width: 20, height: 20)
        let renderer = UIGraphicsImageRenderer(size: size)
        let scaled = renderer.image { _ in draw(in: CGRect(origin: .zero, size: size)) }
        guard let cgImg = scaled.cgImage,
              let data = cgImg.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else { return .black }
        let count = Int(CFDataGetLength(data))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        let pixels = count / 4
        for i in stride(from: 0, to: count, by: 4) {
            r += CGFloat(ptr[i])
            g += CGFloat(ptr[i + 1])
            b += CGFloat(ptr[i + 2])
        }
        let pf = CGFloat(pixels)
        return UIColor(red: r / pf / 255 * 0.6, green: g / pf / 255 * 0.6, blue: b / pf / 255 * 0.6, alpha: 1)
    }
}
