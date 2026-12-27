import Foundation

// MARK: - GenreFeel
/// What a genre usually sounds like, each from 0 to 1.
struct GenreFeel: Equatable {
    var energy: Double      // calm to loud
    var dance: Double
    var bright: Double      // dark to sunny
    var wordless: Double    // how likely there is no singing
    /// Only tagged with something as wide as "Rock".
    var isVague = false

    /// The average of everything a song is tagged with, or nil if none of it says anything.
    static func of(_ genres: [String]) -> GenreFeel? {
        var sum = GenreFeel(energy: 0, dance: 0, bright: 0, wordless: 0), total = 0.0, isClear = false
        for genre in genres {
            for word in known(in: genre) {
                guard let (feel, weight) = table[word] else { continue }
                sum.energy += feel.energy * weight
                sum.dance += feel.dance * weight
                sum.bright += feel.bright * weight
                sum.wordless += feel.wordless * weight
                total += weight
                if weight == 1 { isClear = true }
            }
        }
        guard total > 0 else { return nil }
        return GenreFeel(energy: sum.energy / total, dance: sum.dance / total,
                         bright: sum.bright / total, wordless: sum.wordless / total, isVague: !isClear)
    }

    /// Talking, not music.
    static func isSpeech(_ genres: [String]) -> Bool {
        genres.contains { speech.contains($0.lowercased()) }
    }

    /// "Indie Folk" is not in the table, but "indie" and "folk" are. Longest names first, so
    /// "hard bop" is never read as "hard".
    static func known(in genre: String) -> [String] {
        let words = plain(genre).split(separator: " ").map(String.init)
        var found: [String] = [], start = 0
        while start < words.count {
            let end = (start + 1...min(words.count, start + 4)).reversed().first { table[words[start..<$0].joined(separator: " ")] != nil }
            if let end { found.append(words[start..<end].joined(separator: " ")) }
            start = end ?? start + 1
        }
        return found
    }

    /// "Hip-Hop/Rap" and "hip hop rap" are the same.
    private static func plain(_ genre: String) -> String {
        genre.lowercased().map { $0.isLetter || $0.isNumber || $0 == "&" ? String($0) : " " }.joined()
            .split(separator: " ").joined(separator: " ")
    }

    private static let speech: Set<String> = [
        "interview", "non-music", "speech", "spoken", "spoken word", "audiobook", "podcast", "christmas", "christmas music",
    ]

