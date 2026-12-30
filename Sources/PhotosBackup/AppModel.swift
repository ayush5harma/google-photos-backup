import Foundation
import AppKit
import Observation
import Photos
import PhotosBackupCore

struct BackupSettings: Codable, Equatable {
    var quality: UploadQuality = .original
    /// How many uploads gpmc runs at once when `threadsAutomatic` is off:
    /// used from the first request, fewer only when Google pushes back.
    var threads = 2
    /// The engine finds how many uploads at once the link takes, up to the
    /// bridge's 32, and uses fewer when Google pushes back (UploadParallelism).
    var threadsAutomatic = true
    /// Assets exported and handed to gpmc per bridge run; also how much
    /// staging space a run needs at once.
    var batchSize = 20
    var mirrorAlbums = true
    var automatic = true
    /// "When": how often automatic backups run.
    var schedule = BackupSchedule.throughTheDay
    /// Messages is a distinct library that may contain other people's media.
    /// It stays opt-in even when automatic Photos backups are enabled.
    var messagesMedia = false
    /// The attachment ROWID reached by the last bounded Messages scan.
    var messagesCursor = 0
    /// Conversations whose photos and videos go into an album each, by chat
    /// key (a hash of the chat's identifier, never the identifier). None by
    /// default: each is the owner's choice, whatever `messagesMedia` says.
    var messagesChats: [String] = []
    /// "Archive after adding to the album": on by default, as for WhatsApp
    /// chats; turning it off unarchives nothing.
    var messagesChatsArchive = true
    /// Whether anything of Messages goes to Google Photos: all its media, or
    /// the conversations chosen.
    var backsUpMessages: Bool { messagesMedia || !messagesChats.isEmpty }

    // General
    var showInDock = true
    var menuBarShowsProgress = true
    var notifyWhenFinished = true
    var notifyAboutProblems = true
    /// False only for a fresh install; settings saved before onboarding
    /// existed decode as true, so people already set up never see it.
    var onboardingCompleted = false

    // When to hold uploads. A Mac on a phone's hotspot or in Low Data Mode
    // is the Mac's version of the iOS app's "Wi-Fi only".
    var pauseOnExpensiveNetwork = true
    var pauseInLowDataMode = true
    var pauseOnBattery = false
    var pauseInLowPowerMode = true

    /// Upload the edited version again when a photo is edited after its
    /// backup, as the iOS app does.
    var reuploadEdits = true

    // Messages archive: a readable copy of every conversation, written to a
    // folder on this Mac. Opt-in for the same reason as Messages media.
    var messagesArchive = false
    /// nil means the default, ~/Documents/Messages Archive.
    var archiveFolder: String?
    var archiveAutomatically = true
    var archiveAttachments = true
    var archiveContactNames = true
    /// Dated copies of chat.db kept beside the readable archive; 0 keeps none.
    var archiveSnapshotsToKeep = 7

    /// The account Replicate brings the others in line with (an account id);
    /// nil until chosen, then the first account. Older settings lack the key.
    var replicateReference: String?
    /// Accounts whose "Replicate to this account" switch is off, by id: on by
    /// default, kept per account whichever account is the reference.
    var replicateTargetsOff: [String] = []

    init() {}

    private enum CodingKeys: String, CodingKey {
        case quality, threads, threadsAutomatic, batchSize, mirrorAlbums, automatic, schedule, messagesMedia, messagesCursor
        case messagesChats, messagesChatsArchive
        case showInDock, menuBarShowsProgress, notifyWhenFinished, notifyAboutProblems, onboardingCompleted
        case pauseOnExpensiveNetwork, pauseInLowDataMode, pauseOnBattery, pauseInLowPowerMode
        case reuploadEdits
        case messagesArchive, archiveFolder, archiveAutomatically, archiveAttachments, archiveContactNames, archiveSnapshotsToKeep
        case replicateReference, replicateTargetsOff
    }

    init(from decoder: Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) throws -> T {
            try values.decodeIfPresent(T.self, forKey: key) ?? fallback
        }
        quality = try value(.quality, quality)
        threads = Self.threadRange.clamp(try value(.threads, threads))
        // Settings saved before this key existed: 2 was the default (stored
        // for everyone who never touched it) and becomes Automatic; a number
        // someone chose stays theirs.
        threadsAutomatic = try value(.threadsAutomatic, threads == 2)
        batchSize = Self.batchRange.clamp(try value(.batchSize, batchSize))
        mirrorAlbums = try value(.mirrorAlbums, mirrorAlbums)
        automatic = try value(.automatic, automatic)
        schedule = try value(.schedule, schedule)
        messagesMedia = try value(.messagesMedia, messagesMedia)
        messagesCursor = max(0, try value(.messagesCursor, messagesCursor))
        messagesChats = try value(.messagesChats, messagesChats)
        messagesChatsArchive = try value(.messagesChatsArchive, messagesChatsArchive)
        showInDock = try value(.showInDock, showInDock)
        menuBarShowsProgress = try value(.menuBarShowsProgress, menuBarShowsProgress)
        notifyWhenFinished = try value(.notifyWhenFinished, notifyWhenFinished)
        notifyAboutProblems = try value(.notifyAboutProblems, notifyAboutProblems)
        onboardingCompleted = try value(.onboardingCompleted, true)
        pauseOnExpensiveNetwork = try value(.pauseOnExpensiveNetwork, pauseOnExpensiveNetwork)
        pauseInLowDataMode = try value(.pauseInLowDataMode, pauseInLowDataMode)
        pauseOnBattery = try value(.pauseOnBattery, pauseOnBattery)
        pauseInLowPowerMode = try value(.pauseInLowPowerMode, pauseInLowPowerMode)
        reuploadEdits = try value(.reuploadEdits, reuploadEdits)
        messagesArchive = try value(.messagesArchive, messagesArchive)
        archiveFolder = try values.decodeIfPresent(String.self, forKey: .archiveFolder)
        archiveAutomatically = try value(.archiveAutomatically, archiveAutomatically)
        archiveAttachments = try value(.archiveAttachments, archiveAttachments)
        archiveContactNames = try value(.archiveContactNames, archiveContactNames)
        archiveSnapshotsToKeep = Self.snapshotRange.clamp(try value(.archiveSnapshotsToKeep, archiveSnapshotsToKeep))
        replicateReference = try values.decodeIfPresent(String.self, forKey: .replicateReference)
        replicateTargetsOff = try values.decodeIfPresent([String].self, forKey: .replicateTargetsOff) ?? []
    }

    /// The most uploads a run may have going at once; with Automatic off, also
    /// the number it starts with.
    var parallelUploadCap: Int { threadsAutomatic ? UploadParallelism.automaticCap : threads }

    /// The bridge accepts 1-32 threads; a batch smaller than the number
    /// uploads at most its own size at once. One bridge serves a whole run, so a
    /// small batch no longer pays its start-up, but under 5 the parallel
    /// uploads still sit idle at each batch's end; over 100 stages too much
    /// at once.
    static let threadRange = 1...UploadParallelism.automaticCap
    static let batchRange = 5...100
    static let snapshotRange = 0...30

    private static let key = "settings"

    static func load() -> BackupSettings {
        guard let data = AppEnvironment.defaults.data(forKey: key),
              let settings = try? JSONDecoder().decode(BackupSettings.self, from: data) else { return BackupSettings() }
        return settings
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { AppEnvironment.defaults.set(data, forKey: Self.key) }
    }
}

extension ClosedRange where Bound == Int {
    func clamp(_ value: Int) -> Int { Swift.min(Swift.max(value, lowerBound), upperBound) }
}

struct AppPaths {
    let support: URL
    let state: URL
    let logs: URL
    let staging: URL

    var bridgeLog: URL { logs.appendingPathComponent("bridge.log") }
    /// The last runs (RunRecord JSON array).
    var history: URL { support.appendingPathComponent("history.json") }
    /// The event timeline (EventRecord JSON array).
    var events: URL { support.appendingPathComponent("events.json") }
    /// What the Messages archive last wrote, mirrored from its manifest.
    var archiveOverview: URL { support.appendingPathComponent("messages-archive.json") }

    static let standard: AppPaths = {
        let support = AppEnvironment.supportDirectory
        return AppPaths(support: support,
                        state: support.appendingPathComponent("state.json"),
                        logs: support.appendingPathComponent("Logs", isDirectory: true),
                        staging: AppEnvironment.cachesDirectory.appendingPathComponent("Staging", isDirectory: true))
    }()
}

/// The conversations that are on, readable from the thread a library read
/// runs on.
final class MessagesChoice: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: Set<String> = []

    func set(_ keys: Set<String>) { lock.withLock { self.keys = keys } }
    func contains(_ key: String) -> Bool { lock.withLock { keys.contains(key) } }
}

enum MessagesChatListState: Equatable {
    case idle, loading, loaded
    case failed(String)
}

enum MessagesStatus: Equatable {
    case off
    case idle
    case scanning
    case ready(found: Int, skipped: Int, partial: Bool)
    case failed(String)

    var menuTitle: String {
        switch self {
        case .off: "Messages media: off"
        case .idle: "Messages media: ready to scan"
        case .scanning: "Messages media: scanning…"
        case let .ready(found, skipped, partial):
            "Messages media: \(found) ready\(partial ? ", more remain" : "")\(skipped > 0 ? ", \(skipped) unavailable" : "")"
        case let .failed(reason): "Messages media: \(reason)"
        }
    }
}

enum AccountStatus: Equatable {
    case missing
    case checking
    case connected(email: String?)
    case failed(String)
}

