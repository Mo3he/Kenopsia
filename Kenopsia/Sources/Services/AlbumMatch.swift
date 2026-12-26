import Foundation

// MARK: - AlbumTitle
/// An album's name without what taggers and shops add to it: "The Beatles Disc 1 (2009 Stereo
/// Remaster)" is "The Beatles". A nickname in brackets is kept apart: "The Beatles (White Album)".
struct AlbumTitle {
    let name: String
    let nickname: String?

    init(_ title: String) {
        var text = title.replacingOccurrences(of: "_", with: " ")
        nickname = Self.bracketed(in: text).first(where: Self.isNickname)
        for pattern in Self.additions {
            let shorter = text.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
            if !AlbumMatch.words(shorter).isEmpty { text = shorter }
        }
        name = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let additions = [
        #"\s*[\(\[][^\)\]]*[\)\]]"#,
        #"^(19|20)\d\d\s+-\s+(?=\D)"#,
        #"[\s,:-]*\b(disc|disk|cd)\s*(\d+|one|two|three|four)\s*$"#,
        #"(\s+-\s+single|\s+(-\s+)?(ep|lp))$"#,
        #"\s*-\s*[^-]*\b(edition|remaster|remastered|version)$"#,
        #"[\s-]*\b(original\s+)?((motion\s+picture|movie|television|tv|game)\s+)?(soundtrack|ost)(\s+album)?$"#
    ]

    private static func bracketed(in text: String) -> [String] {
        text.matches(of: /[\(\[]([^\)\]]+)[\)\]]/).map { String($0.1) }
    }

    /// "White Album" and "Blue Album", and not "Deluxe Edition", "Disc 2" or "2009".
    private static func isNickname(_ text: String) -> Bool {
        let words = AlbumMatch.words(text)
        let edition: Set = ["remaster", "remastered", "remasters", "edition", "version", "deluxe", "expanded", "bonus",
                            "disc", "disk", "cd", "vol", "vols", "volume", "part", "pt", "mix", "mixes", "remix", "mono",
                            "stereo", "live", "soundtrack", "ost", "anniversary", "ep", "single", "explicit", "clean",
                            "import", "reissue", "feat", "ft", "featuring", "special", "limited", "original", "digital",
                            "box", "set", "release", "uk", "us", "japan", "lp", "vinyl", "score", "recordings", "tracks"]
        return words.count >= 2 && edition.isDisjoint(with: words) && !words.contains { $0.allSatisfy(\.isNumber) }
    }
}

// MARK: - AlbumMatch
/// Decides whether an online search result is the album that was asked for. No cover is
/// better than somebody else's.
enum AlbumMatch {
    static func isSame(artist: String, album: String, foundArtist: String, foundAlbum: String) -> Bool {
        score(artist: artist, album: album, foundArtist: foundArtist, foundAlbum: foundAlbum) != nil
    }

    /// How well it fits, higher is better, or nil for another album.
    static func score(artist: String, album: String, foundArtist: String, foundAlbum: String) -> Int? {
        let wantedArtist = words(mainArtist(artist)), gotArtist = words(foundArtist)
        guard !wantedArtist.isEmpty, !gotArtist.isEmpty,
              contains(gotArtist, wantedArtist) || contains(wantedArtist, gotArtist)
                || isMisspelling(wantedArtist.joined(), gotArtist.joined()) else { return nil }
        let wanted = AlbumTitle(album), got = AlbumTitle(foundAlbum)
        // Spaces don't count: "Aquestion Of Balance".
        // Shops call it "The Beatles 1962-1966", so the artist's name in front doesn't either.
        let name = withoutPrefix(wantedArtist, titleWords(wanted.name)).joined()
        let gotName = withoutPrefix(gotArtist, titleWords(got.name)).joined()
        let nickname = wanted.nickname.map { words($0).joined() }, gotNickname = got.nickname.map { words($0).joined() }
        guard !name.isEmpty else { return nil }
        if name == gotName {
            if nickname == gotNickname { return 3 }
            // Weezer has a blue album and a green one, both called "Weezer".
            return nickname == nil || gotNickname == nil ? 2 : nil
        }
        // "White Album" for "The Beatles (White Album)", and the other way round.
        return name == gotNickname || (nickname != nil && nickname == gotName) ? 1 : nil
    }

    static func isSameArtist(_ one: String, _ other: String) -> Bool {
        let a = words(one), b = words(other)
        // Some names are only signs, such as "!!!".
        return a.isEmpty || b.isEmpty ? one.lowercased() == other.lowercased() : a == b
    }

    /// Not a name that stands for several artists, or for none.
    static func isRealArtist(_ name: String) -> Bool {
        !["", "various artists", "various", "va", "unknown artist", "[unknown artist]", "soundtrack"]
            .contains(name.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// The artist without the guests: "Queen feat. David Bowie".
    static func mainArtist(_ name: String) -> String {
        let short = name.replacingOccurrences(of: #"(\s+[\(\[]?(feat|ft|featuring)\b\.?|\s*;).*$"#, with: "",
                                              options: [.regularExpression, .caseInsensitive])
        return words(short).isEmpty ? name : short
    }

    static func words(_ text: String) -> [String] {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: #"['’]"#, with: "", options: .regularExpression)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && $0 != "the" }
    }

    /// "Greatest Hits, Vol. 2" is "Greatest Hits II".
    private static func titleWords(_ title: String) -> [String] {
        let numbers = ["ii": "2", "iii": "3", "iv": "4"]
        let all = words(title)
        let useful = all.filter { !["vol", "volume"].contains($0) }
        return (useful.isEmpty ? all : useful).map { numbers[$0] ?? $0 }
    }

    private static func withoutPrefix(_ prefix: [String], _ list: [String]) -> [String] {
        list.count > prefix.count && list.starts(with: prefix) ? Array(list.dropFirst(prefix.count)) : list
    }

    /// One letter wrong in a long name: "Red Hot Chilli Peppers". Titles have to be right, as
    /// "Use Your Illusion I" isn't "Use Your Illusion II".
    static func isMisspelling(_ one: String, _ other: String) -> Bool {
        let a = Array(one), b = Array(other)
        guard min(a.count, b.count) >= 8, abs(a.count - b.count) <= 1 else { return false }
        let start = zip(a, b).prefix { $0 == $1 }.count
        let end = zip(a.reversed(), b.reversed()).prefix { $0 == $1 }.count
        return start + end >= max(a.count, b.count) - 1
    }

    /// Whole words in a row, so "Night Sky & Dallas" contains "Night Sky" but "Airbourne"
    /// doesn't contain "Air".
    private static func contains(_ list: [String], _ part: [String]) -> Bool {
        guard part.count <= list.count else { return false }
        return (0...(list.count - part.count)).contains { Array(list[$0..<($0 + part.count)]) == part }
    }
}
