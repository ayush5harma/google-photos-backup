import Foundation

/// What the app says about the picked folder. Counts only: no chat is named.
public enum WhatsAppFolderStatus: Equatable, Sendable {
    case reading
    /// Photo and video files, and the chats that have any.
    case read(items: Int, chats: Int)
    case noData
    case unreadable
    case databaseUnreadable
    /// No bookmark could be made: the folder would be asked for again.
    case notKept

    public init(report: WhatsAppScanReport) {
        // Files that are all there and all refused are not "0 photos".
        if report.items.isEmpty, report.skipped.unreadable > 0, report.files == 0 || report.openFailures > 0 {
            self = .unreadable
        } else {
            self = .read(items: report.files, chats: report.chats.count { $0.photos + $0.videos > 0 })
        }
    }

    public init(error: any Error) {
        switch error as? WhatsAppReadError {
        case .noData: self = .noData
        case .databaseUnreadable: self = .databaseUnreadable
        case .unreadable, .snapshotFailed, nil: self = .unreadable
        }
    }

    /// Whether the folder this is about may take the saved one's place: a
    /// wrong or unreadable pick never does.
    public var mayBeKept: Bool {
        if case .read = self { true } else { false }
    }

    public var text: String {
        switch self {
        case .reading: "Reading the folder…"
        case let .read(items, chats):
            "\(items.formatted()) \(items == 1 ? "photo or video" : "photos and videos") in \(chats.formatted()) \(chats == 1 ? "chat" : "chats")"
        case .noData: "This folder has no WhatsApp data"
        case .unreadable: "Photos Backup cannot read this folder"
        case .databaseUnreadable: "Photos Backup cannot read the WhatsApp database in this folder"
        case .notKept: "Photos Backup cannot keep access to this folder"
        }
    }
}
