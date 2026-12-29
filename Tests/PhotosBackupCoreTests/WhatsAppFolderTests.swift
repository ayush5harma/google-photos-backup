import Foundation
import Testing
@testable import PhotosBackupCore

@Suite struct WhatsAppFolderTests {
    private func store(_ body: (UserDefaults, URL) throws -> Void) throws {
        let suite = "whatsapp-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try body(defaults, root)
    }

    @Test func remembersAFolderAcrossStoresAndForgetsIt() throws {
        try store { defaults, root in
            let folder = root.appendingPathComponent("folder", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let bookmark = WhatsAppFolderBookmark(defaults: defaults)
            #expect(!bookmark.isSet)
            #expect(try bookmark.resolve() == nil)

            try bookmark.save(folder)
            let relaunched = WhatsAppFolderBookmark(defaults: defaults)
            #expect(relaunched.isSet)
            #expect(try relaunched.resolve()?.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path)

            relaunched.forget()
            #expect(!bookmark.isSet)
            #expect(try bookmark.resolve() == nil)
        }
    }

    @Test func aStaleBookmarkIsSavedAgain() throws {
        try store { defaults, root in
            var saved = 0
            var stale = true
            let bookmark = WhatsAppFolderBookmark(
                defaults: defaults,
                make: { _ in saved += 1; return Data("bookmark \(saved)".utf8) },
                open: { _ in (root, stale) })
            try bookmark.save(root)
            #expect(try bookmark.resolve() == root)
            #expect(saved == 2)
            stale = false
            #expect(try bookmark.resolve() == root)
            #expect(saved == 2)
        }
    }

    @Test func aBookmarkThatNoLongerResolvesThrowsAndStaysToBeForgotten() throws {
        try store { defaults, root in
            let folder = root.appendingPathComponent("gone", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let bookmark = WhatsAppFolderBookmark(defaults: defaults)
            try bookmark.save(folder)
            try FileManager.default.removeItem(at: folder)
            #expect(throws: (any Error).self) { try bookmark.resolve() }
            #expect(bookmark.isSet)
        }
    }

    @Test func theStatusLineCountsInPlainWords() {
        #expect(WhatsAppFolderStatus.reading.text == "Reading the folder…")
        #expect(WhatsAppFolderStatus.read(items: 0, chats: 0).text == "0 photos and videos in 0 chats")
        #expect(WhatsAppFolderStatus.read(items: 1, chats: 1).text == "1 photo or video in 1 chat")
        #expect(WhatsAppFolderStatus.read(items: 3_120, chats: 2).text == "\(3_120.formatted()) photos and videos in 2 chats")
    }

    @Test func theStatusLineNamesEachError() {
        #expect(WhatsAppFolderStatus(error: WhatsAppReadError.noData).text == "This folder has no WhatsApp data")
        #expect(WhatsAppFolderStatus(error: WhatsAppReadError.unreadable).text == "Photos Backup cannot read this folder")
        #expect(WhatsAppFolderStatus(error: WhatsAppReadError.databaseUnreadable).text
            == "Photos Backup cannot read the WhatsApp database in this folder")
        #expect(WhatsAppFolderStatus.notKept.text == "Photos Backup cannot keep access to this folder")
        // Any other failure is said without its text, which can hold a path.
        #expect(WhatsAppFolderStatus(error: CocoaError(.fileReadNoPermission)) == .unreadable)
    }

    @Test func theStatusOfAReadCountsOnlyChatsWithSomethingToSend() throws {
        let fixture = try WhatsAppFixture()
        let first = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        let second = try fixture.chat("Chat B", jid: "15550101@s.whatsapp.net")
        try fixture.media(chat: first, path: "Media/a/one.jpg")
        try fixture.media(chat: second, path: nil)
        try fixture.file("Media/a/one.jpg", "one")
        #expect(WhatsAppFolderStatus(report: try fixture.scan()) == .read(items: 1, chats: 1))
    }

    @Test func filesThatAreThereButCannotBeOpenedAreNotReportedAsNone() throws {
        let fixture = try WhatsAppFixture()
        let chat = try fixture.chat("Chat A", jid: "15550100@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/a/one.jpg")
        let file = try fixture.file("Media/a/one.jpg", "one")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        let report = try fixture.scan()
        #expect(report.skipped == WhatsAppSkips(unreadable: 1))
        #expect(WhatsAppFolderStatus(report: report) == .unreadable)
    }
}
