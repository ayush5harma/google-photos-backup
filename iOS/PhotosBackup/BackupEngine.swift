import Foundation
import Observation
import PhotosBackupCore

// The seam between the app and the backup engine. The AppModel and every
// view talk only to this protocol: NativeBackupEngine (Engine/) backs up,
// FixtureBackupEngine draws a run for screenshots.

/// Where a backup goes: where Settings > Accounts' "Back up to" says, or one
/// named account (a link's ?account=, a storage check's Start Backing Up).
enum BackupDestination: Equatable {
    case chosen
    case only(String)
}

/// What the views show about the engine, in one value.
struct BackupEngineStatus: Equatable {
    enum Phase: Equatable {
        case idle
        case running
        case waiting(WaitReason)
        case pausing
        case paused
        case stopping
    }

    /// One account's part of the run in progress.
    struct AccountProgress: Equatable, Identifiable {
        let account: String
        var done: Int
        var total: Int

        var id: String { account }
        var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
    }

    var phase: Phase = .idle
    var runDone = 0
    var runTotal = 0
    var failedCount = 0
    /// The file being worked on now, for "Uploading IMG_0042.HEIC".
    var currentFilename: String?
    /// Set while the run does something with no item count.
    var activity: RunActivity?
    /// The network and the uploads' speed while a run goes, for the line
    /// RunWording.link gives.
    var network: NetworkConditions?
    var bytesPerSecond: Double?
    var accounts: [AccountProgress] = []
    var lastError: String?
    var lastRun: Date?

    var isActive: Bool {
        switch phase {
        case .idle, .paused: false
        default: true
        }
    }

    var remaining: Int { max(0, runTotal - runDone) }
    var runFraction: Double { runTotal > 0 ? Double(runDone) / Double(runTotal) : 0 }

    var waitReason: WaitReason? {
        if case let .waiting(reason) = phase { reason } else { nil }
    }
}

/// What the engine reports to the app.
@MainActor
protocol BackupEngineHost: AnyObject {
    func log(_ category: EventCategory, _ message: String, problem: Bool)
    func runFinished(_ record: RunRecord, account: String?)
}

/// "Back up now / pause / status": every control the app has over backing
/// up. Implementations are @Observable so views follow `status`.
@MainActor
protocol BackupEngine: AnyObject {
    var status: BackupEngineStatus { get }
    /// - Parameter overridingConditions: the run goes ahead whatever "When to
    ///   back up" says (only no network holds it), as Back Up Now in the app
    ///   does; a link from another app or an automatic run passes false.
    func backUpNow(to destination: BackupDestination, trigger: RunTrigger, overridingConditions: Bool)
    /// Choose Photos: upload these once, each account what is listed for it,
    /// with `files` for those PhotoKit cannot hand over.
    func backUp(picked targets: [PickTarget], files: [String: URL])
    /// The run going on takes picks alone, not the selected albums.
    var takesOnlyPicks: Bool { get }
    /// While takesOnlyPicks: a backup over the albums to follow the picks,
    /// without resuming them.
    func backUpAfterPicks(to destination: BackupDestination)
    /// The likely size of each item a run started now would send, for a
    /// window too short for much (ShortWindow).
    func backlogSizes() -> [Int64]
    /// Items that failed and still wait for Retry or a later run.
    var failedItems: Set<String> { get }
    /// Drops what waits for an account being removed.
    func forget(account: String)
    /// Whether the run in progress (or paused) goes to this account.
    func isSending(to account: String) -> Bool
    /// Stop, then wait (bounded) until the run has recorded what it got.
    func stopAndWait() async
    func pause()
    func resume()
    func stop()
    func retryFailed()
    /// iOS took the background time back: stop where the run is and save.
    func expire()
    /// Write whatever the run holds in memory (the app is leaving the front).
    func saveNow()
}

#if DEBUG
/// Screenshots only: a run in progress that never moves, with working
/// Pause / Resume / Stop so the controls can be drawn in each state.
@MainActor
@Observable
final class FixtureBackupEngine: BackupEngine {
    var status: BackupEngineStatus
    var failedItems: Set<String> { [] }

    init(status: BackupEngineStatus) {
        self.status = status
    }

    func backUpNow(to destination: BackupDestination, trigger: RunTrigger, overridingConditions: Bool) { status.phase = .running }
    func backUp(picked targets: [PickTarget], files: [String: URL]) { status.phase = .running }
    var takesOnlyPicks: Bool { false }
    func backUpAfterPicks(to destination: BackupDestination) {}
    func backlogSizes() -> [Int64] { [] }
    func forget(account: String) {}
    func isSending(to account: String) -> Bool { false }
    func stopAndWait() async { status.phase = .idle }
    func pause() { status.phase = .paused }
    func resume() { status.phase = .running }
    func stop() { status.phase = .idle }
    func retryFailed() {}
    func expire() {}
    func saveNow() {}
}
#endif