    private static let table: [String: (feel: GenreFeel, weight: Double)] = {
        // energy, dance, bright, wordless
        let feels: [(String, Double, Double, Double, Double)] = [
            ("ambient,drone,new age,meditation", 0.10, 0.05, 0.45, 0.90),
            ("chill,chillout,lounge,easy listening", 0.18, 0.30, 0.60, 0.40),
            ("downtempo,lo fi", 0.28, 0.38, 0.42, 0.60),
            ("trip hop", 0.32, 0.42, 0.25, 0.30),
            ("folk,acoustic", 0.25, 0.20, 0.52, 0.10),
            ("singer songwriter", 0.25, 0.18, 0.45, 0),
            ("americana", 0.38, 0.28, 0.52, 0),
            ("bluegrass", 0.50, 0.45, 0.75, 0.30),
            ("country", 0.45, 0.42, 0.66, 0),
            ("jazz", 0.30, 0.32, 0.48, 0.66),
            ("bop,hard bop,post bop,bebop,cool jazz,modal", 0.30, 0.32, 0.48, 0.90),
            ("vocal jazz", 0.25, 0.32, 0.52, 0),
            ("swing,big band,doo wop", 0.50, 0.62, 0.82, 0.30),
            ("fusion", 0.50, 0.42, 0.52, 0.80),
            ("blues", 0.38, 0.32, 0.30, 0.10),
            ("soul,neo soul,motown", 0.38, 0.50, 0.66, 0),
            ("r&b,rnb", 0.42, 0.58, 0.60, 0),
            ("gospel", 0.45, 0.45, 0.80, 0),
            ("funk", 0.68, 0.85, 0.85, 0.10),
            ("disco", 0.72, 0.95, 0.90, 0),
            ("reggae,lovers rock,calypso", 0.40, 0.62, 0.88, 0),
            ("dub", 0.32, 0.50, 0.50, 0.50),
            ("ska", 0.75, 0.75, 0.90, 0),
            ("ragga,dancehall", 0.62, 0.85, 0.75, 0),
            ("latin,salsa,samba,afrobeat", 0.62, 0.82, 0.88, 0),
            ("bossa nova", 0.20, 0.40, 0.65, 0.20),
            ("classical,orchestral,modern classical,neoclassical,chamber", 0.20, 0.05, 0.45, 0.95),
            ("chamber pop", 0.35, 0.25, 0.55, 0),
            ("piano,instrumental", 0.30, 0.15, 0.48, 1.00),
            ("score,film score,cinematic", 0.30, 0.12, 0.42, 0.80),
            ("post rock", 0.42, 0.12, 0.42, 0.90),
            ("minimal", 0.35, 0.50, 0.42, 0.85),
            ("idm,glitch,leftfield", 0.45, 0.48, 0.42, 0.65),
            ("electronica", 0.48, 0.55, 0.50, 0.55),
            ("indietronica,folktronica", 0.45, 0.52, 0.58, 0.15),
            ("house", 0.75, 0.95, 0.75, 0.30),
            ("deep house", 0.52, 0.80, 0.55, 0.40),
            ("techno", 0.80, 0.90, 0.40, 0.70),
            ("trance", 0.80, 0.85, 0.62, 0.60),
            ("psybient", 0.22, 0.20, 0.42, 0.95),
            ("psytrance", 0.92, 0.80, 0.42, 0.85),
            ("edm,dance,club,eurodance,big beat", 0.80, 0.95, 0.80, 0.10),
            ("breakbeat,breaks,electro", 0.75, 0.82, 0.55, 0.40),
            ("uk garage", 0.68, 0.88, 0.68, 0.10),
            ("drum and bass,drum & bass,dnb,jungle", 0.92, 0.72, 0.42, 0.50),
            ("dubstep,trap", 0.78, 0.68, 0.35, 0.20),
            ("electropop,synth pop,europop,dance pop,teen pop", 0.65, 0.80, 0.76, 0),
            ("new wave,new romantic", 0.60, 0.60, 0.62, 0),
            ("hip hop,rap", 0.68, 0.66, 0.48, 0),
            ("soft,ballad,ballads", 0.15, 0.12, 0.48, 0),
            ("dream,shoegaze,ethereal wave", 0.25, 0.18, 0.40, 0.15),
            ("psychedelic,psychedelia,neo psychedelia", 0.45, 0.28, 0.50, 0.20),
            ("space", 0.38, 0.18, 0.42, 0.45),
            ("progressive,krautrock", 0.52, 0.25, 0.45, 0.30),
            ("art", 0.45, 0.28, 0.42, 0.05),
            ("indie", 0.52, 0.42, 0.60, 0),
            ("britpop,jangle,merseybeat,beat music", 0.60, 0.52, 0.76, 0),
            ("post britpop", 0.45, 0.22, 0.48, 0),
            ("power pop,sunshine pop", 0.65, 0.48, 0.85, 0),
            ("surf,rock and roll,rock & roll,rockabilly", 0.72, 0.72, 0.90, 0),
            ("classic,heartland,southern,roots", 0.60, 0.35, 0.65, 0),
            ("glam,arena", 0.76, 0.48, 0.70, 0),
            ("garage,rap rock,funk metal", 0.82, 0.48, 0.52, 0),
            ("hard,heavy", 0.92, 0.22, 0.38, 0.05),
            ("grunge", 0.78, 0.15, 0.20, 0),
            ("post grunge", 0.72, 0.20, 0.32, 0),
            ("punk", 0.95, 0.40, 0.52, 0),
            ("post punk", 0.62, 0.45, 0.25, 0),
            ("emo", 0.72, 0.20, 0.28, 0),
            ("hardcore,post hardcore,noise", 1.00, 0.20, 0.20, 0.05),
            ("metal", 1.00, 0.15, 0.18, 0.05),
            ("industrial,ebm", 0.85, 0.45, 0.10, 0.10),
            ("gothic,dark wave,darkwave,coldwave", 0.48, 0.32, 0.05, 0.05),
        ]
        // Nearly everything is tagged with one of these, so they say little. "Soundtrack" says
        // nothing at all: it can be an orchestra or a pop song.
        let vague: [(String, Double, Double, Double, Double)] = [
            ("rock", 0.66, 0.30, 0.50, 0), ("pop", 0.50, 0.58, 0.70, 0),
            ("alternative", 0.60, 0.30, 0.42, 0), ("alternative & punk", 0.64, 0.30, 0.45, 0), ("electronic", 0.58, 0.62, 0.50, 0.35),
        ]
        var table: [String: (GenreFeel, Double)] = [:]
        for (list, weight) in [(feels, 1.0), (vague, 0.35)] {
            for (names, energy, dance, bright, wordless) in list {
                for name in names.split(separator: ",") {
                    table[String(name)] = (GenreFeel(energy: energy, dance: dance, bright: bright, wordless: wordless), weight)
                }
            }
        }
        return table
    }()
}

