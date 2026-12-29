import Foundation
import Observation
import PhotosBackupCore

/// The WhatsApp folder picked in Settings: kept as a bookmark, read off the
/// main thread, with the chats the person turned on. Nothing from it is
/// uploaded yet.
@MainActor
@Observable
final class WhatsAppFolderModel {
    private(set) var hasFolder: Bool
    private(set) var status: WhatsAppFolderStatus?
    /// The chats of the last good read, most media first. Their names live
    /// here and nowhere else.
    private(set) var chats: [WhatsAppChat] = []
    private(set) var leftOutChats = 0
    private(set) var state = WhatsAppState()
    /// Both nil in fixture mode, which reads and writes nothing of the person's.
    @ObservationIgnored private let bookmark: WhatsAppFolderBookmark?
    @ObservationIgnored private let store: WhatsAppStore?
    /// A state file that is there and cannot be read is never written over.
    @ObservationIgnored private var mayWrite = true
    @ObservationIgnored private var reading: Task<(WhatsAppFolderStatus, WhatsAppScanReport?), Never>?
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

    var chatsOn: Int { chats.count { state.isOn($0.key) } }

    /// The remembered folder, read once a launch without asking for it again.
    func restore() {
        guard !restored, let bookmark else { return }
        restored = true
        do {
            if let folder = try bookmark.resolve() { read(folder, picked: false) }
        } catch {
            status = .unreadable
        }
    }

    func choose(_ folder: URL) {
        restored = true
        read(folder, picked: true)
    }

    func pickFailed() {
        status = .unreadable
    }

    /// Lets the folder go, with its chats and switches: a folder picked later
    /// starts with everything off.
    func forget() {
        reading?.cancel()
        bookmark?.forget()
        store?.remove()
        mayWrite = true
        hasFolder = false
        status = nil
        chats = []
        leftOutChats = 0
        state = WhatsAppState()
    }

    func set(_ keys: [String], on: Bool) {
        change { $0.set(keys, on: on) }
    }

    func includeNewChats(_ include: Bool) {
        change { $0.includeNewChats = include }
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
    private func read(_ folder: URL, picked: Bool) {
        reading?.cancel()
        status = .reading
        // Held until the bookmark is made, which needs it.
        let accessing = folder.startAccessingSecurityScopedResource()
        let known = state.known
        let work = Task.detached(priority: .userInitiated) { Self.scan(folder, known: known) }
        reading = work
        Task {
            defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
            let (result, report) = await work.value
            guard !work.isCancelled else { return }
            status = result
            guard result.mayBeKept, let report else { return }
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
            chats = report.listedChats
            leftOutChats = report.leftOutChats
            change {
                $0.known = report.known
                $0.meet(report.listedChats.map(\.key))
            }
        }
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
