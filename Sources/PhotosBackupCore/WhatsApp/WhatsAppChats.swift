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

    private static func wanted(_ search: String) -> String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Turn On All and Turn Off All reach every chat, so they are not shown
    /// over a search, where they would read as the ones found.
    public static func offersAll(search: String) -> Bool { wanted(search).isEmpty }

    public static func matching(_ search: String, in chats: [WhatsAppChat]) -> [WhatsAppChat] {
        let wanted = wanted(search)
        guard !wanted.isEmpty else { return chats }
        return chats.filter { $0.displayName.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

/// What is kept about the WhatsApp source between launches: which chats are
/// on, by chat key. No name, address or path. The hashes of the files already
/// read are in WhatsAppHashStore.
public struct WhatsAppState: Codable, Equatable, Sendable {
    /// Whether a chat seen for the first time is on.
    public var includeNewChats = false {
        didSet { dropDebt() }
    }
    /// Every chat seen so far, by key, and whether it is on. Turning a chat
    /// off only stops new uploads.
    public private(set) var choices: [String: Bool] = [:]
    /// Unset until the person moves the switch, also in choices saved before
    /// there was one.
    private var archives: Bool?
    /// "Archive after adding to the album", on unless turned off. Turning it
    /// off unarchives nothing.
    public var archivesFiled: Bool {
        get { archives ?? true }
        set { archives = newValue }
    }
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
        dropDebt()
    }

    /// Every chat ever seen, also one that is no longer listed.
    public mutating func turnAllOff() {
        set(Array(choices.keys), on: false)
    }

    /// Whether a backup has anything to look for.
    public var isWanted: Bool { !chatsOn.isEmpty || includeNewChats }
    /// Whether opening the app should start the backup that was left.
    public var owesARun: Bool { owed == true && isWanted }

    private mutating func dropDebt() {
        if !isWanted { owed = nil }
    }
}

/// The switches as the read going now sees them. It runs on its own thread and
/// asks before each file, so that a chat turned off meanwhile is not opened.
public final class WhatsAppSwitches: @unchecked Sendable {
    private let lock = NSLock()
    private var state: WhatsAppState

    public init(_ state: WhatsAppState) {
        self.state = state
    }

    public func update(_ state: WhatsAppState) {
        lock.withLock { self.state = state }
    }

    public func wants(_ key: String) -> Bool {
        lock.withLock { state.wants(key) }
    }
}

/// The choices and the file they live in. One that is there and cannot be read
/// is never written over, as for the app's settings.
public struct WhatsAppChoices: Sendable {
    private let store: WhatsAppStore?
    public private(set) var state = WhatsAppState()
    public private(set) var isUnreadable = false

    public static let unreadableNotice = "The saved WhatsApp choices cannot be read, so nothing is saved over them. "
        + "Forget Folder starts again."

    /// Without a store nothing is read or written.
    public init(store: WhatsAppStore?) {
        self.store = store
        do {
            state = try store?.load() ?? WhatsAppState()
        } catch {
            isUnreadable = true
        }
    }

    public mutating func change(_ body: (inout WhatsAppState) -> Void) throws {
        var changed = state
        body(&changed)
        guard changed != state else { return }
        state = changed
        if !isUnreadable { try store?.save(state) }
    }

    /// The archive switch is kept: forgetting a folder must not start
    /// archiving again for someone who turned it off.
    public mutating func forget() {
        let archives = isUnreadable || state.archivesFiled
        store?.remove()
        state = WhatsAppState()
        isUnreadable = false
        if !archives { try? change { $0.archivesFiled = false } }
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