// MARK: - Mood
enum Mood: String, CaseIterable {
    case chill, focus, energy, party
    case lateNight = "late_night"
    case feelGood = "feel_good"

    /// How well a song fits, 0 (not at all) to 1.
    func fit(_ feel: GenreFeel) -> Double {
        /// 0 at `none`, 1 at `full`, whichever of the two is higher.
        func ramp(_ value: Double, none: Double, full: Double) -> Double {
            min(1, max(0, (value - none) / (full - none)))
        }
        switch self {
        case .chill:     return ramp(feel.energy, none: 0.48, full: 0.22) * ramp(feel.bright, none: 0.25, full: 0.45)
        case .focus:     return ramp(feel.wordless, none: 0.52, full: 0.80) * ramp(feel.energy, none: 0.60, full: 0.35)
        case .energy:    return ramp(feel.energy, none: 0.58, full: 0.92)
        case .party:     return ramp(feel.dance, none: 0.45, full: 0.85) * ramp(feel.energy, none: 0.30, full: 0.65)
                             * ramp(feel.bright, none: 0.35, full: 0.65)
        case .lateNight: return ramp(feel.energy, none: 0.48, full: 0.25) * ramp(feel.bright, none: 0.60, full: 0.42)
        case .feelGood:  return ramp(feel.bright, none: 0.62, full: 0.82) * ramp(feel.energy, none: 0.30, full: 0.45)
        }
    }
}

// MARK: - VibePicker
/// Chooses the songs for a vibe from the library. Never fills up with songs that don't fit.
enum VibePicker {
    /// The songs of a mood, best fits first in line but never the same mix twice.
    /// `recent` holds the songs of the last mixes, which wait their turn.
    static func mix(_ mood: Mood, from tracks: [Track], recent: Set<UUID> = [], limit: Int = 40, now: Date = .now) -> [Track] {
        let feels = feelings(of: tracks)
        let scored: [(Track, Double)] = tracks.compactMap { track in
            guard isSong(track), var feel = feels[track.id] else { return nil }
            // Few songs say how fast they are, so it only helps.
            if let bpm = track.bpm, bpm > 40 { feel.energy = min(1, max(0, feel.energy + min(0.12, max(-0.12, (bpm - 110) / 300)))) }
            let fit = mood.fit(feel)
            return fit > 0.15 ? (track, fit * fit) : nil
        }
        // Songs that only fit a little, such as plain "Rock" for energy, are for small libraries.
        let good = scored.filter { $0.1 > 0.3 * 0.3 }
        return spread(choose(good.count >= limit * 2 ? good : scored, recent: recent, limit: limit, now: now))
    }

