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
    /// Called when `albums` changed, and when there is something a run has
    /// not taken: a chat turned on, or one owed that can be read again.
    @ObservationIgnored var albumsChanged: () -> Void = {}
    @ObservationIgnored var hasNewWork: () -> Void = {}
    /// Both nil in fixture mode, which reads and writes nothing of the person's.
    @ObservationIgnored private let bookmark: WhatsAppFolderBookmark?
    @ObservationIgnored private let store: WhatsAppStore?
    @ObservationIgnored private let hashes: WhatsAppHashStore
    /// A state file that is there and cannot be read is never written over.
    @ObservationIgnored private var mayWrite = true
    /// The read going now, and how many have been started or called off: a
    /// finished read that is no longer the latest is dropped.
    @ObservationIgnored private var scanning: Task<(WhatsAppFolderStatus, WhatsAppScanReport?), Never>?
    @ObservationIgnored private var reads = 0
    @ObservationIgnored private var lastGoodRead: Date?
    @ObservationIgnored private var restored = false

    init(defaults: UserDefaults?, directory: URL?) {
        bookmark = defaults.map { WhatsAppFolderBookmark(defaults: $0) }
        store = directory.map { WhatsAppStore(url: $0.appendingPathComponent("whatsapp.json")) }
        hashes = WhatsAppHashStore(url: directory?.appendingPathComponent("whatsapp-hashes.json"))
        hasFolder = bookmark?.isSet ?? false
        // A copy of the database a killed app left behind.
        if directory != nil { WhatsAppMediaReader.sweep() }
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
    /// and again while a backup is owed what it could not read.
    func restore() {
        guard !restored || waitingForApp || state.owed == true, scanning == nil, let bookmark else { return }
        restored = true
        do {
            guard let folder = try bookmark.resolve() else { return }
            let reading = read(folder, picked: false)
            Task {
                await reading.value
                // The app was opened after a background backup left WhatsApp
                // out. Only here: a run's own read is that backup.
                if state.owed == true, isFresh { hasNewWork() }
            }
        } catch {
            waitingForApp = false
            status = .unreadable
        }
    }

    /// Reads the folder for a run, unless it was read a moment ago (a refresh
    /// task sizes its backlog and then runs, in about half a minute). False
    /// when there is nothing to take: not wanted, the run stopped, or not
    /// readable, which never fails the run.
    func prepareForRun(background: Bool) async -> Bool {
        guard isWanted, let bookmark else { return false }
        var mine: Int?
        while true {
            // A pick or a switch may replace this run's read with its own.
            await settle()
            if Task.isCancelled {
                // Stopped: nobody else wants this run's own read.
                if reads == mine { cancelRead() }
                return false
            }
            // The latest read was this run's and is still not enough: it failed.
            if isReady || reads == mine { break }
            do {
                guard let folder = try bookmark.resolve() else { break }
                restored = true
                read(folder, picked: false)
                mine = reads
            } catch {
                status = .unreadable
                break
            }
        }
        guard isReady else {
            if background { wait() }
            return false
        }
        if state.owed == true { change { $0.owed = nil } }
        return true
    }

    private var isFresh: Bool { lastGoodRead.map { -$0.timeIntervalSinceNow < 30 } ?? false }
    /// Whether a run can take the chats that are on without another read.
    private var isReady: Bool { isFresh && source.covers(state.chatsOn) }

    /// Waits for the read going now. Polled, so that stopping the run returns
    /// at once, which awaiting the read's task would not.
    private func settle() async {
        while scanning != nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
    }

    private func cancelRead() {
        scanning?.cancel()
        scanning = nil
        reads += 1
        status = nil
    }

    /// A run in the background could not read the folder or one of its files.
    func wait() {
        waitingForApp = true
        lastGoodRead = nil
        change { $0.owed = true }
    }

    @discardableResult
    func choose(_ folder: URL) -> Task<Void, Never> {
        restored = true
        return read(folder, picked: true)
    }

    func pickFailed() {
        status = .unreadable
    }

    /// Lets the folder go, with its chats, switches and hashes: a folder picked later
    /// starts with everything off.
    func forget() {
        cancelRead()
        bookmark?.forget()
        store?.remove()
        hashes.remove()
        mayWrite = true
        hasFolder = false
        waitingForApp = false
        lastGoodRead = nil
        folder = nil
        source = WhatsAppSource(chats: [], items: [])
        leftOutChats = 0
        state = WhatsAppState()
        makeAlbums()
    }

    func set(_ keys: [String], on: Bool) {
        change { $0.set(keys, on: on) }
        makeAlbums()
        guard on else { return }
        // Its files have not been opened: read before a run can take it.
        if !source.covers(state.chatsOn), let folder = (try? bookmark?.resolve()) ?? folder { read(folder, picked: false) }
        hasNewWork()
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
        var changed = state
        body(&changed)
        // Most reads change nothing, and the hashes make this a large file.
        guard changed != state else { return }
        state = changed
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
    private func read(_ folder: URL, picked: Bool) -> Task<Void, Never> {
        scanning?.cancel()
        reads += 1
        let number = reads
        status = .reading
        // Held until the bookmark is made, which needs it.
        let accessing = folder.startAccessingSecurityScopedResource()
        let choices = state, hashes = hashes, session = hashes.session()
        let scan = Task.detached(priority: .userInitiated) { Self.scan(folder, choices: choices, hashes: hashes, session: session) }
        scanning = scan
        return Task {
            defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
            let (result, report) = await scan.value
            guard number == reads else { return }
            scanning = nil
            status = result
            waitingForApp = false
            guard result.mayBeKept, let report else {
                if !picked { lastGoodRead = nil }
                return
            }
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
            lastGoodRead = Date()
            source = WhatsAppSource(report: report)
            leftOutChats = report.leftOutChats
            change { $0.meet(report.listedChats.map(\.key)) }
            makeAlbums()
        }
    }

    /// Logs counts and the kind of a failure, never a path or a chat.
    private nonisolated static func scan(_ folder: URL, choices: WhatsAppState, hashes: WhatsAppHashStore,
                                         session: Int) -> (WhatsAppFolderStatus, WhatsAppScanReport?) {
        let started = Date()
        do {
            let report = try WhatsAppMediaReader(picked: folder, known: hashes.known(), wants: { choices.wants($0) },
                                                 checkpoint: { hashes.merge($0, session: session) }).scan()
            if WhatsAppFolderStatus(report: report).mayBeKept { hashes.replace(report.known, session: session) }
            let skipped = report.skipped
            Log.photos.notice("""
            WhatsApp folder read in \(Int(Date().timeIntervalSince(started))) s: \(report.files) files, \(report.items.count) items, \
            \(report.chats.count) chats (\(report.leftOutChats) left out), \(report.hashed) files hashed; \
            skipped: \(skipped.noLocalFile) without a file, \(skipped.sticker) stickers, \
            \(skipped.otherType) of another type, \(skipped.outsideFolder) outside, \(skipped.unreadable) unreadable
            """)
            return (WhatsAppFolderStatus(report: report), report)
        } catch is CancellationError {
            return (.unreadable, nil)
        } catch {
            let kind = (error as? WhatsAppReadError).map { "\($0)" } ?? "other"
            Log.photos.error("WhatsApp folder not read: \(kind, privacy: .public)")
            return (WhatsAppFolderStatus(error: error), nil)
        }
    }
}
