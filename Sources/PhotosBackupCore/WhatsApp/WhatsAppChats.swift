import Foundation

extension WhatsAppChat {
    /// What the chat list shows. About 1% of chats have no name.
    public var displayName: String { name ?? "Chat \(key.prefix(6))" }

    public var countsText: String {
        "\(photos.formatted()) \(photos == 1 ? "photo" : "photos"), \(videos.formatted()) \(videos == 1 ? "video" : "videos")"
    }
}

public enum WhatsAppChatList {
    /// The chats with something to send, most media first.
    public static func listed(_ chats: [WhatsAppChat]) -> [WhatsAppChat] {
        chats.filter { !$0.isLeftOut && $0.photos + $0.videos > 0 }.sorted { first, second in
            let counts = (first.photos + first.videos, second.photos + second.videos)
            if counts.0 != counts.1 { return counts.0 > counts.1 }
            let order = first.displayName.localizedStandardCompare(second.displayName)
            return order == .orderedSame ? first.key < second.key : order == .orderedAscending
        }
    }

    public static func matching(_ search: String, in chats: [WhatsAppChat]) -> [WhatsAppChat] {
        let wanted = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return chats }
        return chats.filter { $0.displayName.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

/// What is kept about the WhatsApp source between launches: which chats are
/// on, by chat key. No name, address or path. The hashes of the files already
/// read are in WhatsAppHashStore.
public struct WhatsAppState: Codable, Equatable, Sendable {
    /// Whether a chat seen for the first time is on.
    public var includeNewChats = false
    /// Every chat seen so far, by key, and whether it is on. Turning a chat
    /// off only stops new uploads.
    public private(set) var choices: [String: Bool] = [:]
    /// A background backup left WhatsApp out: the next one that can read the
    /// folder is still owed, also after a relaunch.
    public var owed: Bool?

    public init() {}

    public var chatsOn: Set<String> { Set(choices.filter(\.value).keys) }

    public func isOn(_ key: String) -> Bool { choices[key] == true }

    /// Whether a read opens this chat's files: it is on, or it has never been
    /// seen and new chats are included.
    public func wants(_ key: String) -> Bool { choices[key] ?? includeNewChats }

    /// Records the chats of a read, so that "Include New Chats" reaches only
    /// the ones that appear after it was switched on.
    public mutating func meet(_ keys: [String]) {
        for key in keys where choices[key] == nil { choices[key] = includeNewChats }
    }

    public mutating func set(_ keys: [String], on: Bool) {
        for key in keys { choices[key] = on }
    }
}

/// The state as JSON in the app's own folder, written atomically.
public struct WhatsAppStore: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// An empty state when there is no file; throws for one that cannot be
    /// read, which the caller must then not write over.
    public func load() throws -> WhatsAppState {
        guard FileManager.default.fileExists(atPath: url.path) else { return WhatsAppState() }
        return try JSONDecoder().decode(WhatsAppState.self, from: Data(contentsOf: url))
    }

    public func save(_ state: WhatsAppState) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    public func remove() { try? FileManager.default.removeItem(at: url) }
}
