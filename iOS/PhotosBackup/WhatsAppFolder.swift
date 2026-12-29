import Foundation
import Observation
import PhotosBackupCore

/// The WhatsApp folder picked in Settings: kept as a bookmark, read off the
/// main thread and counted. Nothing from it is uploaded yet.
@MainActor
@Observable
final class WhatsAppFolderModel {
    private(set) var hasFolder: Bool
    private(set) var status: WhatsAppFolderStatus?
    /// Nil in fixture mode, which reads and writes nothing of the person's.
    @ObservationIgnored private let bookmark: WhatsAppFolderBookmark?
    @ObservationIgnored private var reading: Task<WhatsAppFolderStatus, Never>?
    @ObservationIgnored private var restored = false

    init(defaults: UserDefaults?) {
        bookmark = defaults.map { WhatsAppFolderBookmark(defaults: $0) }
        hasFolder = bookmark?.isSet ?? false
    }

    /// The remembered folder, read once a launch without asking for it again.
    func restore() {
        guard !restored, let bookmark else { return }
        restored = true
        do {
            if let folder = try bookmark.resolve() { read(folder) }
        } catch {
            status = .unreadable
        }
    }

    func choose(_ folder: URL) {
        restored = true
        // The picker's URL can be bookmarked only while access is started.
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        var kept = true
        do {
            try bookmark?.save(folder)
        } catch {
            // An earlier folder must not come back at the next launch.
            bookmark?.forget()
            kept = false
        }
        hasFolder = bookmark?.isSet ?? false
        read(folder, kept: kept)
    }

    func pickFailed() {
        status = .unreadable
    }

    func forget() {
        reading?.cancel()
        bookmark?.forget()
        hasFolder = false
        status = nil
    }

    private func read(_ folder: URL, kept: Bool = true) {
        reading?.cancel()
        status = .reading
        // Started here, so it is held before the caller lets go of its own.
        let accessing = folder.startAccessingSecurityScopedResource()
        let work = Task.detached(priority: .userInitiated) {
            defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
            return Self.count(folder)
        }
        reading = work
        Task {
            let counted = await work.value
            guard !work.isCancelled else { return }
            status = kept ? counted : .notKept
        }
    }

    /// Logs counts and the kind of a failure, never a path or a chat.
    private nonisolated static func count(_ folder: URL) -> WhatsAppFolderStatus {
        let started = Date()
        do {
            let report = try WhatsAppMediaReader(picked: folder).scan()
            let skipped = report.skipped
            Log.photos.notice("""
            WhatsApp folder read in \(Int(Date().timeIntervalSince(started))) s: \(report.items.count) items, \
            \(report.chats.count) chats; skipped: \(skipped.noLocalFile) without a file, \(skipped.sticker) stickers, \
            \(skipped.otherType) of another type, \(skipped.outsideFolder) outside, \(skipped.unreadable) unreadable
            """)
            return WhatsAppFolderStatus(report: report)
        } catch {
            let kind = (error as? WhatsAppReadError).map { "\($0)" } ?? "other"
            Log.photos.error("WhatsApp folder not read: \(kind, privacy: .public)")
            return WhatsAppFolderStatus(error: error)
        }
    }
}
