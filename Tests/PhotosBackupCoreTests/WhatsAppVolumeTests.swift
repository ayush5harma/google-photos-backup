#if os(macOS)
import Foundation
import Testing
@testable import PhotosBackupCore

/// A tiny disk image of the test's own, for what only a real volume shows.
private struct DiskImage {
    let name = "WA-\(UUID().uuidString.prefix(8))"
    let file: URL
    let mount: URL

    init(in root: URL) throws {
        file = root.appendingPathComponent("image.dmg")
        mount = root.appendingPathComponent("volume", isDirectory: true)
        try Self.hdiutil("create", "-quiet", "-size", "2m", "-fs", "HFS+", "-volname", name, file.path)
        try Self.hdiutil("attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, file.path)
    }

    func detach() { try? Self.hdiutil("detach", "-quiet", "-force", mount.path) }

    /// Also where macOS would have mounted it by itself.
    func remove() {
        detach()
        if FileManager.default.fileExists(atPath: "/Volumes/\(name)") {
            try? Self.hdiutil("detach", "-quiet", "-force", "/Volumes/\(name)")
        }
    }

    private static func hdiutil(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
    }
}

@Suite(.serialized) struct WhatsAppVolumeTests {
    private let fixture: WhatsAppFixture

    init() throws { fixture = try WhatsAppFixture() }

    /// Finding the saved folder must not mount a volume, which for a network
    /// one that is away can show a login window.
    @Test func aFolderOnAVolumeThatIsAwayIsNotMountedToFindOut() throws {
        let image = try DiskImage(in: fixture.root)
        defer { image.remove() }
        let folder = image.mount.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "wa-volume-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let bookmark = WhatsAppFolderBookmark(defaults: try #require(UserDefaults(suiteName: suite)))
        try bookmark.save(folder)
        image.detach()

        #expect(throws: (any Error).self) { try bookmark.resolve() }
        #expect(!FileManager.default.fileExists(atPath: "/Volumes/\(image.name)"))
    }

    @Test func aFullDiskIsReportedAsAFullDisk() throws {
        let chat = try fixture.chat("Chat A", jid: "a@s.whatsapp.net")
        try fixture.media(chat: chat, path: "Media/a/1.jpg")
        try fixture.file("Media/a/1.jpg", String(repeating: "x", count: 3_000_000))
        let item = try #require(try fixture.scan().items.first)
        let image = try DiskImage(in: fixture.root)
        defer { image.remove() }
        #expect(throws: WhatsAppCopyError.diskFull) { try item.stagedCopy(in: image.mount) }
    }
}
#endif