/// An attempt to connect an account, by signing in or by pasting.
enum ConnectState: Equatable {
    case idle
    case signingIn
    case connecting
    case failed(String)
}

/// What Google said about a credential before the app keeps it.
private enum Verification {
    case accepted(email: String?)
    /// Google answered no; the credential is useless.
    case refused(String)
    /// No definite answer (network, a missing runtime); keeping the
    /// credential costs nothing and a fresh sign-in is single-use.
    case unconfirmed(String)

    var email: String? {
        if case let .accepted(email) = self { email } else { nil }
    }
}

/// The one object the views read: library, persisted state, settings, the
/// account, and the engine that does the backing up.
@MainActor
@Observable
final class AppModel {
    let library = PhotoLibrary()
    /// Check for Updates and Update and Relaunch (AppUpdater.swift).
    let updates = AppUpdateModel()
    let paths = AppPaths.standard
    /// accounts.json and each account's record file.
    @ObservationIgnored private let accountsStore: AccountsStore
    @ObservationIgnored private let keychain = Keychain.app
    /// Every account's record. The active account's lives in `state` while
    /// it is active and is handed back here when another account becomes so.
    @ObservationIgnored private var accountLibrary: AccountLibrary
    /// Signed-in accounts in run order; the first is the primary.
    private(set) var accounts: [BackupAccount] = [] {
        // The agent exists only while an automatic run could send something.
        didSet { syncScheduleAgent() }
    }
    /// "Back up to": which accounts a backup that names none goes to.
    private(set) var accountsChoice: AccountsChoice = .all {
        didSet { syncScheduleAgent() }
    }
    /// Whose record `state` is and whose credential `authData` is: the
    /// account a run is going to, else the primary. It changes only while
    /// the engine is idle, so whatever a run confirms lands in its account.
    private(set) var activeAccountID: String?
    private(set) var accountStatuses: [String: AccountStatus] = [:]
    /// Accounts with a credential in the keychain, cached so that drawing a
    /// view never queries the keychain (which can prompt after a re-sign).
    private(set) var credentialAccounts: Set<String> = [] {
        didSet { syncScheduleAgent() }
    }
    /// The account the legacy keychain item belongs to when moving it
    /// failed this launch: it is read where it is until the next launch.
    @ObservationIgnored private var unmovedLegacyCredential: String?
    @ObservationIgnored private var accountSummaries: [String: (selection: Set<String>, primary: Bool, summary: BackupSummary)] = [:]
    /// Picks made while a pass was on another account (see backUp(picked:)).
    @ObservationIgnored private var heldPicks: (ids: [String], files: [String: URL]) = ([], [:])
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    /// Aimed at the time a timed "When" waits for.
    @ObservationIgnored private(set) var scheduleTimer: Timer?
    @ObservationIgnored private var clockObservers: [NSObjectProtocol] = []
    /// Registers or removes the agent that opens the app for a due backup;
    /// nil until launch, so a half-loaded model never removes it.
    @ObservationIgnored var syncAgent: ((_ wanted: Bool) -> Void)?
    @ObservationIgnored private var messagesScanGeneration = 0

