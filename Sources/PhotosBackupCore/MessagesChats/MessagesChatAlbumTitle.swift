/// The title of the Google Photos album of each conversation.
public enum MessagesChatAlbumTitle {
    /// Titles for all conversations at once, by chat key, because a name two
    /// of them share marks both. A cleaned name is at most
    /// `WhatsAppAlbumTitle.nameLimit`, so the longest title stays at 100.
    public static func titles(for names: [String: String?]) -> [String: String] {
        let plain = Dictionary(uniqueKeysWithValues: names.map { key, name in
            (key, "\(WhatsAppAlbumTitle.cleaned(name) ?? "Conversation \(key.prefix(6))") – iMessage")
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
}
