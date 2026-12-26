import SwiftUI
import WatchKit

// MARK: - NowPlayingView
/// The song, over its cover, with big buttons. The Crown changes the iPhone's volume.
struct NowPlayingView: View {
    @EnvironmentObject private var phone: PhoneConnectivityService
    private let isSmallWatch = WKInterfaceDevice.current().screenBounds.width < 170

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: 1) {
                Text(phone.title)
                    .font(.headline)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                message
                    .font(.footnote)
                    .lineLimit(3)
                    .minimumScaleFactor(0.8)
            }
            .multilineTextAlignment(.center)
            Spacer(minLength: 4)
            // A song that can't play has no progress; its reason needs the room.
            if phone.playbackError.isEmpty { ProgressLine() }
            Spacer(minLength: 4)
            transport
            Spacer(minLength: 4)
            extras
        }
        .padding(.horizontal, 6)
        .padding(.bottom, isSmallWatch ? 4 : 12)
        .ignoresSafeArea(edges: .bottom)
        // Everything has to fit on one screen, also on a 40 mm Watch.
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .containerBackground(for: .navigation) { CoverBackground(data: phone.artworkData) }
    }

    @ViewBuilder
    private var message: some View {
        if phone.isDisconnected {
            Label("iPhone not connected", systemImage: "iphone.slash").foregroundStyle(.orange)
        } else if !phone.playbackError.isEmpty {
            Text(phone.playbackError).foregroundStyle(.orange)
        } else if !phone.artist.isEmpty {
            Text(phone.artist).foregroundStyle(.white.opacity(0.75))
        }
    }

    private var transport: some View {
        HStack {
            transportButton("backward.fill", "Previous") { phone.send(.previous) }
            Button { phone.send(.togglePlayPause) } label: {
                Group {
                    if phone.isLoading {
                        ProgressView()
                    } else {
                        Image(systemName: phone.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title2)
                    }
                }
                .frame(width: isSmallWatch ? 44 : 54, height: isSmallWatch ? 44 : 54)
                .background(Color.kenopsiaCyan, in: Circle())
                .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(phone.isLoading ? "Loading" : phone.isPlaying ? "Pause" : "Play")
            transportButton("forward.fill", "Next") { phone.send(.next) }
        }
    }

    private func transportButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.title3)
                .frame(maxWidth: .infinity, minHeight: isSmallWatch ? 44 : 50)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var extras: some View {
        HStack(spacing: 0) {
            toggle(phone.isFavourite ? "heart.fill" : "heart", "Favourite", isOn: phone.isFavourite) {
                phone.send(.toggleFavourite)
            }
            toggle("shuffle", "Shuffle", isOn: phone.isShuffled) { phone.send(.toggleShuffle) }
            toggle(phone.repeatMode == "one" ? "repeat.1" : "repeat", "Repeat", isOn: phone.repeatMode != "off") {
                phone.send(.cycleRepeat)
            }
            PhoneVolume()
                .frame(maxWidth: .infinity, maxHeight: 30)
                .accessibilityLabel("iPhone volume")
        }
    }

    private func toggle(_ icon: String, _ label: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(isOn ? Color.kenopsiaCyan : .white.opacity(0.65))
                .frame(maxWidth: .infinity, minHeight: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

// MARK: - ProgressLine
private struct ProgressLine: View {
    @EnvironmentObject private var phone: PhoneConnectivityService

    var body: some View {
        if phone.durationSeconds > 0 {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let position = phone.position(at: context.date)
                HStack(spacing: 6) {
                    Text(Self.time(position))
                    Capsule()
                        .fill(.white.opacity(0.25))
                        .overlay(alignment: .leading) {
                            Capsule().scale(x: position / phone.durationSeconds, anchor: .leading).fill(.white)
                        }
                        .frame(height: 4)
                    Text("-" + Self.time(phone.durationSeconds - position))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.75))
            }
            .accessibilityHidden(true)
        }
    }

    private static func time(_ seconds: Double) -> String {
        let s = Int(max(0, seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - CoverBackground
private struct CoverBackground: View {
    let data: Data?

    var body: some View {
        if let data, let image = UIImage(data: data) {
            Color.black
                .overlay { Image(uiImage: image).resizable().scaledToFill() }
                .clipped()
                .overlay(LinearGradient(colors: [.black.opacity(0.45), .black.opacity(0.8)],
                                        startPoint: .top, endPoint: .bottom))
                .ignoresSafeArea()
        } else {
            LinearGradient(colors: [Color.kenopsiaCyan.opacity(0.35), .black], startPoint: .top, endPoint: .bottom)
        }
    }
}

// MARK: - PhoneVolume
/// Apple's own control for the iPhone's volume. Focused, so turning the Crown works at once.
private struct PhoneVolume: WKInterfaceObjectRepresentable {
    func makeWKInterfaceObject(context: Context) -> WKInterfaceVolumeControl {
        let control = WKInterfaceVolumeControl(origin: .companion)
        control.setTintColor(UIColor(Color.kenopsiaCyan))
        DispatchQueue.main.async { control.focus() }
        return control
    }

    func updateWKInterfaceObject(_ control: WKInterfaceVolumeControl, context: Context) {}
}
