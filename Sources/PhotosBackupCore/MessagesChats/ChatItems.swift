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
