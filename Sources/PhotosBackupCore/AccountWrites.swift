import Foundation

/// Says that a helper is about to be asked to write to a Google account, so
/// a Replicate plan made before it is dropped. Said where a request leaves the
/// app: by the Mac's `BridgeChild.send` for gpmc (each BridgeProcess and
/// BridgeSession request) and `ICloudSource.send` for the iCloud helper, and by
/// `AnnouncedUploader` around the native client, which only the iOS app uses.
@MainActor
public enum AccountWrites {
    public static let starting = Notification.Name("PhotosBackup.accountWriteStarting")

    /// The gpmc commands that write nothing, and Replicate's own apply. A
    /// command not listed here counts as a write.
    private static let unannounced: Set<String> = [
        "serve", "version", "check-auth", "verify-original", "snapshot", "replicate-plan", "replicate-apply",
    ]

    public static func sending(gpmc command: String) {
        if !unannounced.contains(command) { announce() }
    }

    public static func announce() {
        NotificationCenter.default.post(name: starting, object: nil)
    }
}