    private(set) var albums: [LibraryAlbum] = [] {
        didSet {
            summaryCache = nil
            accountSummaries = [:]
            heldCache = nil
        }
    }
    private(set) var albumsLoaded = false
    /// User albums with nothing to list (PhotoLibrary.Listing.unlisted):
    /// read only by the re-baseline, never shown.
    @ObservationIgnored private(set) var unlistedAlbums: [AlbumSnapshot] = []
    private(set) var photosStatus: PHAuthorizationStatus {
        didSet { syncScheduleAgent() }
    }
    var state: BackupState {
        didSet {
            summaryCache = nil
            heldCache = nil
        }
    }
    /// heldAlbumAdds, kept like the summary; keyed by what else it reads.
    @ObservationIgnored private var heldCache: (key: [String], notices: [HeldAlbumNotice])?
    /// The summary walks every selected asset; the menu bar label and the
    /// panel read it many times per progress tick, so it is kept until the
    /// albums or the state change.
    @ObservationIgnored private var summaryCache: BackupSummary?
    /// What loading the records found (a record set aside, the accounts list
    /// restored or rebuilt), kept for the whole launch. It lived in the save
    /// error, and the first successful save cleared it (PR #53 review).
    private var launchNotice: String?
    /// The last failed write of a record or the accounts list; a successful
    /// write clears it.
    private var saveFailure: String?
    var stateError: String? {
        let messages = [saveFailure, launchNotice].compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: " ")
    }
    var settings: BackupSettings {
        didSet {
            settings.save()
            // Whoever changes it (a Settings switch, the guide, a link), the
            // Dock follows; the switches also bring their window back to front.
            if settings.showInDock != oldValue.showInDock {
                applyDockVisibility()
            }
            scheduleSettingsChanged(from: oldValue)
        }
    }
    private(set) var connectState: ConnectState = .idle
    var showingSignIn = false
    private(set) var runtimeDescription = "Checking..."
    private(set) var messagesStatus: MessagesStatus = .off
    /// The conversations last read, for the Conversations list. Their names
    /// live here only: never in settings, the record or the timeline.
    private(set) var messagesChatList: [MessagesChat] = []
    private(set) var messagesChatListState: MessagesChatListState = .idle
    /// Where Messages keeps its library: the user's home, or a made-up one
    /// in a test.
    @ObservationIgnored var messagesHome = UserHome.directory
    /// Asks for Contacts, so the list and the albums carry names in place
    /// of numbers, and reads the list again with them.
    func nameMessagesChats() async {
        _ = await ContactsDirectory.requestAccess()
        await loadMessagesChats()
    }

    /// Who the conversations are with: Contacts, when access was given.
    @ObservationIgnored var messagesContactNames: @MainActor () async -> HandleNames = { await ContactsDirectory.names() }
    /// Content hashes of the conversations' files already read, so the next
    /// scan opens only what is new (a 14 GB conversation took minutes to
    /// hash, measured 2026-12-30).
    @ObservationIgnored private lazy var messagesHashes =
        WhatsAppHashStore(url: paths.support.appendingPathComponent("messages-chat-hashes.json"))
    /// The conversations that are on, as the thread reading the library may
    /// ask at any file.
    @ObservationIgnored private let messagesChoice = MessagesChoice()
    /// The read of the chosen conversations a scan is waiting for.
    @ObservationIgnored private var messagesRead: Task<Result<MessagesChatReport, any Error>, Never>?
    @ObservationIgnored lazy var engine = BackupEngine(model: self)
    /// Takes each backup through the accounts one after another.
    @ObservationIgnored lazy var runner = AccountRunner(model: self)
    @ObservationIgnored lazy var iCloud = ICloudSource(model: self)
    /// USB/Wi-Fi camera imports are separate from the Mac Photos library.
    @ObservationIgnored lazy var connectedDevice = ConnectedDeviceSource()
    /// The readable Messages archive (conversations, attachments, chat.db copies).
    @ObservationIgnored lazy var archive = MessagesArchiveController(model: self)
    /// Brings the other accounts in line with a reference account.
    @ObservationIgnored lazy var replicate = ReplicateController(host: self, store: ReplicateStore(supportDirectory: paths.support),
                                                                 bridge: ProcessReplicateBridge(workDirectory: paths.logs, log: paths.bridgeLog))
    /// Network and power, for the "pause on..." settings.
    let conditions = ConditionsMonitor()
    /// Run history, the event timeline, storage and the diagnostic report.
    @ObservationIgnored lazy var diagnostics = Diagnostics(paths: paths)
    @ObservationIgnored let notifier = Notifier()
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?

    init() {
        #if DEBUG
        E2EHooks.refuseUnsandboxedCopy()
        #endif
        let paths = AppPaths.standard
        let store = AccountsStore(directory: paths.support)
        accountsStore = store
        settings = BackupSettings.load()
        photosStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        // The single credential from before accounts, filed under its
        // account. Unreadable records are set aside by the store; starting
        // such an account empty costs gpmc hash checks, never duplicate
        // uploads.
        let keychain = Keychain.app
        let legacy = keychain.load(account: AccountLibrary.legacyKeychainAccount)
        let loaded = store.load(legacyCredential: (legacy != nil, legacy.flatMap(GoogleSignIn.email(inCredential:))))
        accountLibrary = loaded.library
        var problems: [String] = []
        if !loaded.reassigned.isEmpty {
            problems.append("The backup record of \(loaded.reassigned.joined(separator: ", ")) held another account's history, "
                + "written by an older version of the app; it was kept for that account, and this one starts a record of its own.")
        }
        let records = loaded.unreadable.keys.filter { $0 != AccountsStore.indexFile && $0 != AccountsStore.indexCopyFile }
        if !records.isEmpty {
            let names = records.sorted().joined(separator: ", ")
            problems.append("Backup history could not be read (\(names)); it was set aside with an .unreadable ending and those accounts start fresh.")
        }
        if loaded.indexRestored {
            problems.append("The accounts list could not be read, so the copy kept beside it was used; nothing about the accounts was lost.")
        }
        var indexChanged = loaded.indexChanged
        if let target = loaded.legacyCredentialAccount, target != AccountLibrary.legacyKeychainAccount {
            do {
                try keychain.move(from: AccountLibrary.legacyKeychainAccount, to: target)
            } catch {
                unmovedLegacyCredential = target
            }
        }
        let (indexLost, chooseAgain) = Self.adoptStrayCredentials(keychain: keychain, store: store, loaded: loaded,
                                                                  into: &accountLibrary)
        if chooseAgain {
            problems.append("The accounts list could not be read and was rebuilt. Nothing says which accounts backups went to, "
                + "so none is backed up until you choose them again in Settings > Account, where each first shows its storage check.")
        } else if indexLost {
            let only = accountLibrary.included.first?.title
            problems.append("The accounts list could not be read and was rebuilt: backups go only to \(only ?? "no account") "
                + "until you include others in Settings > Account, where each first shows its storage check.")
        }
        launchNotice = problems.isEmpty ? nil : problems.joined(separator: " ")
        indexChanged = indexChanged || indexLost || accountLibrary.index != loaded.library.index
        state = BackupState()
        // A crash mid-batch leaves exported copies behind, and picked hidden
        // photos copied out of the picker by an earlier launch.
        try? FileManager.default.removeItem(at: paths.staging)
        try? FileManager.default.removeItem(at: PickedFile.root)
        refreshCredentials()
        publishAccounts()
        activeAccountID = accountLibrary.primary?.id
        state = currentRecord()
        if indexChanged { saveIndex() }
        for account in accounts where credentialAccounts.contains(account.id) {
            accountStatuses[account.id] = .connected(email: account.email)
        }
        // 2026-10-15: Version 0.1.0 saved settings only after a change. An
        // existing account or backup state without that blob is an upgrade,
        // so the welcome guide must not stop its automatic runs.
        if AppEnvironment.defaults.data(forKey: "settings") == nil,
           hasAuthData || !state.uploaded.isEmpty || !state.selectedAlbumIDs.isEmpty {
            settings.onboardingCompleted = true
        }
        // In the timeline and the diagnostic report too, not only on screen
        // for this launch.
        for problem in problems { log(.account, problem, problem: true) }
    }

    /// A credential in the keychain that accounts.json does not show signed
    /// in (the index was lost, or written before the keychain was): the
    /// credential says whose it is, and that account is signed in again with
    /// its record, if one is on disk. When the index was lost, the account
    /// state.json belongs to is included only if no other account has a
    /// credential; otherwise none is (`adoptingStrays`).
    /// - Returns: whether the index was lost, and whether the backup targets
    ///   have to be chosen again.
    private static func adoptStrayCredentials(keychain: Keychain, store: AccountsStore, loaded: AccountsStore.Loaded,
                                              into library: inout AccountLibrary) -> (lost: Bool, chooseAgain: Bool) {
        // Attributes only: whether items exist decides "lost", and who holds
        // a credential, even for one whose secret cannot be read this launch.
        let items = keychain.accounts()
        let credentials = Set(items.map { $0 == AccountLibrary.legacyKeychainAccount ? loaded.legacyCredentialAccount ?? $0 : $0 })
        let strays = items.filter { $0 != AccountLibrary.legacyKeychainAccount && library.account($0)?.removed != false }
        let indexLost = loaded.indexWasLost(keychainHasAccountItems: !strays.isEmpty)
        let emails: [String] = strays.compactMap { id in
            guard let credential = keychain.load(account: id) else { return nil }
            let email = GoogleSignIn.email(inCredential: credential) ?? library.account(id)?.email ?? (id.contains("@") ? id : nil)
            guard let email, GoogleSignIn.normalizedEmail(email) == id else { return nil }
            return email
        }
        let chooseAgain = library.adoptingStrays(emails, indexLost: indexLost, credentials: credentials,
                                                 stored: { store.readState($0) })
        return (indexLost, chooseAgain)
    }

    /// The active account's credential: the one a run started now would use.
    var authData: String? { activeAccountID.flatMap(credential(for:)) }

    /// The primary account's credential, for what only one account takes
    /// (iCloud), whichever account a run is on.
    var primaryAuthData: String? { primaryAccount.flatMap { credential(for: $0.id) } }

    func credential(for id: String) -> String? {
        if let value = keychain.load(account: id) { return value }
        return id == unmovedLegacyCredential ? keychain.load(account: AccountLibrary.legacyKeychainAccount) : nil
    }

    /// The first signed-in account. It also takes what only one account
    /// can: Messages media, picked photos, device imports and iCloud.
    var primaryAccount: BackupAccount? { accounts.first }

    /// Whether any signed-in account has its credential.
    var hasAuthData: Bool { accounts.contains { credentialAccounts.contains($0.id) } }

    /// The primary account's status: what the menu bar and the window report.
    var account: AccountStatus { primaryAccount.map { status(of: $0.id) } ?? .missing }

    func status(of id: String) -> AccountStatus {
        accountStatuses[id] ?? (credentialAccounts.contains(id) ? .connected(email: accountLibrary.account(id)?.email) : .missing)
    }

    /// Accounts the next run goes to, in order: signed in, with a credential,
    /// and (for an added account) with its storage check confirmed.
    var runnableAccounts: [BackupAccount] {
        accounts.filter { $0.storageChecked && credentialAccounts.contains($0.id) }
    }

    /// An account's own backup record, the active one's included.
    func record(of id: String) -> BackupState? {
        id == activeAccountID ? state : accountLibrary.state(for: id)
    }

    /// The selection against one account's record: "backed up" per account.
    /// Hidden photos count for the primary only: no other account is sent one.
    func summary(of id: String) -> BackupSummary {
        if id == activeAccountID { return summary }
        let albums = albums, selection = state.selectedAlbumIDs, primary = id == primaryAccount?.id
        if let cached = accountSummaries[id], cached.selection == selection, cached.primary == primary { return cached.summary }
        var record = accountLibrary.state(for: id) ?? BackupState()
        record.selectedAlbumIDs = selection
        let summary = BackupPlanner.summary(albums: albums.map(\.snapshot), state: record, includingHidden: primary)
        accountSummaries[id] = (selection, primary, summary)
        return summary
    }

    // MARK: - Which accounts backups go to

    /// Whether a backup that names no account goes to this one.
    func isIncluded(_ id: String) -> Bool {
        accounts.first { $0.id == id }.map { AccountLibrary.includes(accountsChoice, $0) } ?? false
    }

    /// Signed-in accounts the choice includes, ready or not.
    var includedAccounts: [BackupAccount] { accounts.filter { AccountLibrary.includes(accountsChoice, $0) } }

    /// Where Back Up Now, an automatic run and photosbackup://backup go, in
    /// order: included, with a credential and past the storage check.
    var targetAccounts: [BackupAccount] { runnableAccounts.filter { AccountLibrary.includes(accountsChoice, $0) } }

    /// Accounts are signed in, and the choice leaves every one of them out.
    var noAccountIncluded: Bool { !accounts.isEmpty && includedAccounts.isEmpty }

    /// "Back up to" and the "Include in backups" ticks are shown with
    /// several accounts, and with one that is left out (the others were
    /// removed), so that it can be ticked again.
    var showsAccountChoice: Bool { accounts.count > 1 || includedAccounts.count < accounts.count }

    /// "Back up to: All accounts / Only the accounts I choose".
    func chooseAccounts(_ choice: AccountsChoice) {
        guard choice != accountsChoice else { return }
        syncActiveRecord()
        accountLibrary.choose(choice)
        saveIndex()
        publishAccounts()
        log(.account, choice == .all ? "Backups go to all accounts" : "Backups go only to the accounts chosen in Settings")
    }

    /// An account's "Include in backups". Never touches its record or
    /// credential; a one-off backup can still go to an account left out.
    func setIncluded(_ id: String, _ included: Bool) {
        guard let account = accountLibrary.account(id), !account.removed, isIncluded(id) != included else { return }
        syncActiveRecord()
        accountLibrary.include(id, included)
        saveIndex()
        publishAccounts()
        log(.account, included ? "\(account.title) is included in backups" : "\(account.title) is left out of backups")
    }

    private func publishAccounts() {
        accounts = accountLibrary.accounts
        accountsChoice = accountLibrary.choice
    }

    /// Whether a run started by itself on the active account backs up the
    /// album selection. A pass says so per account for itself (a one-off
    /// names its account); otherwise an account the choice leaves out takes
    /// only what it alone takes: picks, Messages media and device imports,
    /// for the primary.
    var activeTakesSelection: Bool {
        guard let id = activeAccountID else { return true }
        return isIncluded(id)
    }

    /// The selection against every account a run goes to, summed: with
    /// several accounts the selection is backed up only once each holds it,
    /// so the status, the ring and the percentage count every copy, and an
    /// account left out counts for nothing. With one account it is `summary`.
    var overallSummary: BackupSummary {
        let targets = targetAccounts
        if targets.isEmpty {
            // Signed out or before sign-in: the active record, as with one
            // account. Otherwise no run goes anywhere photos-wise (nothing
            // included, or only accounts not ready), and an account left out
            // never counts.
            let shown = accounts.isEmpty || includedAccounts.contains { $0.id == activeAccountID }
            return shown ? summary : BackupSummary(backedUp: 0, pending: 0, selectedAlbums: summary.selectedAlbums)
        }
        if targets.count == 1, targets[0].id == activeAccountID { return summary }
        let each = targets.map { summary(of: $0.id) }
        return BackupSummary(backedUp: each.reduce(0) { $0 + $1.backedUp }, pending: each.reduce(0) { $0 + $1.pending },
                             selectedAlbums: summary.selectedAlbums)
    }

    /// The selection against one account a run goes to, for "Backed up":
    /// the active one when it is such an account, else the first. With the
    /// primary left out, its own count would describe an account no run
    /// goes to.
    var leadingSummary: BackupSummary {
        let targets = targetAccounts
        if targets.isEmpty || targets.contains(where: { $0.id == activeAccountID }) { return summary }
        return summary(of: targets[0].id)
    }

    /// With several accounts, what is left in words that do not count an
    /// item twice: "1,234 items to go to one account"; nil otherwise.
    var accountsPendingPhrase: String? {
        guard accounts.count > 1 else { return nil }
        let behind = targetAccounts.filter { summary(of: $0.id).pending > 0 }
        guard !behind.isEmpty else { return nil }
        let items = behind.reduce(0) { $0 + summary(of: $1.id).pending }
        return "\(items.formatted()) items to go to \(behind.count == 1 ? "one account" : "\(behind.count) accounts")"
    }

    /// What the selection asks of an added account's storage before its
    /// first run.
    func storageCheck(for id: String) -> StorageCheck {
        StorageCheck(items: summary(of: id).pending, averageItemBytes: StorageCheck.averageItemBytes(in: diagnostics.runs),
                     quality: settings.quality)
    }

    // MARK: - The active account

    /// Makes `id`'s record and credential the ones a run uses. Refused while
    /// the engine is running or paused: its results belong to the account
    /// it started with.
    @discardableResult
    func activate(_ id: String?) -> Bool {
        guard id != activeAccountID else { return true }
        guard !engine.isActive, engine.phase != .paused else { return false }
        syncActiveRecord()
        activeAccountID = id
        state = currentRecord()
        return true
    }

    /// Hands `state` back to the library, which then holds every record.
    private func syncActiveRecord() {
        accountLibrary.select(state.selectedAlbumIDs)
        if let id = activeAccountID, accountLibrary.account(id) != nil {
            accountLibrary.update(state, for: id)
            accountSummaries[id] = nil
        } else if accountLibrary.unclaimed != nil {
            accountLibrary.updateUnclaimed(state)
        }
    }

    /// The active account's record; with no account, the unclaimed record
    /// from before accounts or an empty one, with the selection either way.
    private func currentRecord() -> BackupState {
        if let id = activeAccountID, let record = accountLibrary.state(for: id) { return record }
        var record = accountLibrary.unclaimed ?? BackupState()
        record.selectedAlbumIDs = accountLibrary.selection
        return record
    }

    private func refreshCredentials() {
        var stored = Set(keychain.accounts())
        if let unmovedLegacyCredential, stored.contains(AccountLibrary.legacyKeychainAccount) { stored.insert(unmovedLegacyCredential) }
        credentialAccounts = stored
    }

    private func saveIndex() {
        do {
            try accountsStore.save(accountLibrary.index)
        } catch {
            saveFailure = "Could not save the accounts list: \(error.localizedDescription)"
        }
    }

    var summary: BackupSummary {
        // Read both first so a view that only ever hits the cache still
        // observes the changes that invalidate it.
        let albums = albums, state = state
        if let summaryCache { return summaryCache }
        let summary = BackupPlanner.summary(albums: albums.map(\.snapshot), state: state, includingHidden: isPrimaryActive)
        summaryCache = summary
        return summary
    }

    var visibleMessagesStatus: MessagesStatus { settings.backsUpMessages ? messagesStatus : .off }
    var isMessagesScanning: Bool { messagesStatus == .scanning }

    var selectedAlbums: [LibraryAlbum] { albums.filter { state.selectedAlbumIDs.contains($0.id) } }

    /// Guard C (2): photos held back from a Google album that already
    /// exists, per account and album, each waiting for "Add them" or
    /// "Skip". Empty while albums are not mirrored.
    var heldAlbumAdds: [HeldAlbumNotice] {
        let albums = albums, state = state, accounts = accounts, mirrored = settings.mirrorAlbums
        let key = accounts.map(\.id) + [mirrored ? "mirrored" : "unmirrored"]
        if let heldCache, heldCache.key == key { return heldCache.notices }
        let notices = BackupPlanner.heldAlbumNotices(albums: albums.map(\.snapshot), accounts: accounts,
                                                     selection: state.selectedAlbumIDs, mirrorAlbums: mirrored) { record(of: $0) }
        heldCache = (key, notices)
        return notices
    }

    /// "Add them": the held photos go into the album, starting now when
    /// nothing is running (a running pass picks them up at its next one).
    func addHeldPhotos(_ notice: HeldAlbumNotice) {
        changeRecord(of: notice.account) { $0.approveAlbumAdds(notice.held.albumID, assetIDs: notice.held.assetIDs) }
        log(.photos, "Adding the \(notice.count.formatted()) held photo\(notice.count == 1 ? "" : "s") to \"\(notice.held.title)\", as asked.")
        if !isBackingUp { backUpPhotosNow(to: .only(notice.account), trigger: .manual) }
    }

    /// "Skip": the held photos are recorded as known and never sent to the
    /// album; photos added to it later still go in.
    func skipHeldPhotos(_ notice: HeldAlbumNotice) {
        changeRecord(of: notice.account) { $0.skipAlbumAdds(notice.held.albumID, assetIDs: notice.held.assetIDs) }
        log(.photos, "Skipped the \(notice.count.formatted()) held photo\(notice.count == 1 ? "" : "s") for \"\(notice.held.title)\": "
            + "they stay out of its Google album.")
    }

    func progress(of album: LibraryAlbum) -> AlbumProgress {
        BackupPlanner.progress(of: album.snapshot, state: state, includingHidden: isPrimaryActive)
    }

    // MARK: - Lifecycle

    func launch() async {
        library.onChange = { [weak self] in self?.libraryChanged() }
        await checkRuntime()
        #if DEBUG
        // The screenshot bundle is UI-only: it must not observe a real Photos
        // library, account, timer, or Messages source from persisted settings.
        if Snapshots.isRequested { return }
        #endif
        log(.app, "Launched")
        // Snapshots and plans hold file names and album titles: a quit or a crash
        // between a preview and a run must not leave them until the page is opened.
        replicate.discardLeftovers()
        conditions.onChange = { [weak self] in self?.conditionsChanged() }
        conditions.start(settings: settings)
        if library.isAuthorized { await connectLibrary() }
        if hasAuthData { await checkAccounts() }
        startAutomaticTriggers()
        automaticRun(trigger: .launch)
    }

    /// The timers and observers that start automatic runs by themselves, and
    /// the agent that does when the app is not running.
    func startAutomaticTriggers() {
        timer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.automaticRun(trigger: .timer) }
        }
        if syncAgent == nil { syncAgent = { ScheduleAgent.shared.sync(wanted: $0) } }
        syncScheduleAgent()
        // A time of day moves with the clock and the time zone under the timer.
        clockObservers = [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.aimScheduleTimer() }
            }
        }
        // A run that began while the app was still launching moved the time on
        // before there was a timer to aim.
        aimScheduleTimer()
        // A Mac that slept through the timer catches up shortly after waking,
        // once the network is back.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(30))
                self?.automaticRun(trigger: .wake)
            }
        }
    }

    /// The run itself holds while a condition blocks it; this only starts
    /// one that was never started because of it.
    private func conditionsChanged() {
        if conditions.blocking(for: settings) == nil { automaticRun(trigger: .conditions) }
    }

    func requestPhotosAccess() async {
        photosStatus = await library.requestAccess()
        if library.isAuthorized { await connectLibrary() }
    }

    private func connectLibrary() async {
        photosStatus = library.status
        library.startObserving()
        await reloadAlbums()
        if state.selectedAlbumIDs.isEmpty, !albums.isEmpty {
            // First launch: start with the whole library, like the iOS app.
            state.selectedAlbumIDs = [PhotoLibrary.allPhotosID]
            saveState()
        }
    }

    func reloadAlbums() async {
        guard library.isAuthorized else { return }
        let listing = await PhotoLibrary.loadAlbums()
        unlistedAlbums = listing.unlisted
        albums = listing.albums
        albumsLoaded = true
    }

    /// Photos reports changes in bursts (an import, an iCloud sync), so wait
    /// for it to settle before re-reading the library.
    private func libraryChanged() {
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            await reloadAlbums()
            automaticRun(trigger: .libraryChange)
        }
    }

    func automaticRun(trigger: RunTrigger = .timer) {
        #if DEBUG
        if Snapshots.isRequested { return }
        #endif
        // Granting Photos access selects All Photos and signing in would
        // start it; nothing runs by itself until the welcome guide (where
        // the albums are chosen) is finished or skipped.
        guard settings.onboardingCompleted else { return }
        if settings.messagesArchive, settings.archiveAutomatically { archive.runIfDue(trigger: trigger) }
        guard settings.automatic, hasAuthData, engine.phase == .idle, !runner.isRunning else { return }
        // A timed choice keeps its time before judging by it, so that one
        // which passes with the app closed is still known.
        keepScheduleSlot()
        // The 30-minute timer is also what takes up a due time that was
        // passed over; in the history it is the schedule's run.
        let trigger: RunTrigger = settings.schedule.waitsForATime && trigger == .timer ? .schedule : trigger
        let marks = scheduleMarks
        guard ScheduleStep.of(trigger, schedule: settings.schedule, now: Date(), marks: marks).starts else { return }
        // Automatic runs wait for the conditions; Back Up Now does not.
        guard conditions.blocking(for: settings) == nil else { return }
        runner.start(trigger: trigger, messages: true)
    }

    // MARK: - When

    /// A backup is due and a condition holds it: it starts when that clears.
    var isDueRunHeld: Bool {
        settings.automatic && hasAuthData && conditions.blocking(for: settings) != nil
            && settings.schedule.isDue(now: Date(), lastRun: scheduleMarks.lastRun, aimedAt: scheduleMarks.aimedAt)
    }

    /// What "When" is measured against (ScheduleStore).
    var scheduleMarks: ScheduleMarks { ScheduleStore.marks }

    func updateScheduleMarks(_ change: (inout ScheduleMarks) -> Void) {
        var marks = ScheduleStore.marks
        change(&marks)
        ScheduleStore.marks = marks
        aimScheduleTimer()
    }

    private func keepScheduleSlot() {
        let schedule = settings.schedule
        updateScheduleMarks { $0.keep(schedule, now: Date()) }
    }

    /// A pass started (the runner says so), whatever it finds to send.
    func noteRunStarted(_ trigger: RunTrigger) {
        let schedule = settings.schedule
        updateScheduleMarks { $0.started(trigger, at: Date(), schedule: schedule) }
    }

    /// A pass ended without being stopped: a time of "When" that came due
    /// while a run a person asked for was going is taken up now.
    func passEnded(_ trigger: RunTrigger) {
        guard settings.automatic, settings.schedule.startsAfter(trigger, now: Date(), marks: scheduleMarks) else { return }
        automaticRun(trigger: .schedule)
    }

    /// One timer for a time still to come. A passed one is left to the
    /// triggers, so a run that cannot start is not asked for in a loop.
    private func aimScheduleTimer() {
        scheduleTimer?.invalidate()
        scheduleTimer = nil
        // Not before launch: nothing may start from a model that is not running.
        guard timer != nil, settings.automatic,
              let date = ScheduleStep.of(.schedule, schedule: settings.schedule, now: Date(), marks: scheduleMarks).lookAgain
        else { return }
        let aimed = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.automaticRun(trigger: .schedule) }
        }
        RunLoop.main.add(aimed, forMode: .common)
        scheduleTimer = aimed
    }

    private func scheduleSettingsChanged(from old: BackupSettings) {
        let changed = settings.schedule != old.schedule
        // The time kept was the old choice's. It is kept again at once: a time
        // of day first worked out after it passed would wait a day.
        if changed || (old.automatic && !settings.automatic) { updateScheduleMarks { $0.forget() } }
        if settings.automatic, changed || !old.automatic { keepScheduleSlot() }
        guard changed || settings.automatic != old.automatic || settings.onboardingCompleted != old.onboardingCompleted
            || settings.backsUpMessages != old.backsUpMessages else { return }
        syncScheduleAgent()
        // As the Android app does: a choice that is due as it is made starts.
        // A running backup is left to finish.
        if changed, settings.schedule.waitsForATime, timer != nil { automaticRun(trigger: .schedule) }
    }

    private func syncScheduleAgent() {
        syncAgent?(ScheduledStart.isWanted(automatic: settings.automatic, schedule: settings.schedule,
                                           onboardingCompleted: settings.onboardingCompleted, canBackUp: canBackUp))
    }

    /// Whether an automatic run has anything it could send: the albums to an
    /// included account, which needs Photos access, or Messages media to the
    /// primary.
    private var canBackUp: Bool {
        let albums = library.isAuthorized && !targetAccounts.isEmpty
        let messages = settings.backsUpMessages && runnableAccounts.contains { $0.id == primaryAccount?.id }
        return albums || messages
    }

    /// Back Up Now: the accounts the choice includes, in turn, and Messages
    /// media to the primary when it is on (even if the choice leaves the
    /// primary out of photo backups). `destination` makes it a one-off to
    /// every account or to one; the saved choice never changes.
    func startBackupNow(to destination: AccountRunner.Destination = .chosen, trigger: RunTrigger = .manual) {
        runner.start(trigger: trigger, messages: true, to: destination)
    }

    /// The selected albums to the accounts the choice includes, in turn,
    /// or as a one-off to `destination`.
    func backUpPhotosNow(to destination: AccountRunner.Destination = .chosen, trigger: RunTrigger) {
        runner.start(trigger: trigger, messages: false, to: destination)
    }

    /// A busy engine, or a pass between two accounts.
    var isBackingUp: Bool { engine.isActive || runner.isRunning }
    /// Anything that runs the bundled Python or writes a record: an update
    /// waits for all of it, the same list a quit waits for.
    var hasRunningWork: Bool { isBackingUp || archive.isRunning || iCloud.isRunning || isMessagesScanning || replicate.isRunning }
    /// Replicate holds every account it reads or fills; no backup starts
    /// beside it (AccountRunner.start, BackupEngine.start, ICloudSource).
    var isReplicating: Bool { replicate.isRunning }

    /// False while a pass is on an added account: picks and device imports,
    /// which only the primary account takes, wait for it to come back.
    var isPrimaryActive: Bool { activeAccountID == primaryAccount?.id }

    /// Chosen photos go to the primary account only. A pick that arrives
    /// while a pass is on another account (an open picker, or a hidden
    /// photo still copying out of it) waits here for the primary.
    func backUp(picked ids: [String], files: [String: URL] = [:]) {
        guard isPrimaryActive else {
            heldPicks.ids.append(contentsOf: ids.filter { !heldPicks.ids.contains($0) })
            heldPicks.files.merge(files) { _, new in new }
            return
        }
        engine.backUp(picked: ids, files: files)
    }

    /// The picks that waited, once the primary is active again.
    func releaseHeldPicks() {
        guard isPrimaryActive, !heldPicks.ids.isEmpty else { return }
        let held = heldPicks
        heldPicks = ([], [:])
        engine.backUp(picked: held.ids, files: held.files)
    }

    /// Picks that will not go anywhere (Stop, the primary removed), with the
    /// files copied out of the picker for them.
    private func discardHeldPicks() {
        guard !heldPicks.ids.isEmpty else { return }
        let count = heldPicks.ids.count
        heldPicks.files.values.forEach(PickedFile.discard)
        heldPicks = ([], [:])
        log(.photos, "\(count) chosen item\(count == 1 ? "" : "s") waiting for the primary account \(count == 1 ? "was" : "were") dropped; choose \(count == 1 ? "it" : "them") again to back up.")
    }

    /// Before another account's run: what a halted primary run left queued
    /// comes out of the engine, which would send it first. Picks wait here
    /// for the primary; Messages media and a device import are let go (the
    /// Messages scan finds them again later). Holding the queue instead
    /// would keep every other account from backing up for as long as the
    /// primary fails, which is when a second account matters most.
    func setAsidePrimaryOnlyWork() {
        let aside = engine.setAsidePrimaryOnlyWork()
        heldPicks.ids.append(contentsOf: aside.picked.filter { !heldPicks.ids.contains($0) })
        heldPicks.files.merge(aside.files) { _, new in new }
        let primary = primaryAccount?.title ?? "the primary account"
        if !aside.picked.isEmpty {
            log(.photos, "\(aside.picked.count) chosen item\(aside.picked.count == 1 ? "" : "s") wait for \(primary), whose backup stopped early.")
        }
        if aside.dropped > 0 {
            log(.photos, "\(aside.dropped) Messages or device item\(aside.dropped == 1 ? "" : "s") for \(primary) were set aside after its backup stopped "
                + "early: Messages media is found again by a later scan; a device import has to be started again.", problem: true)
        }
    }

    /// Retry queues failed items on the active account. The failures of the
    /// primary's run include picks and Messages media, which must not go to
    /// another account, so Retry waits while a pass is on one; the engine
    /// retries only failures of the active account's own runs.
    var canRetryFailures: Bool { isPrimaryActive }

    func canRetry(_ id: String) -> Bool { isPrimaryActive && engine.canRetry(id) }

    func retry(_ id: String) {
        guard isPrimaryActive else { return }
        engine.retry(id)
    }

    func retryFailed() {
        guard isPrimaryActive else { return }
        engine.retryFailed()
    }

    func backUpMessages(includingPhotos: Bool = false, trigger: RunTrigger = .manual) {
        Task { await scanMessages(includingPhotos: includingPhotos, trigger: trigger) }
    }

    /// Scans Messages and hands what the primary account lacks to the
    /// engine; returns once the engine has it (or nothing is to be done).
    func scanMessages(includingPhotos: Bool, trigger: RunTrigger) async {
        // Nothing starts while an update is replacing the app under it.
        guard !AppUpdateHold.active else { return }
        #if DEBUG
        // Snapshot runs must never inherit a real user's Messages access from
        // persisted settings. They render the UI without touching private data.
        if Snapshots.isRequested { return }
        #endif
        guard settings.backsUpMessages else {
            messagesStatus = .off
            return
        }
        guard hasAuthData else {
            messagesStatus = .failed("sign in before backing up Messages media")
            return
        }
        guard messagesStatus != .scanning else { return }
        guard !isReplicating else {
            if !trigger.isAutomatic { log(.messages, "No Messages scan was started: Replicate is running. Start it again once Replicate ends.") }
            return
        }
        messagesStatus = .scanning
        let generation = messagesScanGeneration
        var failure: String?
        var unavailable = 0

        // The chosen conversations first: their items carry the dates of
        // their messages, and win over the same bytes found without one.
        var conversations = ConversationAlbums()
        var dated: [MessagesMediaItem] = []
        let chatsOn = Set(settings.messagesChats)
        messagesChoice.set(chatsOn)
        if !chatsOn.isEmpty {
            switch await readMessagesChats(wanted: chatsOn, scan: generation) {
            case let .success(report):
                guard !scanIsOver(generation, includingPhotos: includingPhotos, trigger: trigger) else { return }
                messagesChatList = report.chats
                messagesChatListState = .loaded
                // Asked again: one turned off during the read is left out.
                let on = Set(settings.messagesChats)
                let albums = report.albums(on: on)
                let members = Set(albums.flatMap(\.assetIDs))
                dated = report.items.filter { members.contains($0.id) }.sorted { $0.timestamp > $1.timestamp }.map {
                    MessagesMediaItem(id: $0.id, path: $0.url.path, filename: $0.filename, date: $0.date, chats: $0.chatKeys.intersection(on))
                }
                conversations = ConversationAlbums(albums: albums, items: dated, covered: report.covered)
                unavailable = report.chats.filter { chatsOn.contains($0.key) }.reduce(0) { $0 + $1.skipped.notOnThisMac }
            case let .failure(error):
                guard !scanIsOver(generation, includingPhotos: includingPhotos, trigger: trigger) else { return }
                if error is CancellationError {
                    // The last conversation was turned off and one on again
                    // during the read: the next scan reads it.
                    messagesStatus = .idle
                    if includingPhotos, library.isAuthorized, engine.phase == .idle { engine.start(trigger: trigger) }
                    return
                }
                failure = Self.describe(error)
            }
        }

        var loose: [MessagesMediaItem] = []
        var partial = false
        if settings.messagesMedia {
            let root = MessagesMediaScanner.defaultConfiguration()
            let configuration = MessagesMediaScanner.Configuration(attachmentsRoot: root.attachmentsRoot, database: root.database,
                                                                   homeDirectory: root.homeDirectory, cursor: settings.messagesCursor)
            let result = await Task.detached(priority: .utility) {
                Result { try MessagesMediaScanner(configuration: configuration).scan() }
            }.value
            guard !scanIsOver(generation, includingPhotos: includingPhotos, trigger: trigger) else { return }
            switch result {
            case let .success(report):
                loose = report.items
                // 2026-10-14: after reaching the tail, rescan from row zero so an
                // attachment skipped while iCloud had not downloaded it can be found later.
                settings.messagesCursor = report.nextCursor ?? 0
                unavailable += report.skipped
                partial = report.nextCursor != nil
            case let .failure(error):
                failure = failure ?? MessagesMediaScanner.describe(error)
            }
        }

        if let failure, conversations.isEmpty, loose.isEmpty {
            messagesStatus = .failed(failure)
            // A Messages scan is additive. Its failure must never prevent
            // a selected Photos-library backup from running.
            if includingPhotos, library.isAuthorized, engine.phase == .idle { engine.start(trigger: trigger) }
            return
        }
        // Half of it could not be read: say so, and back up the other half.
        if let failure { log(.messages, "Part of Messages could not be read (\(failure)); the rest is backed up.", problem: true) }
        // Messages media goes to the primary account only; while a pass
        // is on another account, the items wait for the next one.
        guard activeAccountID == primaryAccount?.id else {
            messagesStatus = .idle
            return
        }
        let datedIDs = Set(dated.map(\.id))
        let pending = (dated + loose.filter { !datedIDs.contains($0.id) }).filter { state.uploaded[$0.id] == nil }
        messagesStatus = .ready(found: pending.count, skipped: unavailable, partial: partial)
        engine.backUp(messages: pending, conversations: conversations, includingPhotos: includingPhotos, trigger: trigger)
        if includingPhotos, pending.isEmpty, library.isAuthorized, engine.phase == .idle { engine.start(trigger: trigger) }
    }

    /// Whether a scan's result is no longer wanted. Stop, sign-out and
    /// Messages media turned off end it outright. The last conversation
    /// turned off ends only its Messages part: the photos it was to start
    /// still start, or a daily backup would be skipped until its next time.
    private func scanIsOver(_ generation: Int, includingPhotos: Bool, trigger: RunTrigger) -> Bool {
        guard messagesScanGeneration == generation, hasAuthData else { return true }
        guard !settings.backsUpMessages else { return false }
        if includingPhotos, library.isAuthorized, engine.phase == .idle { engine.start(trigger: trigger) }
        return true
    }

    // MARK: - Conversation albums

    /// Reads the library by conversation, opening only the files of `wanted`.
    /// Contact names are used when Contacts access was given; without it a
    /// conversation shows by its address, as it does in Messages.
    private func readMessagesChats(wanted: Set<String>, scan generation: Int? = nil) async -> Result<MessagesChatReport, any Error> {
        let names = await messagesContactNames()
        // Stopped while the names were fetched: no file is opened for a scan
        // that is already over.
        if let generation, generation != messagesScanGeneration { return .failure(CancellationError()) }
        let store = messagesHashes
        let home = messagesHome
        let choice = messagesChoice
        let read = Task.detached(priority: .utility) { () -> Result<MessagesChatReport, any Error> in
            let session = store.session()
            let configuration = MessagesChatReader.Configuration.standard(home: home, names: names, known: store.known())
            return Result {
                // Asked at each file: a conversation turned off since the
                // read began is not opened from then on.
                let report = try MessagesChatReader(configuration: configuration, wants: { wanted.contains($0) && choice.contains($0) },
                                                    checkpoint: { store.merge($0, session: session) }).scan()
                // A read for the list hashes nothing, and may end after a
                // scan that did: it must not put an older cache back.
                if !wanted.isEmpty { store.replace(report.known, session: session) }
                return report
            }
        }
        // Only a scan's read is cancelled with the scan; the list's is short.
        if !wanted.isEmpty { messagesRead = read }
        return await read.value
    }

    /// The same words the Messages scanner uses for no access, which the
    /// status views turn into the Full Disk Access prompt.
    private static func describe(_ error: any Error) -> String {
        switch error as? MessagesChatReadError {
        case .needsFullDiskAccess, .databaseMissing: MessagesMediaScanner.describe(MessagesMediaScanner.ScanError.attachmentsUnavailable)
        case .snapshotFailed: MessagesMediaScanner.describe(MessagesMediaScanner.ScanError.snapshotFailed)
        default: MessagesMediaScanner.describe(MessagesMediaScanner.ScanError.databaseUnavailable)
        }
    }

    /// For the Conversations list: which conversations there are. No
    /// attachment is opened, because none is wanted.
    func loadMessagesChats() async {
        #if DEBUG
        if Snapshots.isRequested { return }
        #endif
        // Also during a scan: with only all Messages media on, a scan never
        // fills the list, and the sheet would wait for good.
        guard messagesChatListState != .loading else { return }
        messagesChatListState = .loading
        switch await readMessagesChats(wanted: []) {
        case let .success(report):
            // A scan that ended meanwhile counted the chosen conversations
            // by content; this read counted them by file.
            if messagesChatListState == .loading { messagesChatList = report.chats }
            messagesChatListState = .loaded
        case let .failure(error):
            messagesChatListState = .failed(Self.describe(error))
        }
    }

    func setMessagesChat(_ key: String, on: Bool) {
        setMessagesChats(on ? Set(settings.messagesChats).union([key]) : Set(settings.messagesChats).subtracting([key]))
    }

    /// Off: nothing more of the conversation is read or sent. Its album and
    /// what was archived stay as they are.
    ///
    /// A scan in progress is left to finish: it may be the Messages part of
    /// a whole backup, and throwing it away would take the photos with it.
    /// The read asks the choice at each file, the scan filters its result by
    /// it, and the engine drops what is off before each batch.
    func setMessagesChats(_ keys: Set<String>) {
        guard keys != Set(settings.messagesChats) else { return }
        settings.messagesChats = keys.sorted()
        messagesChoice.set(keys)
        if !settings.backsUpMessages {
            // Nothing of Messages is backed up any more. This is not Stop:
            // the read in progress ends, its scan goes on to start the photos
            // it was to start, and a backup that is running keeps the rest of
            // its work. What it had queued from Messages is dropped before
            // its next batch.
            messagesRead?.cancel()
            messagesRead = nil
            messagesStatus = .off
        } else if messagesStatus == .off {
            messagesStatus = .idle
        }
    }

    #if DEBUG
    /// Fixture screenshots: a made-up list, never the real library.
    func showMessagesChatsFixture(_ chats: [MessagesChat]) {
        messagesChatList = chats
        messagesChatListState = .loaded
    }
    #endif

    /// Also re-applied after every photosbackup:// link: LaunchServices
    /// turns an app it delivers a URL to back into a Dock app (measured
    /// 2026-10-15: the policy read .accessory before `open -a ... <url>` and
    /// .regular half a second after; a link that skipped LaunchServices left
    /// it alone).
    func applyDockVisibility() {
        let policy: NSApplication.ActivationPolicy = settings.showInDock ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    func openFullDiskAccess() {
        guard let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(pane)
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func setMessagesMedia(_ enabled: Bool) {
        messagesScanGeneration += 1
        settings.messagesMedia = enabled
        messagesStatus = settings.backsUpMessages ? .idle : .off
        if !enabled {
            settings.messagesCursor = 0
            engine.stop()
        }
    }

    func cancelMessagesScan() {
        messagesScanGeneration += 1
        messagesRead?.cancel()
        messagesRead = nil
        if settings.backsUpMessages { messagesStatus = .idle }
    }

    /// Stops the run and the rest of the pass: no other account starts.
    func stopBackup() {
        cancelMessagesScan()
        runner.stop()
        engine.stop()
        discardHeldPicks()
    }

    // MARK: - State

    func toggle(_ album: LibraryAlbum) {
        if state.selectedAlbumIDs.contains(album.id) {
            state.selectedAlbumIDs.remove(album.id)
        } else {
            state.selectedAlbumIDs.insert(album.id)
        }
        saveState()
        if state.selectedAlbumIDs.contains(album.id) { automaticRun(trigger: .albumSelected) }
    }

    /// Writes the active account's record (as state.json was always written)
    /// and, when the selection changed, the shared selection in accounts.json.
    func saveState() {
        do {
            if let id = activeAccountID, let account = accountLibrary.account(id) {
                try accountsStore.save(state, file: account.stateFile)
            } else if accountLibrary.unclaimed != nil {
                accountLibrary.updateUnclaimed(state)
                try accountsStore.save(state, file: AccountLibrary.legacyStateFile)
            }
            if state.selectedAlbumIDs != accountLibrary.selection {
                accountLibrary.select(state.selectedAlbumIDs)
                try accountsStore.save(accountLibrary.index)
            }
            saveFailure = nil
        } catch {
            saveFailure = "Could not save the backup history: \(error.localizedDescription)"
        }
    }

    /// Changes one account's record in memory, active or not, as a run going
    /// to several accounts at once does (issue #66); saveRecord(of:) writes
    /// it. nil when the account has no record.
    @discardableResult
    func modifyRecord<T>(of id: String, _ change: (inout BackupState) -> T) -> T? {
        if id == activeAccountID { return change(&state) }
        guard let result = accountLibrary.modifyState(for: id, change) else { return nil }
        accountSummaries[id] = nil
        heldCache = nil
        return result
    }

    /// Writes one account's record, as saveState() writes the active one's.
    func saveRecord(of id: String) {
        if id == activeAccountID { return saveState() }
        guard let account = accountLibrary.account(id), let record = accountLibrary.storedState(for: id) else { return }
        do {
            try accountsStore.save(record, file: account.stateFile)
        } catch {
            saveFailure = "Could not save the backup history: \(error.localizedDescription)"
        }
    }

    /// Changes one account's record, active or not, and writes it.
    private func changeRecord(of id: String, _ change: (inout BackupState) -> Void) {
        if id == activeAccountID {
            change(&state)
            saveState()
            return
        }
        guard let account = accountLibrary.account(id), var record = accountLibrary.storedState(for: id) else { return }
        change(&record)
        accountLibrary.update(record, for: id)
        accountSummaries[id] = nil
        heldCache = nil
        do {
            try accountsStore.save(record, file: account.stateFile)
        } catch {
            saveFailure = "Could not save the backup history: \(error.localizedDescription)"
        }
    }

    /// One account's album links; nil means the primary account's.
    func forgetAlbumLinks(of id: String? = nil) {
        guard let id = id ?? primaryAccount?.id ?? activeAccountID else {
            state.mirrors = [:]
            return saveState()
        }
        changeRecord(of: id) { $0.mirrors = [:] }
    }

    /// One account's upload history; nil means the primary account's.
    func resetHistory(of id: String? = nil) {
        let target = id ?? primaryAccount?.id ?? activeAccountID
        if target == nil || target == primaryAccount?.id {
            // The Messages cursor belongs to the primary account's record.
            cancelMessagesScan()
            settings.messagesCursor = 0
        }
        guard let target else {
            state = state.clearingHistory()
            return saveState()
        }
        changeRecord(of: target) { $0 = $0.clearingHistory() }
    }

    // MARK: - Account and runtime

    func beginSignIn() {
        // A second sign-in while one is exchanging would race it.
        if connectState != .connecting { connectState = .signingIn }
        showingSignIn = true
    }

    func cancelSignIn() {
        showingSignIn = false
        if connectState != .connecting { connectState = .idle }
    }

    /// The Embedded Setup cookie, straight from the sign-in sheet or pasted.
    func signIn(oauthToken: String) async {
        guard connectState != .connecting else { return }
        connectState = .connecting
        do {
            let linked = try await GoogleAccountLink.link(oauthToken: oauthToken)
            await connect(credential: linked.credential, email: linked.email)
        } catch {
            connectState = .failed(error.localizedDescription)
        }
    }

    /// Settings' paste field takes either a cookie or a whole auth_data.
    func connect(pasted value: String) async {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if GoogleSignIn.looksLikeAuthData(trimmed) {
            guard connectState != .connecting else { return }
            connectState = .connecting
            await connect(credential: trimmed, email: GoogleSignIn.email(inCredential: trimmed))
        } else {
            await signIn(oauthToken: trimmed)
        }
    }

    /// Checks a credential with Google before it is kept. Only a definite
    /// refusal is discarded: a credential Google could not be asked about
    /// (offline, Google overloaded) is kept, because a fresh sign-in cannot
    /// be repeated, and is checked again at the next launch.
    ///
    /// The address decides the account. One already known (signed in, or
    /// removed earlier) gets its new credential and keeps its record; any
    /// other is added next to the accounts there are, with a record of its
    /// own. No account's record is ever replaced, so signing in can no
    /// longer make a run recreate albums.
    private func connect(credential: String, email knownEmail: String?) async {
        let verification = await verify(credential)
        if case let .refused(message) = verification {
            connectState = .failed(message)
            return
        }
        guard let email = verification.email ?? knownEmail else {
            connectState = .failed("Google did not say which account this is, so it cannot be kept apart from other accounts. Sign in again once Google can be reached.")
            return
        }
        let primaryBefore = primaryAccount?.id
        syncActiveRecord()
        var candidate = accountLibrary
        let store = accountsStore
        let adoption = candidate.adopting(account: email, stored: { store.readState($0) })
        do {
            try keychain.save(credential, account: adoption.account.id)
        } catch {
            connectState = .failed("Could not store the account in the keychain: \(error.localizedDescription)")
            return
        }
        if adoption.account.id == unmovedLegacyCredential {
            // The fresh sign-in replaces the item that could not be moved.
            do {
                try keychain.delete(account: AccountLibrary.legacyKeychainAccount)
                unmovedLegacyCredential = nil
            } catch {
                // Left in place it is still this account's (so Remove deletes
                // it too), and a launch moves it only over an older item,
                // never over this sign-in; the delete is tried again then.
                log(.account, "The sign-in from before accounts could not be deleted from the keychain "
                    + "(\(error.localizedDescription)); it is tried again at the next launch.", problem: true)
            }
        }
        accountLibrary = candidate
        saveIndex()
        refreshCredentials()
        publishAccounts()
        if activeAccountID == nil || accountLibrary.account(activeAccountID ?? "")?.removed == true {
            // The first account (or the first after the last was removed).
            activate(primaryAccount?.id)
        } else if activeAccountID == adoption.account.id {
            state = currentRecord()
        }
        primaryChanged(from: primaryBefore)
        switch verification {
        case let .unconfirmed(message): accountStatuses[adoption.account.id] = .failed(message)
        default: accountStatuses[adoption.account.id] = .connected(email: email)
        }
        connectState = .idle
        showingSignIn = false
        let added = adoption.isNew && accounts.count > 1
        log(.account, added ? "Added \(email); its first backup waits for a storage check" : "Connected \(email)")
        if adoption.account.storageChecked { automaticRun(trigger: .signIn) }
    }

    /// A removal the person asked for and the app cannot do yet: said in the
    /// Settings window, where they are looking, not as a notification (which
    /// would spend the account category's hourly one on something they caused,
    /// and carry the address). The timeline line names no account.
    private func refuseRemoval(of id: String, because reason: String) {
        connectState = .failed("\(accountLibrary.account(id)?.title ?? "The account") was not removed: \(reason)")
        log(.account, "An account was not removed: \(reason)", problem: false)
    }

    /// Signs one account out: its credential leaves the keychain and runs
    /// stop going to it. The other accounts are not touched, and its record
    /// stays, so signing in to it again carries on where it left off.
    func removeAccount(_ id: String) async {
        // Replicate holds a credential for every account from its start, and a
        // plan made against this one: it is stopped first, by the person.
        guard !isReplicating else {
            refuseRemoval(of: id, because: "Replicate is running. Stop Replicate first, then remove it.")
            return
        }
        // A run going to it, among others, stops as a whole: its part would
        // otherwise keep recording into a record being removed.
        let runGoesToIt = engine.lanes.contains { $0.account == id }
        if activeAccountID == id || runGoesToIt, engine.isActive || engine.phase == .paused {
            if id == primaryAccount?.id { cancelMessagesScan() }
            runner.stop()
            await engine.stopAndWait()
            guard !engine.isActive else {
                refuseRemoval(of: id, because: "the backup to it is still stopping.")
                return
            }
        }
        let primaryBefore = primaryAccount?.id
        let title = accountLibrary.account(id)?.title ?? "an account"
        do {
            // The legacy item first: should either delete fail, the account
            // still has a credential, and stays signed in, as it then is.
            if id == unmovedLegacyCredential {
                try keychain.delete(account: AccountLibrary.legacyKeychainAccount)
                unmovedLegacyCredential = nil
            }
            try keychain.delete(account: id)
        } catch {
            // Marked removed with its item still there, the next launch
            // would sign it back in (PR #53 review): it stays signed in.
            refreshCredentials()
            log(.account, "\(title) was not removed: its sign-in could not be deleted from the keychain "
                + "(\(error.localizedDescription)). Try Remove again.", problem: true)
            return
        }
        syncActiveRecord()
        // Replicate keeps its pairing records without album titles, found from the accounts as they are now.
        replicate.forget(account: id)
        accountLibrary.remove(id)
        saveIndex()
        refreshCredentials()
        publishAccounts()
        accountStatuses[id] = nil
        if activeAccountID == id { activate(primaryAccount?.id) }
        primaryChanged(from: primaryBefore)
        log(.account, "Removed \(title)")
    }

    /// Every account; the snapshot bundle's tidy-up.
    func removeAllAccounts() async {
        for account in accounts { await removeAccount(account.id) }
    }

    /// The Messages cursor and scan are the primary account's: a new primary
    /// starts its Messages media from the first row. When the primary was
    /// removed, Messages media (opt-in: it holds other people's media too)
    /// is switched off rather than sent to an account nobody chose for it,
    /// and anything still queued for the old primary is dropped.
    private func primaryChanged(from previous: String?) {
        guard primaryAccount?.id != previous else { return }
        cancelMessagesScan()
        settings.messagesCursor = 0
        guard previous != nil else { return }
        // A conversation's album belongs to the account it was made in, so
        // the choices go with that account: also when it was the only one and
        // is removed, or the next sign-in would send them to another account
        // unasked.
        let hadChats = !settings.messagesChats.isEmpty
        if hadChats {
            settings.messagesChats = []
            messagesChoice.set([])
            messagesHashes.remove()
            if !settings.backsUpMessages { messagesStatus = .off }
        }
        guard let primary = primaryAccount else {
            if hadChats { log(.messages, "Conversation albums are off: the account they were chosen for was removed.") }
            return
        }
        if hadChats {
            log(.messages, "Conversation albums are off: the primary account is now \(primary.title). Choose the conversations again in "
                + "Settings to make their albums there.")
        }
        if settings.messagesMedia {
            settings.messagesMedia = false
            messagesStatus = .off
            log(.messages, "Messages media is off: the primary account is now \(primary.title), and Messages media goes only where it was "
                + "turned on. Turn it on again in Settings to send it there.")
        }
        // Nothing the old primary was to take carries over: not the queue,
        // not its failures (Retry would send them to the new primary), not
        // picks waiting for it.
        if !engine.isActive, engine.hasQueuedPrimaryOnlyWork { engine.stop() }
        engine.forgetPrimaryOnlyFailures()
        discardHeldPicks()
    }

    /// Settings, history rows and the timeline name an account by address;
    /// the run history keeps only a reference to it.
    func accountTitle(reference: String?) -> String? {
        accountLibrary.account(reference: reference)?.title
    }

    /// After the storage check, an added account joins the runs.
    func confirmStorage(for id: String) {
        guard let account = accountLibrary.account(id), !account.storageChecked else { return }
        syncActiveRecord()
        accountLibrary.confirmStorage(id)
        saveIndex()
        publishAccounts()
        log(.account, "Backups to \(account.title) start")
        startBackupNow(trigger: .manual)
    }

    func checkAccounts() async {
        for account in accounts {
            await checkAccount(account.id)
        }
    }

    func checkAccount(_ id: String) async {
        guard let auth = credential(for: id) else { accountStatuses[id] = .missing; return }
        accountStatuses[id] = .checking
        let verification = await verify(auth)
        // A sign-in may have replaced the credential while this one was
        // being checked; its result is not about the account stored now.
        guard credential(for: id) == auth else { return }
        switch verification {
        case let .accepted(email):
            if let email, GoogleSignIn.normalizedEmail(email) != id {
                refile(id, as: email)
            } else {
                accountStatuses[id] = .connected(email: email ?? accountLibrary.account(id)?.email)
            }
        case let .refused(message), let .unconfirmed(message):
            accountStatuses[id] = .failed(message)
        }
    }

    /// The credential kept under `id` is `email`'s: the legacy item without
    /// an address learns it, or a credential that was filed under the wrong
    /// account moves to its own. Never while a run uses it.
    private func refile(_ id: String, as email: String) {
        // Replicate holds every account's credential from its start and reads
        // the records of each: nothing is filed anew under it.
        guard !isReplicating else {
            accountStatuses[id] = .connected(email: email)
            return
        }
        // Not while a run uses either account's record: refiling can hand
        // one account's record to the other, and the run would write the
        // old one back over it. Any lane's account, not only the active one
        // (review of PR #68): with the accounts side by side each lane
        // writes its own record, and a refile under it dropped its
        // confirmations or filed them in the wrong record.
        let busy = engine.isActive || engine.phase == .paused
        let writing = engine.lanes.map(\.account) + [activeAccountID].compactMap { $0 }
        let involved = writing.contains { $0 == id || GoogleSignIn.sameAccount($0, email) }
        guard !(busy && involved) else {
            accountStatuses[id] = .connected(email: email)
            return
        }
        syncActiveRecord()
        var candidate = accountLibrary
        let target = candidate.credential(of: id, belongsTo: email)
        do {
            if keychain.load(account: target) != nil {
                // The account signed in on its own since: its credential is
                // the newer one. A delete that fails keeps everything as it
                // was, to be refiled at the next check.
                try keychain.delete(account: id)
            } else {
                try keychain.move(from: id, to: target)
            }
        } catch {
            accountStatuses[id] = .failed("This sign-in is for \(email) and could not be filed under it: \(error.localizedDescription)")
            return
        }
        accountLibrary = candidate
        saveIndex()
        refreshCredentials()
        publishAccounts()
        accountStatuses[id] = nil
        accountStatuses[target] = .connected(email: email)
        if activeAccountID == id || activeAccountID == target {
            activeAccountID = target
            state = currentRecord()
        }
        log(.account, "A sign-in turned out to be \(email)'s and is kept for that account")
    }

    private func verify(_ credential: String) async -> Verification {
        guard let runtime = BridgeRuntime.locate() else { return .unconfirmed("The uploader runtime is missing from the app bundle.") }
        var result = Verification.unconfirmed("The uploader did not answer.")
        do {
            _ = try await BridgeProcess().run(.checkAuth(credential), runtime: runtime, workDirectory: paths.logs, log: paths.bridgeLog) { event in
                switch event {
                case let .auth(email): result = .accepted(email: email)
                case let .fatal(.auth, message): result = .refused(Self.describe(.auth, message))
                case let .fatal(kind, message): result = .unconfirmed(Self.describe(kind, message))
                default: break
                }
            }
        } catch {
            result = .unconfirmed(error.localizedDescription)
        }
        return result
    }

    private func checkRuntime() async {
        guard let runtime = BridgeRuntime.locate() else {
            runtimeDescription = "Missing: build the app with scripts/build-app.sh"
            return
        }
        var description = "Did not answer"
        _ = try? await BridgeProcess().run(.version, runtime: runtime, workDirectory: paths.logs, log: paths.bridgeLog) { event in
            if case let .version(_, gpmc, python) = event {
                description = "gpmc \(gpmc ?? "not installed") on Python \(python ?? "?")"
            }
        }
        runtimeDescription = description
    }

    #if DEBUG
    struct FixtureAccount {
        var email: String
        var status: AccountStatus
        var storageChecked = true
        /// False leaves it out: backups then go only to the chosen accounts.
        var included = true
        /// nil keeps whatever record the fixture sets as `state` later.
        var record: BackupState?
    }

    /// Snapshot fixtures only: a library, accounts and a runtime to draw,
    /// without PhotoKit, the keychain, the disk or the bridge.
    func applyFixture(albums: [LibraryAlbum], accounts fixture: [FixtureAccount], runtime: String, messages: MessagesStatus = .off) {
        self.albums = albums
        albumsLoaded = true
        photosStatus = .authorized
        var library = AccountLibrary()
        library.select(fixture.compactMap(\.record).first?.selectedAlbumIDs ?? [])
        for item in fixture {
            let id = library.adopting(account: item.email, storageChecked: item.storageChecked).account.id
            if let record = item.record { library.update(record, for: id) }
        }
        for item in fixture where !item.included { library.include(GoogleSignIn.normalizedEmail(item.email), false) }
        accountLibrary = library
        publishAccounts()
        credentialAccounts = Set(fixture.filter { $0.status != .missing }.map { GoogleSignIn.normalizedEmail($0.email) })
        accountStatuses = Dictionary(fixture.map { (GoogleSignIn.normalizedEmail($0.email), $0.status) }, uniquingKeysWith: { first, _ in first })
        activeAccountID = accounts.first?.id
        accountSummaries = [:]
        state = currentRecord()
        runtimeDescription = runtime
        messagesStatus = messages
    }

    /// Tests only: a library to plan against, keeping the accounts as they
    /// are (applyFixture replaces them).
    func useAlbumsForTesting(_ albums: [LibraryAlbum], unlisted: [AlbumSnapshot] = []) {
        unlistedAlbums = unlisted
        self.albums = albums
        albumsLoaded = true
    }
    #endif

    // MARK: - Hooks for the engine and the archive

    /// Every run ends here: it joins the history, with the account it went
    /// to, and may notify.
    /// - Parameter account: whose run it was; nil for the Messages archive,
    ///   and for a run that could not start any account (the active one's).
    func runFinished(_ record: RunRecord, account: String? = nil) {
        var record = record
        if record.kind != .messagesArchive, let id = account ?? activeAccountID {
            record.account = AccountLibrary.reference(for: id)
        }
        diagnostics.record(record)
        notifier.runFinished(record, settings: settings)
    }

    /// A line in the event timeline (never a token or message text).
    func log(_ category: EventCategory, _ message: String, problem: Bool = false) {
        diagnostics.log(category, message, problem: problem)
        if problem { notifier.problem(message, category: category, settings: settings) }
    }

    static func describe(_ kind: FatalKind, _ message: String) -> String {
        switch kind {
        case .auth: "Google refused the account (\(message)). Sign in again in Settings."
        case .network: "Google could not be reached (\(message)). The next run retries."
        case .rateLimit: "Google asked the app to slow down (\(message)). Uploads resume by themselves."
        case .storageFull: "Your Google account is out of storage (\(message)). Free up space or change the upload quality."
        case .request: "The app sent the uploader a bad request: \(message)"
        case .internal, .unknown: "The uploader failed: \(message)"
        }
    }
}
