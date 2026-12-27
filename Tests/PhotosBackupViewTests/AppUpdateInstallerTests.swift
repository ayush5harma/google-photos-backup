import Foundation
import PhotosBackupCore
import Testing
@testable import PhotosBackup

/// The installer against real disk images made the way
/// scripts/package-release.sh makes them, in a folder of its own. Nothing
/// outside that folder is touched: the Trash is a folder inside it.
@Suite(.serialized) struct AppUpdateInstallerTests {
    private let root: URL
    private let trashFolder: URL
    let installed: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("gpb-update-tests-\(UUID().uuidString)", isDirectory: true)
        trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
        installed = root.appendingPathComponent("Applications/Photos Backup.app", isDirectory: true)
        try FileManager.default.createDirectory(at: trashFolder, withIntermediateDirectories: true)
        try Self.makeApp(at: installed, version: "0.6.4", marker: "old")
    }

    // MARK: Fixtures

    private static func makeApp(at bundle: URL, version: String, identifier: String = AppUpdateInstaller.bundleIdentifier,
                                marker: String, sign: Bool = true, thin: String? = nil) throws {
        let macOS = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        // A real Mach-O for both architectures, so the architecture check has something to read.
        let executable = macOS.appendingPathComponent("PhotosBackup")
        if let thin {
            let result = try AppUpdateInstaller.run("/usr/bin/lipo", ["/usr/bin/true", "-thin", thin, "-output", executable.path])
            #expect(result.status == 0, "lipo: \(result.errorLine)")
        } else {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        }
        let info: [String: Any] = [
            "CFBundleIdentifier": identifier, "CFBundleExecutable": "PhotosBackup", "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version, "CFBundleVersion": version, "CFBundleName": "Photos Backup",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let resources = bundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data(marker.utf8).write(to: resources.appendingPathComponent("marker.txt"))
        if sign {
            let result = try AppUpdateInstaller.run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", identifier, bundle.path])
            #expect(result.status == 0, "codesign: \(result.errorLine)")
        }
    }

    /// An image holding `Photos Backup.app` (or nothing, for `version` nil).
    func makeImage(version: String?, identifier: String = AppUpdateInstaller.bundleIdentifier, sign: Bool = true,
                           tamper: Bool = false, thin: String? = nil) throws -> (file: URL, asset: AppUpdateAsset) {
        let source = root.appendingPathComponent("image-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        if let version {
            let app = source.appendingPathComponent(AppUpdateInstaller.appName, isDirectory: true)
            try Self.makeApp(at: app, version: version, identifier: identifier, marker: "new", sign: sign, thin: thin)
            if tamper { try Data("changed after signing".utf8).write(to: app.appendingPathComponent("Contents/Resources/marker.txt")) }
        } else {
            try Data("no app here".utf8).write(to: source.appendingPathComponent("README.txt"))
        }
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("Applications"), withDestinationURL: URL(fileURLWithPath: "/Applications"))
        let file = root.appendingPathComponent("image-\(UUID().uuidString).dmg")
        let made = try AppUpdateInstaller.run("/usr/bin/hdiutil", ["create", "-ov", "-volname", "Photos Backup", "-srcfolder", source.path, "-fs", "HFS+", "-format", "UDZO", file.path])
        #expect(made.status == 0, "hdiutil create: \(made.errorLine)")
        let asset = AppUpdateAsset(url: URL(string: "https://github.com/example/image.dmg")!, sha256: try AppUpdateInstaller.sha256(of: file))
        return (file, asset)
    }

    /// The installer with the download replaced by a copy of `file` and the
    /// Trash replaced by a folder; the signature check is the real codesign.
    func installer(serving file: URL, trashFails: Bool = false) -> AppUpdateInstaller {
        var installer = AppUpdateInstaller()
        let root = root, trashFolder = trashFolder
        installer.fetch = { _, progress in
            progress(0.5)
            let copy = root.appendingPathComponent("download-\(UUID().uuidString).dmg")
            try FileManager.default.copyItem(at: file, to: copy)
            try Data("{}".utf8).write(to: AppUpdateFiles.record(for: copy))
            return copy
        }
        installer.trash = { bundle in
            if trashFails { throw CocoaError(.fileWriteNoPermission) }
            let destination = trashFolder.appendingPathComponent("\(UUID().uuidString)-\(bundle.lastPathComponent)", isDirectory: true)
            try FileManager.default.moveItem(at: bundle, to: destination)
            return destination
        }
        return installer
    }

    func version(of bundle: URL) -> String? {
        let data = try? Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
        let info = data.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
        return info?["CFBundleShortVersionString"] as? String
    }

    private func marker(of bundle: URL) -> String? {
        try? String(contentsOf: bundle.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8)
    }

    private func downloaded() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("download-") }
    }

    private func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path).filter { $0 != installed.lastPathComponent }
    }

    private func trashed() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: trashFolder.path)
    }

    private func mountedTestImages() throws -> String {
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["info"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return text.split(separator: "\n").filter { $0.contains(root.lastPathComponent) }.joined(separator: "\n")
    }

    private func expectUnchanged() throws {
        #expect(version(of: installed) == "0.6.4")
        #expect(marker(of: installed) == "old")
        #expect(try leftovers().isEmpty)
        #expect(try trashed().isEmpty)
    }

    // MARK: Tests

    @Test func aGoodImageReplacesTheAppAndTheOldOneGoesToTheTrash() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try makeImage(version: "0.7.0")
        // What an update that was cut off leaves beside the app.
        let stale = installed.deletingLastPathComponent().appendingPathComponent("\(AppUpdateInstaller.workPrefix)cut-off/Photos Backup.app", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        let steps = Steps()
        try await installer(serving: image.file).install(version: "0.7.0", asset: image.asset, replacing: installed) { steps.add($0) }

        #expect(version(of: installed) == "0.7.0")
        #expect(marker(of: installed) == "new")
        #expect(try AppUpdateInstaller.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", installed.path]).status == 0)
        let old = try trashed()
        #expect(old.count == 1)
        #expect(version(of: trashFolder.appendingPathComponent(old[0])) == "0.6.4")
        #expect(try leftovers().isEmpty, "the work folder beside the app is removed")
        #expect(try mountedTestImages().isEmpty, "the image is unmounted")
        #expect(steps.all == [.downloading(0), .downloading(0.5), .verifying, .installing])
        let downloads = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("download-") }
        #expect(downloads.isEmpty, "the downloaded image and its record are removed")
    }

    @Test func aDownloadThatDoesNotMatchItsChecksumChangesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try makeImage(version: "0.7.0")
        let wrong = AppUpdateAsset(url: image.asset.url, sha256: String(repeating: "0", count: 64))
        await #expect(throws: AppUpdateFailure.hashMismatch(expected: wrong.sha256, actual: image.asset.sha256)) {
            try await installer(serving: image.file).install(version: "0.7.0", asset: wrong, replacing: installed)
        }
        try expectUnchanged()
        #expect(try downloaded().isEmpty, "a mismatch deletes the file and its record")
    }

    @Test func anImageHoldingAnotherAppOrVersionOrNoAppChangesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let other = try makeImage(version: "0.7.0", identifier: "com.example.other")
        await #expect(throws: AppUpdateFailure.wrongApp("com.example.other")) {
            try await installer(serving: other.file).install(version: "0.7.0", asset: other.asset, replacing: installed)
        }
        let older = try makeImage(version: "0.6.9")
        await #expect(throws: AppUpdateFailure.wrongVersion(expected: "0.7.0", found: "0.6.9")) {
            try await installer(serving: older.file).install(version: "0.7.0", asset: older.asset, replacing: installed)
        }
        let empty = try makeImage(version: nil)
        await #expect(throws: AppUpdateFailure.imageFailed("it holds no Photos Backup.app")) {
            try await installer(serving: empty.file).install(version: "0.7.0", asset: empty.asset, replacing: installed)
        }
        try expectUnchanged()
        #expect(try mountedTestImages().isEmpty)
    }

    @Test func aFileThatIsNotADiskImageChangesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("not-an-image.dmg")
        try Data("<html>Not Found</html>".utf8).write(to: file)
        let asset = AppUpdateAsset(url: URL(string: "https://github.com/example/image.dmg")!, sha256: try AppUpdateInstaller.sha256(of: file))
        do {
            try await installer(serving: file).install(version: "0.7.0", asset: asset, replacing: installed)
            Issue.record("expected the image to be refused")
        } catch let failure as AppUpdateFailure {
            guard case .imageFailed = failure else {
                Issue.record("expected imageFailed, got \(failure)")
                return
            }
        }
        try expectUnchanged()
    }

    @Test func anUnsignedOrTamperedAppIsRefusedByTheRealSignatureCheck() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for image in [try makeImage(version: "0.7.0", sign: false), try makeImage(version: "0.7.0", tamper: true)] {
            do {
                try await installer(serving: image.file).install(version: "0.7.0", asset: image.asset, replacing: installed)
                Issue.record("expected the signature to be refused")
            } catch let failure as AppUpdateFailure {
                guard case .signatureInvalid = failure else {
                    Issue.record("expected signatureInvalid, got \(failure)")
                    continue
                }
            }
        }
        try expectUnchanged()
    }

    @Test func anImageForTheOtherArchitectureIsRefused() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        // An Intel-only app offered to an Apple silicon copy, and a name no check knows.
        let intel = try makeImage(version: "0.7.0", thin: "x86_64")
        for architecture in ["arm64", "ppc"] {
            var installer = installer(serving: intel.file)
            installer.architecture = architecture
            await #expect(throws: AppUpdateFailure.wrongArchitecture(architecture)) {
                try await installer.install(version: "0.7.0", asset: intel.asset, replacing: installed)
            }
        }
        try expectUnchanged()
    }

    @Test func aBackupThatStartedDuringTheDownloadStopsTheSwap() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try makeImage(version: "0.7.0")
        await #expect(throws: AppUpdateFailure.backupStarted) {
            try await installer(serving: image.file).install(version: "0.7.0", asset: image.asset, replacing: installed, stillIdle: { false })
        }
        try expectUnchanged()
        #expect(try downloaded().count == 2, "kept with its record, so the next Update does not download it again")
    }

    @Test func whenTheOldVersionCannotBeMovedNothingChanges() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try makeImage(version: "0.7.0")
        do {
            try await installer(serving: image.file, trashFails: true).install(version: "0.7.0", asset: image.asset, replacing: installed)
            Issue.record("expected the replace to fail")
        } catch let failure as AppUpdateFailure {
            guard case .replaceFailed = failure else {
                Issue.record("expected replaceFailed, got \(failure)")
                return
            }
        }
        try expectUnchanged()
    }

    @Test func whatCannotBeReplacedIsRefusedBeforeAnyDownload() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: AppUpdateFailure.notAnAppBundle("/usr/bin")) { try AppUpdateInstaller.checkReplaceable(URL(fileURLWithPath: "/usr/bin")) }
        #expect(throws: AppUpdateFailure.translocated) {
            try AppUpdateInstaller.checkReplaceable(URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/1234/d/Photos Backup.app"))
        }
        #expect(throws: AppUpdateFailure.folderNotWritable("/System/Applications")) {
            try AppUpdateInstaller.checkReplaceable(URL(fileURLWithPath: "/System/Applications/Photos Backup.app"))
        }
        let fetched = Steps()
        var installer = AppUpdateInstaller()
        installer.fetch = { _, _ in
            fetched.add(.verifying)
            throw CocoaError(.fileNoSuchFile)
        }
        let asset = AppUpdateAsset(url: URL(string: "https://github.com/example/image.dmg")!, sha256: String(repeating: "0", count: 64))
        await #expect(throws: AppUpdateFailure.notAnAppBundle("/usr/bin")) {
            try await installer.install(version: "0.7.0", asset: asset, replacing: URL(fileURLWithPath: "/usr/bin"))
        }
        #expect(fetched.all.isEmpty)
    }
}

private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [AppUpdateInstaller.Step] = []
    func add(_ step: AppUpdateInstaller.Step) { lock.withLock { steps.append(step) } }
    var all: [AppUpdateInstaller.Step] { lock.withLock { steps } }
}
