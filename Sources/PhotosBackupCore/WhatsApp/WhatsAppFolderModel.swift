import Foundation
import Observation

/// Where the folder model says what it did: the app's log. Counts and the kind
/// of a failure only, never a path or a chat.
public struct WhatsAppLog: Sendable {
    let note: @Sendable (String) -> Void
    let failure: @Sendable (String) -> Void

    public init(note: @escaping @Sendable (String) -> Void = { _ in }, failure: @escaping @Sendable (String) -> Void = { _ in }) {
        self.note = note
        self.failure = failure
    }
}

/// The WhatsApp folder picked in Settings: kept as a bookmark, read off the
/// main thread, with the chats the person turned on. A backup reads it again
/// as it starts.
@MainActor
@Observable
public final class WhatsAppFolderModel {
    public private(set) var hasFolder: Bool
    public private(set) var status: WhatsAppFolderStatus?
    /// The last good read. Chat names live here and nowhere else.
    public private(set) var source = WhatsAppSource(chats: [], items: [])
    public private(set) var leftOutChats = 0
    private var choices: WhatsAppChoices
    public var state: WhatsAppState { choices.state }
    /// The saved choices are there and cannot be read.
    public var choicesUnreadable: Bool { choices.isUnreadable }
    /// The chats that are on, as albums (WhatsAppSource.albums).
    public private(set) var albums: [AlbumSnapshot] = []
    /// A backup in the background could not read the folder.
    public private(set) var waitingForApp = false
    /// The folder of the last good read, whose access a run holds.
    @ObservationIgnored public private(set) var folder: URL?
    /// Called when `albums` changed, and when there is something a run has
    /// not taken: a chat turned on, or one owed that can be read again.
    @ObservationIgnored public var albumsChanged: () -> Void = {}
    @ObservationIgnored public var hasNewWork: () -> Void = {}
    @ObservationIgnored private let log: WhatsAppLog
    @ObservationIgnored private let temporaryDirectory: URL
    /// Tests hold a read here: before it starts, and before its result is used.
    @ObservationIgnored var willScan: @Sendable () -> Void = {}
    @ObservationIgnored var didScan: @Sendable () -> Void = {}
    /// Both nil in fixture mode, which reads and writes nothing of the person's.
    @ObservationIgnored private let bookmark: WhatsAppFolderBookmark?
    @ObservationIgnored private let hashes: WhatsAppHashStore
    /// What a read asks before it opens a file.
    @ObservationIgnored private let switches: WhatsAppSwitches
    /// The read going now, and how many have been started or called off: a
    /// finished read that is no longer the latest is dropped.
    @ObservationIgnored private var scanning: Task<(WhatsAppFolderStatus, WhatsAppScanReport?), Never>?
    @ObservationIgnored private var reads = 0
    /// Reads that have not returned (number to folder path), and those of them
    /// a run gave up on: a called-off read can stay in the system (a permission
    /// question nobody answers), and a second one would stick the same way.
    @ObservationIgnored private var out: [Int: String] = [:]
    @ObservationIgnored private var overdue: Set<Int> = []
    @ObservationIgnored private var lastGoodRead: Date?
    @ObservationIgnored private var restored = false
    /// The status line from before the read going now, for one called off.
    @ObservationIgnored private var statusBeforeRead: WhatsAppFolderStatus?

    public init(bookmark: WhatsAppFolderBookmark?, directory: URL?,
                temporaryDirectory: URL = FileManager.default.temporaryDirectory, log: WhatsAppLog = WhatsAppLog()) {
        self.bookmark = bookmark
        self.log = log
        self.temporaryDirectory = temporaryDirectory
        let saved = WhatsAppChoices(store: directory.map { WhatsAppStore(url: $0.appendingPathComponent("whatsapp.json")) })
        choices = saved
        switches = WhatsAppSwitches(saved.state)
        hashes = WhatsAppHashStore(url: directory?.appendingPathComponent("whatsapp-hashes.json"))
        hasFolder = bookmark?.isSet ?? false
        // A copy of the database a killed app left behind.
        if directory != nil { WhatsAppMediaReader.sweep(in: temporaryDirectory) }
        if choices.isUnreadable { log.failure("The WhatsApp choices could not be read, so they are left as they are") }
    }

