import Combine
import Foundation

// MARK: - CastSong
/// A song as a Google speaker or display gets it: addresses it can fetch by itself.
struct CastSong {
    /// Which place in the queue this is. The same song can be in there twice.
    let key: String
    let track: Track
    let url: URL
    var cover: URL?

    init(track: Track, url: URL, cover: URL? = nil) {
        key = "\(track.id.uuidString)/\(UUID().uuidString)"
        self.track = track
        self.url = url
        self.cover = cover
    }

    static func trackID(inKey key: String) -> Track.ID? {
        key.split(separator: "/").first.flatMap { UUID(uuidString: String($0)) }
    }
}

enum CastEvent: Equatable {
    /// The speaker is at this song now, usually because the one before it ended.
    case song(key: String)
    /// Everything it was given has been played.
    case finished
    case failed
    case playing, paused
}

// MARK: - CastSpeaker
/// A Google speaker or display. It gets the next songs ahead of time and moves on by itself,
/// because iOS may have put the phone to sleep by the time a song ends.
@MainActor
protocol CastSpeaker: AnyObject {
    var isCasting: Bool { get }
    var isCastingPublisher: AnyPublisher<Bool, Never> { get }
    var castPositionSeconds: Double { get }
    var castDurationSeconds: Double { get }
    /// The song it already played when the app connected, if that came from Kenopsia.
    var playingKey: String? { get }
    var onEvent: ((CastEvent) -> Void)? { get set }

    /// Replaces everything the speaker has. False when there is no connection.
    func load(_ song: CastSong, startAt seconds: Double) -> Bool
    /// Keeps the first `count` songs it was given, also those already played, and puts `songs`
    /// after them. False when the speaker isn't ready for it yet.
    func keep(_ count: Int, thenAdd songs: [CastSong]) -> Bool
    func pause()
    func resume()
    func stop()
    func seek(to seconds: Double)
    func setVolume(_ volume: Float)
}

// MARK: - CastPlan
/// The songs a speaker was given, and which of them it is playing.
struct CastPlan {
    private(set) var keys: [String]
    private(set) var position = 0

    init(_ first: CastSong? = nil) { keys = first.map { [$0.key] } ?? [] }

    var isEmpty: Bool { keys.isEmpty }
    var upcoming: ArraySlice<String> { keys.dropFirst(position + 1) }

    /// How many of the songs to come are already the wanted ones.
    func matching(_ wanted: [Track.ID]) -> Int {
        zip(upcoming, wanted).prefix { CastSong.trackID(inKey: $0) == $1 }.count
    }

    mutating func keep(_ count: Int, thenAdd songs: [CastSong]) {
        keys = keys.prefix(count) + songs.map(\.key)
    }

    /// How many songs the speaker went on, or back when negative. Nil for a song that isn't in here.
    mutating func move(to key: String) -> Int? {
        guard let new = keys.firstIndex(of: key) else { return nil }
        defer { position = new }
        return new - position
    }
}
