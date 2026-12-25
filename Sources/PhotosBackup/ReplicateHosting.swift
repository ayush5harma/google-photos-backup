import Foundation
import PhotosBackupCore

// The Mac's half of the two seams of ReplicateController (PhotosBackupCore).

/// A one-shot bridge child per request, as the account check and the
/// Messages media scan use. Credentials go in the request body over stdin.
@MainActor
final class ProcessReplicateBridge: ReplicateBridge {
    private let process = BridgeProcess()
    private let workDirectory: URL
    private let log: URL
    private let runtime: BridgeRuntime?

    /// `runtime` names the bridge to run; nil finds the installed one. Tests
    /// pass a scratch copy beside the fake gpmc.
    init(workDirectory: URL, log: URL, runtime: BridgeRuntime? = nil) {
        self.workDirectory = workDirectory
        self.log = log
        self.runtime = runtime
    }

    func run(_ request: BridgeRequest, onEvent: (BridgeEvent) -> Void) async throws -> Int32 {
        guard let runtime = runtime ?? BridgeRuntime.locate() else {
            throw BridgeProcess.LaunchError(errorDescription: "The uploader is not installed. Reinstall Photos Backup and try again.")
        }
        return try await process.run(request, runtime: runtime, workDirectory: workDirectory, log: log, onEvent: onEvent)
    }

    func terminate() { process.terminate() }
}

extension AppModel: ReplicateHost {
    var replicateAccounts: [BackupAccount] { accounts }
    var replicateCredentialAccounts: Set<String> { credentialAccounts }
    func replicateCredential(for id: String) -> String? { credential(for: id) }

    /// Kept in the settings blob (an optional field older settings lack).
    var replicateReferenceChoice: String? {
        get { settings.replicateReference }
        set { settings.replicateReference = newValue }
    }

    var replicateBackupChoice: AccountsChoice { accountsChoice }

    var replicateTargetsOff: Set<String> {
        get { Set(settings.replicateTargetsOff) }
        set { settings.replicateTargetsOff = newValue.sorted() }
    }

    /// The owner wants the whole uplink and downlink: Automatic sends the
    /// width a backup ramps up to (UploadParallelism.automaticCap), not the
    /// width it starts at, because Replicate has no climb of its own; a
    /// number chosen in Settings is sent as chosen.
    var replicateThreads: Int { settings.parallelUploadCap }

    var replicateBusyWith: String? {
        if isBackingUp { return "A backup" }
        if iCloud.isRunning { return "An iCloud import" }
        if isMessagesScanning { return "A Messages scan" }
        return nil
    }
}