    public var chats: [WhatsAppChat] { source.chats }
    public var chatsOn: Int { chats.count { state.isOn($0.key) } }
    /// Whether a backup has anything to look for in the folder.
    public var isWanted: Bool { hasFolder && state.isWanted }

    /// The remembered folder, read once a launch without asking for it again,
    /// and again while a backup is owed what it could not read.
    public func restore() {
        guard !restored || waitingForApp || state.owesARun, scanning == nil, let bookmark else { return }
        restored = true
        do {
            guard let folder = try bookmark.resolve() else { return }
            // One merely called off is returning; only a stuck one is left.
            guard !isStuck(folder) else {
                restored = false
                return
            }
            let reading = read(folder, picked: false)
            Task {
                await reading.value
                // The app was opened after a background backup left WhatsApp
                // out. Only here: a run's own read is that backup.
                if state.owesARun, isFresh { hasNewWork() }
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
    public func prepareForRun(background: Bool) async -> Bool {
        guard isWanted, let bookmark else { return false }
        var mine: Int?
        while true {
            // A pick or a switch may replace this run's read with its own.
            await settle()
            if Task.isCancelled {
                // Stopped: nobody else wants this run's own read.
                if reads == mine, scanning != nil { cancelRead() }
                return false
            }
            // Forgotten or every chat turned off meanwhile.
            if !isWanted { return false }
            // The one going now was given up on by an earlier run.
            if scanning != nil, overdue.contains(reads) { break }
            // This run's own read failed. One that worked and is not enough
            // had a chat turned on during it, and is made again.
            if isReady || (reads == mine && !isFresh) { break }
            do {
                guard let folder = try bookmark.resolve() else { break }
                // Called off and not back: no second read beside it, and one
                // a run has given up on is not waited for again.
                let stillOut = self.reads(of: folder)
                if !stillOut.isEmpty {
                    if !overdue.isDisjoint(with: stillOut) { break }
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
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
        return true
    }

    private var isFresh: Bool { lastGoodRead.map { -$0.timeIntervalSinceNow < 30 } ?? false }
    /// Whether a run can take the chats that are on without another read.
    public var isReady: Bool { isFresh && source.covers(state.chatsOn) }

    /// Waits for the read going now. Polled, so that stopping the run returns
    /// at once, which awaiting the read's task would not.
    private func settle() async {
        while scanning != nil, !overdue.contains(reads), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
    }

    private func cancelRead() {
        scanning?.cancel()
        scanning = nil
        reads += 1
        status = statusBeforeRead
        // Nothing was ever read, as when a refresh task launched the app and
        // ran out of time: opening the app has to try again.
        if folder == nil { restored = false }
    }

    /// A run has the chats in hand, so nothing is owed any more. A read alone
    /// does not settle it: a run may still not start.
    public func taken() {
        if state.owed == true { change { $0.owed = nil } }
    }

    /// A run in the background could not read the folder or one of its files.
    public func wait() {
        waitingForApp = true
        lastGoodRead = nil
        change { $0.owed = true }
    }

    /// A read a run gave up on has not come back yet.
    public var isOverdue: Bool { !overdue.isEmpty }

    /// A run waited long enough for the read going now (the Mac's time limit).
    /// Until it comes back, no run waits for it or starts one beside it.
    public func giveUp() {
        overdue = Set(out.keys)
    }

    /// The reads of `folder` that have not returned.
    private func reads(of folder: URL) -> Set<Int> {
        Set(out.filter { $0.value == folder.path }.keys)
    }

    /// A run gave up on a read of `folder` that is still out.
    private func isStuck(_ folder: URL) -> Bool { !overdue.isDisjoint(with: reads(of: folder)) }

    @discardableResult
    public func choose(_ folder: URL) -> Task<Void, Never> {
        restored = true
        // The person's own pick is read whatever is still out.
        return read(folder, picked: true)
    }

    public func pickFailed() {
        status = .unreadable
    }

    /// Lets the folder go, with its chats, switches and hashes: a folder picked later
    /// starts with everything off.
    public func forget() {
        cancelRead()
        status = nil
        bookmark?.forget()
        choices.forget()
        switches.update(choices.state)
        hashes.remove()
        hasFolder = false
        waitingForApp = false
        lastGoodRead = nil
        folder = nil
        source = WhatsAppSource(chats: [], items: [])
        leftOutChats = 0
        makeAlbums()
    }

    public func set(_ keys: [String], on: Bool) {
        change { $0.set(keys, on: on) }
        makeAlbums()
        guard on else { return }
        // Its files have not been opened: read before a run can take it. A read
        // going now may be a pick, so it is left to finish; a run reads again.
        if scanning == nil, !source.covers(state.chatsOn), let folder = (try? bookmark?.resolve()) ?? folder,
           !isStuck(folder) {
            read(folder, picked: false)
        }
        hasNewWork()
    }

    public func turnAllOff() {
        change { $0.turnAllOff() }
        makeAlbums()
    }

    public func includeNewChats(_ include: Bool) {
        change { $0.includeNewChats = include }
    }

    private func makeAlbums() {
        let made = source.albums(on: state.chatsOn)
        guard made != albums else { return }
        albums = made
        albumsChanged()
    }

    private func change(_ body: (inout WhatsAppState) -> Void) {
        do {
            try choices.change(body)
        } catch {
            log.failure("The WhatsApp choices could not be saved")
        }
        switches.update(choices.state)
    }

    /// A pick replaces the saved folder only once it has been read: a wrong or
    /// unreadable one shows its line and leaves the saved folder alone.
    @discardableResult
    private func read(_ folder: URL, picked: Bool) -> Task<Void, Never> {
        scanning?.cancel()
        reads += 1
        let number = reads
        if status != .reading { statusBeforeRead = status }
        status = .reading
        // Held until the bookmark is made, which needs it.
        let accessing = folder.startAccessingSecurityScopedResource()
        let switches = switches, hashes = hashes, session = hashes.session()
        let log = log, temporaryDirectory = temporaryDirectory
        let willScan = willScan, didScan = didScan
        let scan = Task.detached(priority: .userInitiated) {
            willScan()
            defer { didScan() }
            return Self.scan(folder, switches: switches, hashes: hashes, session: session, temporaryDirectory: temporaryDirectory, log: log)
        }
        scanning = scan
        out[number] = folder.path
        return Task {
            defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
            let (result, report) = await scan.value
            out[number] = nil
            overdue.remove(number)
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
            // A chat turned on during this read was out of its reach.
            if isWanted, !source.covers(state.chatsOn) { self.read(folder, picked: false) }
        }
    }

    /// Logs counts and the kind of a failure, never a path or a chat.
    private nonisolated static func scan(_ folder: URL, switches: WhatsAppSwitches, hashes: WhatsAppHashStore, session: Int,
                                         temporaryDirectory: URL, log: WhatsAppLog) -> (WhatsAppFolderStatus, WhatsAppScanReport?) {
        let started = Date()
        do {
            let report = try WhatsAppMediaReader(picked: folder, temporaryDirectory: temporaryDirectory, known: hashes.known(),
                                                 wants: { switches.wants($0) },
                                                 checkpoint: { hashes.merge($0, session: session) }).scan()
            if WhatsAppFolderStatus(report: report).mayBeKept { hashes.replace(report.known, session: session) }
            let skipped = report.skipped
            log.note("""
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
            log.failure("WhatsApp folder not read: \(kind)")
            return (WhatsAppFolderStatus(error: error), nil)
        }
    }
}
