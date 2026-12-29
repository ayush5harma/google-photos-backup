import Foundation
import Observation
import PhotosBackupCore

/// The WhatsApp folder picked in Settings: kept as a bookmark, read off the
/// main thread, with the chats the person turned on. A backup reads it again
/// as it starts.
@MainActor
@Observable
final class WhatsAppFolderModel {
    private(set) var hasFolder: Bool
    private(set) var status: WhatsAppFolderStatus?
    /// The last good read. Chat names live here and nowhere else.
    private(set) var source = WhatsAppSource(chats: [], items: [])
    private(set) var leftOutChats = 0
    private(set) var state = WhatsAppState()
    /// The chats that are on, as albums (WhatsAppSource.albums).
    private(set) var albums: [AlbumSnapshot] = []
    /// A backup in the background could not read the folder.
    private(set) var waitingForApp = false
    /// The folder of the last good read, whose access a run holds.
    @ObservationIgnored private(set) var folder: URL?
    /// Called when `albums` changed, and when a chat was turned on.
    @ObservationIgnored var albumsChanged: () -> Void = {}
    @ObservationIgnored var turnedOn: () -> Void = {}
    /// Both nil in fixture mode, which reads and writes nothing of the person's.
    @ObservationIgnored private let bookmark: WhatsAppFolderBookmark?
    @ObservationIgnored private let store: WhatsAppStore?
    /// A state file that is there and cannot be read is never written over.
    @ObservationIgnored private var mayWrite = true
    @ObservationIgnored private var work: Task<(WhatsAppFolderStatus, WhatsAppScanReport?), Never>?
    @ObservationIgnored private var loading: Task<Bool, Never>?
    @ObservationIgnored private var restored = false

    init(defaults: UserDefaults?, directory: URL?) {
        bookmark = defaults.map { WhatsAppFolderBookmark(defaults: $0) }
        store = directory.map { WhatsAppStore(url: $0.appendingPathComponent("whatsapp.json")) }
        hasFolder = bookmark?.isSet ?? false
        do {
            state = try store?.load() ?? WhatsAppState()
        } catch {
            mayWrite = false
            Log.photos.error("The WhatsApp choices could not be read, so they are left as they are")
        }
    }

    var chats: [WhatsAppChat] { source.chats }
    var chatsOn: Int { chats.count { state.isOn($0.key) } }
    /// Whether a backup has anything to look for in the folder.
    var isWanted: Bool { hasFolder && (!state.chatsOn.isEmpty || state.includeNewChats) }

    /// The remembered folder, read once a launch without asking for it again,
    /// and again when a background backup could not.
    func restore() {
        guard !restored || waitingForApp, status != .reading, let bookmark else { return }
        restored = true
        do {
            if let folder = try bookmark.resolve() { read(folder, picked: false) }
        } catch {
            waitingForApp = false
            status = .unreadable
        }
    }

    /// Reads the folder for a run. False when there is nothing to take from
    /// it: not wanted, or not readable, which never fails the run.
    func prepareForRun(background: Bool) async -> Bool {
        guard isWanted, let bookmark else { return false }
        var read = false
        if status == .reading, let loading {
            read = await loading.value
        } else {
            do {
                if let folder = try bookmark.resolve() {
                    restored = true
                    read = await self.read(folder, picked: false).value
                }
            } catch {
                status = .unreadable
            }
        }
        if !read, background { waitingForApp = true }
        return read
    }

    /// A file of a run could not be opened in the background.
    func wait() {
        waitingForApp = true
    }

    @discardableResult
    func choose(_ folder: URL) -> Task<Bool, Never> {
        restored = true
        return read(folder, picked: true)
    }

    func pickFailed() {
        status = .unreadable
    }

    /// Lets the folder go, with its chats and switches: a folder picked later
    /// starts with everything off.
    func forget() {
        work?.cancel()
        bookmark?.forget()
        store?.remove()
        mayWrite = true
        hasFolder = false
        waitingForApp = false
        status = nil
        folder = nil
        source = WhatsAppSource(chats: [], items: [])
        leftOutChats = 0
        state = WhatsAppState()
        makeAlbums()
    }

    func set(_ keys: [String], on: Bool) {
        change { $0.set(keys, on: on) }
        makeAlbums()
        if on { turnedOn() }
    }

    func includeNewChats(_ include: Bool) {
        change { $0.includeNewChats = include }
    }

    private func makeAlbums() {
        let made = source.albums(on: state.chatsOn)
        guard made != albums else { return }
        albums = made
        albumsChanged()
    }

    private func change(_ body: (inout WhatsAppState) -> Void) {
        body(&state)
        guard mayWrite, let store else { return }
        do {
            try store.save(state)
        } catch {
            Log.photos.error("The WhatsApp choices could not be saved")
        }
    }

    /// A pick replaces the saved folder only once it has been read: a wrong or
    /// unreadable one shows its line and leaves the saved folder alone.
    @discardableResult
    private func read(_ folder: URL, picked: Bool) -> Task<Bool, Never> {
        work?.cancel()
        status = .reading
        // Held until the bookmark is made, which needs it.
        let accessing = folder.startAccessingSecurityScopedResource()
        let known = state.known
        let scanning = Task.detached(priority: .userInitiated) { Self.scan(folder, known: known) }
        work = scanning
        let finished = Task { () -> Bool in
            defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
            let (result, report) = await scanning.value
            guard !scanning.isCancelled else { return false }
            status = result
            waitingForApp = false
            guard result.mayBeKept, let report else { return false }
            if picked {
                do {
                    try bookmark?.save(folder)
                } catch {
                    // An earlier folder must not come back at the next launch.
                    bookmark?.forget()
                    status = .notKept
                }
                hasFolder = bookmark?.isSet ?? false
            }
            self.folder = folder
            source = WhatsAppSource(report: report)
            leftOutChats = report.leftOutChats
            change {
                $0.known = report.known
                $0.meet(report.listedChats.map(\.key))
            }
            makeAlbums()
            return true
        }
        loading = finished
        return finished
    }

    /// Logs counts and the kind of a failure, never a path or a chat.
    private nonisolated static func scan(_ folder: URL,
                                         known: [WhatsAppFileStamp: String]) -> (WhatsAppFolderStatus, WhatsAppScanReport?) {
        let started = Date()
        do {
            let report = try WhatsAppMediaReader(picked: folder, known: known).scan()
            let skipped = report.skipped
            Log.photos.notice("""
            WhatsApp folder read in \(Int(Date().timeIntervalSince(started))) s: \(report.items.count) items, \
            \(report.chats.count) chats (\(report.leftOutChats) left out), \(report.hashed) files hashed; \
            skipped: \(skipped.noLocalFile) without a file, \(skipped.sticker) stickers, \
            \(skipped.otherType) of another type, \(skipped.outsideFolder) outside, \(skipped.unreadable) unreadable
            """)
            return (WhatsAppFolderStatus(report: report), report)
        } catch {
            let kind = (error as? WhatsAppReadError).map { "\($0)" } ?? "other"
            Log.photos.error("WhatsApp folder not read: \(kind, privacy: .public)")
            return (WhatsAppFolderStatus(error: error), nil)
        }
    }
}
