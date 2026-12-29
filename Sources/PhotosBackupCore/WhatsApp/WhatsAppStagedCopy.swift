import Foundation

/// Why a chat's file was not copied to be sent. No case carries a path.
public enum WhatsAppCopyError: Error, Equatable, LocalizedError, Sendable {
    case gone, changed, unreadable

    public var errorDescription: String? {
        switch self {
        case .gone: "WhatsApp no longer has this file."
        case .changed: "This WhatsApp file changed; the next backup reads it again."
        case .unreadable: "This WhatsApp file could not be read."
        }
    }
}

extension WhatsAppMediaItem {
    /// A private copy to send, for an uploader that takes a file's modified
    /// time as the photo's date (the Mac's bridge): the copy gets the item's
    /// timestamp and the file in the WhatsApp folder is left as it is. The
    /// copy is named by its bytes, so two chats' files of one name do not
    /// collide and no path of the app's holds a name of WhatsApp's.
    public func stagedCopy(in directory: URL) throws -> URL {
        let files = FileManager.default
        guard files.fileExists(atPath: url.path) else { throw WhatsAppCopyError.gone }
        let type = url.pathExtension.lowercased()
        let copy = directory.appendingPathComponent("\(contentHash).\(type)")
        try? files.removeItem(at: copy)
        do { try files.copyItem(at: url, to: copy) } catch { throw WhatsAppCopyError.unreadable }
        var kept = false
        defer { if !kept { try? files.removeItem(at: copy) } }
        // A file replaced by a link since the read is copied as a link, and
        // setting its date or sending it would reach outside the folder.
        let attributes = try? files.attributesOfItem(atPath: copy.path)
        guard attributes?[.type] as? FileAttributeType == .typeRegular else { throw WhatsAppCopyError.changed }
        // The copy is checked, not the original, so what is sent is what was
        // hashed.
        guard let hash = MessagesMediaScanner.contentHash(of: copy) else { throw WhatsAppCopyError.unreadable }
        guard hash == contentHash else { throw WhatsAppCopyError.changed }
        do { try files.setAttributes([.modificationDate: timestamp], ofItemAtPath: copy.path) }
        catch { throw WhatsAppCopyError.unreadable }
        kept = true
        return copy
    }
}
