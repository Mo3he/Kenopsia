import Foundation
import UIKit

// MARK: - PhotoCredit
/// Who made a picture and what they allow. Most pictures on Wikimedia Commons may be used by
/// anyone who shows this.
struct PhotoCredit: Codable, Equatable {
    var author: String
    var license: String
    /// The picture's own page, with everything about it.
    var page: URL

    private static let storeKey = "artistPhotoCredits"

    static func stored(forKey key: String, in defaults: UserDefaults = .standard) -> PhotoCredit? {
        (defaults.dictionary(forKey: storeKey)?[key] as? Data).flatMap { try? JSONDecoder().decode(PhotoCredit.self, from: $0) }
    }

    static func remove(forKey key: String, in defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: storeKey) ?? [:]
        guard all.removeValue(forKey: key) != nil else { return }
        defaults.set(all, forKey: storeKey)
    }

    func store(forKey key: String, in defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: Self.storeKey) ?? [:]
        all[key] = try? JSONEncoder().encode(self)
        defaults.set(all, forKey: Self.storeKey)
    }
}

// MARK: - WikimediaPhotos
/// Pictures of artists from Wikimedia Commons, the picture library of Wikipedia. Wikidata
/// knows which picture belongs to whom. Both are free to use, for any purpose, without a key.
struct WikimediaPhotos {
    let session: URLSession

    /// Nil when there is no picture. Throws when a server didn't answer properly.
    func photo(of artist: String) async throws -> (data: Data, credit: PhotoCredit)? {
        // P434 is the artist's number at MusicBrainz, so this finds only people who make music.
        let words = artist.replacingOccurrences(of: "\"", with: " ")
        let found = try await ask(WikidataSearch.self, "www.wikidata.org", [
            "action": "query", "list": "search", "srlimit": "5", "srsearch": "\"\(words)\" haswbstatement:P434",
        ])
        let ids = found.query.search.map(\.title)
        guard !ids.isEmpty else { return nil }
        let items = try await ask(WikidataItems.self, "www.wikidata.org", [
            "action": "wbgetentities", "props": "labels|aliases|claims", "languages": "en|mul|de|fr|es|nl|ja|ru",
            "ids": ids.joined(separator: "|"),
        ])
        guard let file = items.photo(of: artist, order: ids) else { return nil }
        let info = try await ask(CommonsFile.self, "commons.wikimedia.org", [
            "action": "query", "prop": "imageinfo", "titles": "File:\(file)", "iiprop": "url|extmetadata",
            "iiurlwidth": "960", "iiextmetadatafilter": "Artist|LicenseShortName", "iiextmetadatalanguage": "en",
        ])
        guard let (url, credit) = info.photo else { return nil }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return Self.square(data).map { ($0, credit) }
    }

    private func ask<Answer: Decodable>(_ type: Answer.Type, _ host: String, _ items: [String: String]) async throws -> Answer {
        var comps = URLComponents(string: "https://\(host)/w/api.php")!
        comps.queryItems = (items.merging(["format": "json", "formatversion": "2"]) { $1 })
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let (data, _) = try await session.data(from: comps.url!)
        return try JSONDecoder().decode(Answer.self, from: data)
    }

    /// Artists are shown in a circle. Heads are near the top of a tall picture.
    static func square(_ data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let side = min(image.size.width, image.size.height)
        guard side > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
            .jpegData(withCompressionQuality: 0.85) { context in
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: side, height: side))
                image.draw(at: CGPoint(x: (side - image.size.width) / 2, y: (side - image.size.height) * 0.15))
            }
    }
}

// MARK: - Answers
private struct WikidataSearch: Decodable {
    struct Query: Decodable { let search: [Hit] }
    struct Hit: Decodable { let title: String }
    let query: Query
}

struct WikidataItems: Decodable {
    let entities: [String: Item]

    struct Item: Decodable {
        var names: [String] = []
        var photo: String?

        private enum Keys: String, CodingKey { case labels, aliases, claims }
        private struct Name: Decodable { let value: String }
        private struct Claims: Decodable { let P18: [Claim]? }
        private struct Claim: Decodable {
            struct Snak: Decodable { let datavalue: Name? }
            let mainsnak: Snak
            let rank: String?
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            // Each of these is an empty list instead of an object when there is nothing in it.
            names = (try? values.decode([String: Name].self, forKey: .labels))?.values.map(\.value) ?? []
            names += (try? values.decode([String: [Name]].self, forKey: .aliases))?.values.flatMap { $0.map(\.value) } ?? []
            let pictures = (try? values.decode(Claims.self, forKey: .claims))?.P18 ?? []
            photo = (pictures.first { $0.rank == "preferred" } ?? pictures.first)?.mainsnak.datavalue?.value
        }
    }

    /// The picture of the first one, best match first, who has exactly this name.
    func photo(of artist: String, order: [String]) -> String? {
        order.lazy.compactMap { entities[$0] }
            .filter { $0.names.contains { AlbumMatch.isSameArtist($0, artist) } }
            .compactMap(\.photo).first
    }
}

struct CommonsFile: Decodable {
    struct Query: Decodable { let pages: [Page] }
    struct Page: Decodable { let imageinfo: [Info]? }
    struct Info: Decodable {
        let thumburl: URL?
        let url: URL
        let descriptionurl: URL
        let extmetadata: Details?
    }
    struct Details: Decodable {
        struct Text: Decodable { let value: String }
        let Artist: Text?
        let LicenseShortName: Text?
    }
    let query: Query

    var photo: (URL, PhotoCredit)? {
        guard let info = query.pages.first?.imageinfo?.first else { return nil }
        // The name can come with a link around it.
        let author = (info.extmetadata?.Artist?.value ?? "")
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#039;", with: "'").replacingOccurrences(of: "&nbsp;", with: " ")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return (info.thumburl ?? info.url,
                PhotoCredit(author: author.isEmpty ? "Unknown photographer" : String(author.prefix(80)),
                            license: info.extmetadata?.LicenseShortName?.value ?? "Wikimedia Commons",
                            page: info.descriptionurl))
    }
}
