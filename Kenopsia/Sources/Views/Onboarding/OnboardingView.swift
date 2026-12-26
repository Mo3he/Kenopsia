import SwiftUI

// MARK: - OnboardingView
/// Shown on first launch. Walks the user through the app and adding their first source.
struct OnboardingView: View {
    @EnvironmentObject var sources: SourceViewModel
    @EnvironmentObject var player: PlayerViewModel
    @Environment(\.dismiss) var dismiss
    @State private var page = 0
    @State private var showingAddSource = false

    private let pages: [OnboardingPage] = [
        OnboardingPage(
            icon: "music.note.house.fill",
            title: "Your music.\nEvery source.",
            body: "Kenopsia plays from your iPhone, NAS drives, Subsonic servers, web radio and cloud storage, all in one queue."
        ),
        OnboardingPage(
            icon: "waveform",
            title: "Zero compromise\naudio.",
            body: "FLAC, ALAC, WAV, MP3 and AAC, with gapless playback and a 10-band EQ."
        ),
        OnboardingPage(
            icon: "lock.fill",
            title: "No subscription.\nNo lock-in.",
            body: "Your music stays on your own devices and servers. Kenopsia never asks you to make an account."
        )
    ]

    private var isLastPage: Bool { page == pages.count - 1 }

    @AppStorage("accentColorHex") private var accentColorHex = "00D9E6"
    private var accentColor: Color { (Color(hex: accentColorHex) ?? .kCyan).readableAccent }

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $page) {
                ForEach(pages.indices, id: \.self) { i in
                    OnboardingPageView(page: pages[i]).tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            // Own dots: the system ones are white and vanish on a light background.
            HStack(spacing: 8) {
                ForEach(pages.indices, id: \.self) { i in
                    Circle()
                        .fill(i == page ? accentColor : Color.primary.opacity(0.2))
                        .frame(width: 8, height: 8)
                }
            }
            .padding(.bottom, 24)
            .accessibilityHidden(true)

            // CTA
            VStack(spacing: 12) {
                if isLastPage {
                    Button("Add Your First Source") {
                        showingAddSource = true
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.horizontal, 32)

                    Button("Skip for now") { dismiss() }
                        .foregroundStyle(.secondary)
                } else {
                    Button("Next") { withAnimation { page += 1 } }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .padding(.horizontal, 32)

                    Button("Skip") { dismiss() }
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 40)
        }
        .environment(\.kAccent, accentColor)
        .tint(accentColor)
        .interactiveDismissDisabled()
        .sheet(isPresented: $showingAddSource, onDismiss: { dismiss() }) {
            // Straight to choosing a source; the list itself is one tap away in its tab.
            AddSourceView()
                .environmentObject(sources)
                .tint(accentColor)
        }
    }
}

struct OnboardingPage {
    let icon: String
    let title: String
    let body: String
}

struct OnboardingPageView: View {
    @Environment(\.kAccent) private var accent
    let page: OnboardingPage
    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: page.icon)
                .font(.system(size: 80))
                .foregroundStyle(accent)
            Text(page.title)
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)
            Text(page.body)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
            Spacer()
        }
    }
}
