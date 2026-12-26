import Foundation

extension String {
    /// For searching: "dont stop" finds "Don’t Stop", and "sigur ros" finds "Sigur Rós".
    var searchable: String {
        // Most names need nothing more, and a search goes through every song.
        if utf8.allSatisfy({ $0 < 128 && $0 != 0x27 && $0 != 0x2D && $0 != 0x60 }) { return lowercased() }
        var text = ""
        for character in folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil) {
            switch character {
            case "'", "’", "‘", "ʼ", "`", "´": continue
            case "-", "‐", "‑", "–", "—", "−":  text.append(" ")
            case "“", "”":                      text.append("\"")
            case "…":                           text.append("...")
            default:                            text.append(character)
            }
        }
        return text
    }
}
