import Foundation

/// Why a chat's file was not copied to be sent. No case carries a path.
public enum WhatsAppCopyError: Error, Equatable, LocalizedError, Sendable {
    case gone, changed, unreadable, diskFull, folderGone

    public var errorDescription: String? {
        switch self {
        case .gone: "WhatsApp no longer has this file."
        case .changed: "This WhatsApp file changed; the next backup reads it again."
        case .unreadable: "This WhatsApp file could not be read."
        case .diskFull: "There is no room to copy this WhatsApp file."
        case .folderGone: "The WhatsApp folder is not there."
        }
    }
}

extension WhatsAppMediaItem {
    /// A private copy to send, for an uploader that takes a file's modified
    /// time as the photo's date (the Mac's bridge): the copy gets the item's
    /// timestamp and the file in the WhatsApp folder is left as it is. The
    /// copy is named by its bytes, so two chats' files of one name do not
    /// collide and no path of the app's holds a name of WhatsApp's.
    /// `picked` is the folder the person chose, to tell a file WhatsApp removed
    /// from a folder that is not there any more.
    public func stagedCopy(in directory: URL, from picked: URL? = nil) throws -> URL {
        let files = FileManager.default
        // A drive unplugged takes every file at once.
        func folderGone() -> Bool { picked.map { (try? WhatsAppDataFolder.resolve($0)) == nil } ?? false }
        guard files.fileExists(atPath: url.path) else {
            throw folderGone() ? WhatsAppCopyError.folderGone : .gone
        }
        let type = url.pathExtension.lowercased()
        let copy = directory.appendingPathComponent("\(contentHash).\(type)")
        try? files.removeItem(at: copy)
        do { try files.copyItem(at: url, to: copy) } catch {
            try? files.removeItem(at: copy)
            if (error as? CocoaError)?.code == .fileWriteOutOfSpace { throw WhatsAppCopyError.diskFull }
            throw folderGone() ? WhatsAppCopyError.folderGone : .unreadable
        }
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
