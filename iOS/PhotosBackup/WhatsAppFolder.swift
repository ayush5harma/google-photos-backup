import Foundation
import PhotosBackupCore

extension WhatsAppFolderModel {
    /// The app's folder model, logging to its own channel. Both nil in fixture
    /// mode, which reads and writes nothing of the person's.
    static func ofApp(defaults: UserDefaults?, directory: URL?) -> WhatsAppFolderModel {
        WhatsAppFolderModel(
            bookmark: defaults.map { WhatsAppFolderBookmark(defaults: $0) }, directory: directory,
            log: WhatsAppLog(note: { Log.photos.notice("\($0, privacy: .public)") },
                             failure: { Log.photos.error("\($0, privacy: .public)") }))
    }
}
