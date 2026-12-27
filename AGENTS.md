# Kenopsia – Agent Instructions

Swift/SwiftUI iOS music player. iOS 17+, Xcode 16, Swift 5.10. No external dependencies.

## Build

```bash
# Regenerate .xcodeproj after project.yml changes
xcodegen generate

# Build for simulator
xcodebuild -project Kenopsia.xcodeproj -scheme Kenopsia \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' build

# Check errors only
xcodebuild ... build 2>&1 | grep -E "error:|BUILD SUCCEEDED|BUILD FAILED"
```

> **Important:** New Swift files must be declared in `project.yml`, not added via Xcode UI. After editing `project.yml`, run `xcodegen generate` before building. Do not edit `.xcodeproj/project.pbxproj` by hand.

## Source layout

```
Kenopsia/Sources/
  App/            KenopsiaApp.swift
  Models/         Track, MusicSource, Queue, Playlist, Album, PlayerState
  Services/       AudioEngine, PlaybackService, SourceResolver, JellyfinSource, LibraryStore, LibraryScanner,
                  AppleMusicService, ArtworkCache/FetchService, LyricsService,
                  OfflineCacheService, TagWriter, SubsonicModels, DLNABrowser,
                  ListeningStatsStore, VibePicker, SongDownload, SongFeeder, ServerAddress, Lidarr, CastSpeaker
  ViewModels/     PlayerViewModel, LibraryViewModel, SourceViewModel, SearchViewModel
  Views/          ContentView + subfolders: Library, NowPlaying, Onboarding, Search, Settings, Sources, Lidarr
KenopsiaWidget/   Home Screen widget (now-playing)
project.yml       XcodeGen project spec
ROADMAP.md        Feature backlog with implementation notes
```

## Architecture

### Playback routing (PlaybackService – @MainActor)

| Track URI | Player |
|---|---|
| `.localFile`, `.subsonicID`, `.dlnaURL`, `.cloudFile` | `AVAudioEngine` — gapless, 10-band EQ, ReplayGain |
| `.remoteURL`, `.webRadio` | `AVPlayer` — streaming/HLS/Icecast |
| `.appleMusicID` | `ApplicationMusicPlayer.shared` — MusicKit, handles DRM |

Songs that aren't on the device play while they download: `SongDownload` writes the file and can fetch a part further on first, `SongReader` decodes it with a read that waits for the bytes, and `SongFeeder` gives the sound to the engine's player and pauses it when the download can't keep up. Always stop a player through `AudioEngine`, so its feeder is dropped too. The next song starts downloading once the current one is complete.

### Google Cast

A speaker gets the current song and the next ones (`CastSpeaker`, `CastPlan`), and moves on by itself, because iOS puts the app to sleep while nothing plays on the phone. `PlaybackService` follows it through `CastEvent`; never guess the end of a song from its position, which jumps to 0. Addresses come from `SourceResolver.castURL`: the server's own when possible, else `CastHTTPServer` on the phone. `CastTests` use a pretend speaker.

### Source adapter pattern

All adapters conform to `protocol MusicSourceAdapter: Actor`. Register via `SourceViewModel.registerAdapter(_:)`. The adapter must implement `fetchTracks() async throws -> [Track]`. `SourceResolver` dispatches URL resolution to the correct adapter at playback time.

Navidrome and Jellyfin both conform to `MusicServerAdapter`, and the songs of both are `.subsonicID`.

A server can have a second address for away from home. Always build a URL from `ServerAddress.current()`, never from `config.serverURL`. `account` stays based on the main address, or syncing would start afresh.

### Screen shapes

iPhones keep the tab bar, also unfolded: on an iPhone Duo the system moves it to the side. Keep `TabView(selection:)`, or the chosen tab is lost when folding. The small player sits inside each tab, never at a fixed distance from the bottom of the screen. Grids use adaptive columns, and `NowPlayingView` puts the cover beside the controls when it is wider than it is tall. Check sideways and on an iPhone Duo (closed, half open, open) after layout changes.

### LibraryStore (@MainActor)

Tracks are merged by `TrackURI.stableKey`. Existing stats (playCount, lastPlayedAt, isFavourited) survive rescans. Saves to `library.json` in the App Group container (`group.net.mohome.kenopsia`).

### Vibe and covers

`VibePicker` chooses songs from all genres of a song (`Track.allGenres`), never pads with songs that don't fit, and has no UI, so it can be tried on a real song list. A view that shows a cover must call `album.fetchMissingCover()` when it isn't stored yet: nothing else fetches it.

### Concurrency

- `SourceResolver` and all `*SourceAdapter` types are **actors**.
- `PlaybackService`, `LibraryStore` are `@MainActor`.
- `AudioEngine` is a plain class; all calls go through `PlaybackService`.

## Common pitfalls

### Audio session
- Use category `.playback` with options `[.allowAirPlay]` **only**.
- Never add `.allowBluetooth` to `.playback` — causes `kAudio_ParamError (-50)` on device.
- Bluetooth routing for `.playback` is handled automatically by the system.

### AVAudioEngine
- Connect nodes with **nil format**; hard-coded formats before engine start cause silent disconnection when hardware sample rate differs → "player started when in a disconnected state" crash.
- On `AVAudioEngineConfigurationChange`: call `engine.start()` only — **do not rebuild the graph**.
- Guard `outputConnectionPoints(for:outputBus:)` is non-empty before calling `playerNode.play()`; the resulting Swift error enables AVPlayer fallback.

### TrackURI switches
All switches on `TrackURI` must be exhaustive across all 7 cases: `.localFile`, `.remoteURL`, `.subsonicID`, `.dlnaURL`, `.webRadio`, `.cloudFile`, `.appleMusicID`. Omitting a case is a compile error — don't add a `default:`.

### MusicSourceConfig mutations
`MusicSourceConfig` is an associated enum. Mutate with:
```swift
guard case .subsonic(var cfg) = source.config else { return }
cfg.someField = newValue
source.config = .subsonic(cfg)
```
Forgetting to reassign loses the change silently.

## App identity

| | |
|---|---|
| Bundle ID | `net.mohome.kenopsia` |
| App Group | `group.net.mohome.kenopsia` |
| Team | `KTX2SJ3P98` |
| MusicKit entitlement | must be enabled in Apple Developer portal for real-device builds |

## Key reference files

- [ROADMAP.md](ROADMAP.md) — feature backlog and implementation notes for planned features
- [Kenopsia/Kenopsia.entitlements](Kenopsia/Kenopsia.entitlements) — all entitlements
- [project.yml](project.yml) — XcodeGen spec (single source of truth for project structure)