    static func favourites(from tracks: [Track], recent: Set<UUID> = [], limit: Int = 50, now: Date = .now) -> [Track] {
        spread(choose(tracks.filter(\.isFavourited).map { ($0, 1) }, recent: recent, limit: limit, now: now, perArtist: .max))
    }

    /// Songs that were liked or played more than once, and not in the last two months.
    static func forgotten(from tracks: [Track], recent: Set<UUID> = [], limit: Int = 35, now: Date = .now) -> [Track] {
        let scored: [(Track, Double)] = tracks.compactMap { track in
            guard isSong(track), let last = track.lastPlayedAt, now.timeIntervalSince(last) > 60 * 86_400,
                  track.playCount > 1 || track.isFavourited else { return nil }
            return (track, Double(min(track.playCount, 20)) + (track.isFavourited ? 5 : 0))
        }
        return spread(choose(scored, recent: recent, limit: limit, now: now))
    }

    /// Whole albums, the newest first, each in its own order.
    static func newest(from tracks: [Track], limit: Int = 50) -> [Track] {
        let albums = Dictionary(grouping: tracks.filter(isSong)) { track in
            // Songs without an album don't belong together.
            track.album.isEmpty ? track.id.uuidString : Album.id(artist: track.albumArtist.isEmpty ? track.artist : track.albumArtist, title: track.album)
        }
        let ordered = albums.map { (id: $0.key, added: $0.value.map(\.dateAdded).max()!, songs: $0.value) }
            .sorted { ($0.added, $0.id) > ($1.added, $1.id) }
        var result: [Track] = []
        for album in ordered where result.count < limit {
            result += album.songs.sorted {
                ($0.discNumber ?? 1, $0.trackNumber ?? 0, $0.title) < ($1.discNumber ?? 1, $1.trackNumber ?? 0, $1.title)
            }
        }
        return Array(result.prefix(limit))
    }

    static func anything(from tracks: [Track], recent: Set<UUID> = [], limit: Int = 50, now: Date = .now) -> [Track] {
        spread(choose(tracks.filter(isSong).map { ($0, 1) }, recent: recent, limit: limit, now: now))
    }

    // MARK: - Parts
    /// Radio never ends, and an interview or a spoken intro breaks a mix.
    private static func isSong(_ track: Track) -> Bool {
        if case .webRadio = track.uri { return false }
        // 0 is a cloud file whose length isn't known yet.
        return (track.durationSeconds == 0 || track.durationSeconds >= 60) && !GenreFeel.isSpeech(track.allGenres)
    }

    /// A song without a genre, or just "Rock", takes after its album or else its artist.
    static func feelings(of tracks: [Track]) -> [UUID: GenreFeel] {
        var known: [[String]: GenreFeel?] = [:]     // most songs share their genres with others
        var result: [UUID: GenreFeel] = [:], byAlbum: [String: [GenreFeel]] = [:], byArtist: [String: [GenreFeel]] = [:]
        var unclear: [Track] = []
        func album(_ track: Track) -> String { Album.id(artist: track.albumArtist, title: track.album) }
        for track in tracks {
            let genres = track.allGenres
            let feel: GenreFeel?
            if let seen = known[genres] { feel = seen } else { feel = GenreFeel.of(genres); known[genres] = .some(feel) }
            result[track.id] = feel
            guard let feel, !feel.isVague else { unclear.append(track); continue }
            if !track.album.isEmpty { byAlbum[album(track), default: []].append(feel) }
            if !track.artist.isEmpty { byArtist[mainArtist(track), default: []].append(feel) }
        }
        for track in unclear {
            let others = (track.album.isEmpty ? nil : byAlbum[album(track)]) ?? byArtist[mainArtist(track)]
            if let others { result[track.id] = average(others) }
        }
        // One tag alone is often a mistake, such as a loud band under "Easy Listening".
        let artists = byArtist.filter { $0.value.count >= 5 }.mapValues { average($0) }
        for track in tracks where track.allGenres.count == 1 {
            guard let own = result[track.id], !own.isVague, let usual = artists[mainArtist(track)] else { continue }
            result[track.id] = average([own, usual])
        }
        return result
    }

