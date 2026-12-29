/// The title of the Google Photos album of each chat.
public enum WhatsAppAlbumTitle {
    /// Keeps the longest title, "WhatsApp – " + name + " · " + a whole key,
    /// at 100 characters.
    static let nameLimit = 70

    /// Titles for all chats at once, by chat key, because a name two chats
    /// share marks both. A chat's title can therefore change when another of
    /// its name first appears: an album, once made, is followed by the key.
    public static func titles(for names: [String: String?]) -> [String: String] {
        let plain = Dictionary(uniqueKeysWithValues: names.map { key, name in
            (key, "WhatsApp – \(cleaned(name) ?? "Chat \(key.prefix(6))")")
        })
        var titles = plain
        // Four characters of the key; the whole key should even those match.
        for length in [4, Int.max] {
            for shared in Dictionary(grouping: titles.keys, by: { titles[$0] ?? "" }).values where shared.count > 1 {
                for key in shared { titles[key] = "\(plain[key] ?? "") · \(key.prefix(length))" }
            }
        }
        return titles
    }

    /// A display name on one line, cut to size; nil when nothing would show.
    static func cleaned(_ name: String?) -> String? {
        guard let name else { return nil }
        let joined = name.split { $0.isWhitespace || $0.unicodeScalars.allSatisfy { $0.properties.generalCategory == .control } }
            .joined(separator: " ")
        // Direction marks and zero-width spaces alone show as no name at all.
        let visible = joined.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .format, .spaceSeparator, .control: false
            default: true
            }
        }
        guard visible else { return nil }
        let cut = String(joined.prefix(nameLimit))
        return cut.hasSuffix(" ") ? String(cut.dropLast()) : cut
    }
}
