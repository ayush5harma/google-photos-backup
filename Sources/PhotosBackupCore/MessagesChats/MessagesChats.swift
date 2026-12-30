/// Conversations whose photos and videos go into an album each.
public enum MessagesChatBackup {
    public static let albumPrefix = "messages-chat:"
    public static let itemPrefix = "messages:"

    public static func albumID(for key: String) -> String { albumPrefix + key }
    public static func isChatAlbum(_ albumID: String) -> Bool { albumID.hasPrefix(albumPrefix) }
    public static func chatKey(of albumID: String) -> String? {
        isChatAlbum(albumID) ? String(albumID.dropFirst(albumPrefix.count)) : nil
    }
    public static func isItem(_ id: String) -> Bool { id.hasPrefix(itemPrefix) }
    /// What a log line says in place of a conversation's name.
    public static let spokenTitle = "a Messages conversation"
}