    /// "Ann", "Ann & Bob" and "Ann feat. Cat" count as one. Only for comparing, never shown.
    private static func mainArtist(_ track: Track) -> String {
        var name = track.artist.lowercased()
        for mark in [" feat", " ft.", " & ", " and ", ", ", ";", "/"] {
            if let range = name.range(of: mark), range.lowerBound > name.startIndex { name = String(name[..<range.lowerBound]) }
        }
        return name
    }

    private static func average(_ feels: [GenreFeel]) -> GenreFeel {
        func mean(_ part: KeyPath<GenreFeel, Double>) -> Double { feels.reduce(0) { $0 + $1[keyPath: part] } / Double(feels.count) }
        return GenreFeel(energy: mean(\.energy), dance: mean(\.dance), bright: mean(\.bright), wordless: mean(\.wordless))
    }

    /// Draws songs by chance, where a better fit has a better chance. At most a few of one
    /// artist, unless there are too few artists for a mix.
    private static func choose(_ scored: [(Track, Double)], recent: Set<UUID>, limit: Int, now: Date, perArtist: Int = 3) -> [Track] {
        let order = scored.map { track, score -> (track: Track, key: Double) in
            var weight = score
            if recent.contains(track.id) { weight *= 0.05 }
            if let last = track.lastPlayedAt, now.timeIntervalSince(last) < 2 * 86_400 { weight *= 0.3 }
            if track.isFavourited { weight *= 1.5 }
            return (track, log(Double.random(in: Double.ulpOfOne..<1)) / max(weight, 1e-9))
        }.sorted { $0.key > $1.key }

        var chosen: [Track] = [], left = order.map(\.track), count: [String: Int] = [:], names: Set<String> = []
        var cap = perArtist
        let enough = min(limit, 20)
        repeat {
            var later: [Track] = []
            for track in left where chosen.count < limit {
                let artist = mainArtist(track)
                // The same song from two albums, or from the phone and the server.
                let name = artist + "\n" + track.title.lowercased()
                if names.contains(name) { continue }
                guard count[artist, default: 0] < cap else { later.append(track); continue }
                names.insert(name)
                count[artist, default: 0] += 1
                chosen.append(track)
            }
            left = later
            cap = cap > .max / 2 ? .max : cap * 2
        } while chosen.count < enough && !left.isEmpty
        return chosen
    }

    /// Keeps songs of one artist apart where possible.
    static func spread(_ tracks: [Track]) -> [Track] {
        var left = tracks, result: [Track] = []
        while !left.isEmpty {
            let counts = Dictionary(left.map { ($0.artist, 1) }, uniquingKeysWith: +)
            let last = result.last?.artist
            // An artist with more songs than all the others together has to go now.
            let urgent = counts.first { $0.key != last && $0.value * 2 > left.count }?.key
            let next = left.firstIndex { urgent != nil ? $0.artist == urgent : $0.artist != last } ?? 0
            result.append(left.remove(at: next))
        }
        return result
    }
}

extension Track {
    /// Everything the song is tagged with. Some files hold several in one tag: "Rock; Pop".
    var allGenres: [String] {
        ([genre] + (moreGenres ?? [])).flatMap { $0.split(whereSeparator: { ";,\0".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) } }
            .filter { !$0.isEmpty }
    }
}
