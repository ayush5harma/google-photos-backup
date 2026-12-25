import Foundation
import PhotosBackupCore

// Replicate on the phone: the app model as ReplicateController's host, and
// the one place the engine comes in. The controller, its rules and its
// wording are the Mac's (PhotosBackupCore).

extension AppEnvironment {
    /// Where the Replicate engine runs and writes its log, beside the
    /// diagnostics in the app's own container.
    static let replicateEngineDirectory = supportDirectory.appendingPathComponent("ReplicateEngine", isDirectory: true)
    static let replicateEngineLog = replicateEngineDirectory.appendingPathComponent("bridge.log")

    /// The one injection point for the engine. Integration replaces the body
    /// with `PythonReplicateBridge(workDirectory: replicateEngineDirectory,
    /// log: replicateEngineLog)`.
    @MainActor
    static func makeReplicateBridge() -> any ReplicateBridge {
        ReplicateEngineNotInstalled()
    }
}

/// Stands where the engine goes in a build without one: every request fails,
/// in words the page can show.
final class ReplicateEngineNotInstalled: ReplicateBridge {
    struct Missing: LocalizedError {
        var errorDescription: String? { "The Replicate engine is not installed in this build of Photos Backup." }
    }

    func run(_ request: BridgeRequest, onEvent: (BridgeEvent) -> Void) async throws -> Int32 {
        throw Missing()
    }

    func terminate() {}
}

extension AppModel: ReplicateHost {
    var replicateAccounts: [BackupAccount] { accounts }
    var replicateCredentialAccounts: Set<String> { credentialAccounts }
    /// Read from the Keychain for a run and passed only inside its requests.
    func replicateCredential(for id: String) -> String? { credential(for: id) }

    var replicateReferenceChoice: String? {
        get { settings.replicateReference }
        set { settings.replicateReference = newValue }
    }

    var replicateBackupChoice: AccountsChoice { accountsChoice }

    var replicateTargetsOff: Set<String> {
        get { Set(settings.replicateTargetsOff) }
        set { settings.replicateTargetsOff = newValue.sorted() }
    }

    /// As many at once as a backup sends to one account from a phone.
    var replicateThreads: Int { NativeBackupEngine.parallelCap }

    var replicateMaxTempBytes: Int64 { ReplicatePhoneLimits.tempBytes(free: NativeBackupEngine.freeSpace()) }

    /// A paused backup writes nothing, so it does not hold Replicate; chosen
    /// photos still being copied out of the picker are a backup about to start.
    var replicateBusyWith: String? {
        status.isActive || isPreparingPicks ? "A backup" : nil
    }

    func replicateRunningChanged() {
        if replicate.isRunning {
            settings.replicateRunUnfinished = true
            settings.replicateInterrupted = false
        } else {
            settings.replicateRunUnfinished = false
        }
        BackgroundCoordinator.shared.replicateRunningChanged()
    }

    // MARK: - Around it

    /// Replicate holds every account it reads or fills: no backup starts beside it.
    var isReplicating: Bool { replicate.isRunning }

    /// The last run never ended: iOS closed the app under it. Said on the page
    /// until the next preview, since nothing about that run can be claimed.
    static let replicateInterruptedText = "The last Replicate did not finish, because the app was closed while it ran. "
        + "Nothing is claimed about it: preview again to see where each account stands."

    /// At launch: what an earlier process left behind, its files and its word.
    func replicateAtLaunch() {
        replicate.discardLeftovers()
        guard settings.replicateRunUnfinished else { return }
        settings.replicateRunUnfinished = false
        settings.replicateInterrupted = true
        log(.replicate, Self.replicateInterruptedText, problem: true)
    }
}
