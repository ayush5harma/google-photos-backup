import Foundation

/// What comes from a chat rather than from the Photos library: a WhatsApp
/// chat's items and albums, and a Messages conversation's. The record of an
/// upload treats both alike: a chat item is archived once its album holds it,
/// and is never taken for a Photos item when another chat item is judged.
public enum ChatItems {
    public static func isItem(_ id: String) -> Bool {
        WhatsAppBackup.isItem(id) || MessagesChatBackup.isItem(id)
    }

    public static func isChatAlbum(_ albumID: String) -> Bool {
        WhatsAppBackup.isChatAlbum(albumID) || MessagesChatBackup.isChatAlbum(albumID)
    }
}

extension MessagesMediaItem {
    /// The SHA-1 Google dedupes by, for a record that kept none: read only
    /// while the file still holds the bytes the id names.
    public func archiveRead() -> ChatArchiveRead {
        guard FileManager.default.fileExists(atPath: path) else { return .gone }
        guard let hashes = MessagesMediaScanner.contentHashes(of: URL(fileURLWithPath: path)) else { return .unreadable }
        return hashes.sha256 == contentHash ? .read(hashes.sha1) : .gone
    }
}
