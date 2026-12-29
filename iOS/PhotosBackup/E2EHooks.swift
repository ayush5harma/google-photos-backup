import Foundation
import PhotosBackupCore
#if DEBUG
import Photos
import UIKit
#endif

extension AppEnvironment {
    /// Google, except in a debug build given PHOTOS_BACKUP_GOOGLE_ENDPOINT
    /// (scripts/ios-e2e.sh points it at Tests/E2E/fake_google_photos.py).
    static let googleEndpoints: GooglePhotosEndpoints = {
        #if DEBUG
        if let base = E2EHooks.value("PHOTOS_BACKUP_GOOGLE_ENDPOINT").flatMap(URL.init(string:)) { return .local(base) }
        #endif
        return .google
    }()
}

#if DEBUG
/// Debug builds only, and compiled out of Release (scripts/ios-e2e.sh and
/// the report check the Release binary for these names): the end-to-end run
/// against the fake Google.
///
/// - PHOTOS_BACKUP_E2E_ACCOUNT=<email> signs in an account with a synthetic
///   credential built by GoogleSignIn.credential (never a real token; the
///   fake accepts any) and skips the welcome guide.
/// - PHOTOS_BACKUP_E2E_ALBUM=<name> makes that album from every photo in the
///   simulator's library if it is missing, and selects it.
/// - PHOTOS_BACKUP_E2E_ALBUM_ADD=1 first adds to that album every photo not
///   in it, as someone filling an album that is already in Google Photos.
/// - PHOTOS_BACKUP_E2E_RUN=1 starts a backup once the above are done.
/// - PHOTOS_BACKUP_E2E_HELD=add|skip answers every held album addition with
///   what the banner's buttons call.
/// - PHOTOS_BACKUP_E2E_PICK=<n> turns automatic backups off and runs Choose
///   Photos on the n newest photos and one item PhotoKit cannot see, with a
///   made-up file standing in for the picker's copy (the system picker itself
///   cannot be driven by simctl).
/// - PHOTOS_BACKUP_E2E_BACKGROUND_TASK=1|refresh, PHOTOS_BACKUP_E2E_SCHEDULE=
///   <word> (BackupSchedule as stored) and PHOTOS_BACKUP_E2E_SHORTCUT=1 act
///   from App.init (simulateLaunchIfAsked).
/// - PHOTOS_BACKUP_E2E_QUIET=1 keeps the launch itself from starting a run,
///   so that what the stand-in task does is all that happens.
/// - PHOTOS_BACKUP_E2E_EXPIRE_AFTER=<seconds> has the stand-in task's time
///   taken back that long after it was handed over.
/// - PHOTOS_BACKUP_E2E_JOIN=1 starts Back Up Now before the intent, and
///   PHOTOS_BACKUP_E2E_STOP=1 taps Stop after its answer.
/// - PHOTOS_BACKUP_E2E_NETWORK=stale-wifi|stale-cellular has the intent wake
///   the app remembering that network while the path is now the other one.
/// - PHOTOS_BACKUP_E2E_NO_CREDENTIAL=1 leaves no account a run can use.
/// - PHOTOS_BACKUP_E2E_WHATSAPP=<folder> turns "Mirror albums" off, picks that
///   made-up WhatsApp folder (the system picker cannot be driven by simctl)
///   and turns on every chat whose name does not say "Off".
/// - PHOTOS_BACKUP_E2E_WHATSAPP_ARCHIVE=off|on moves "Archive after adding to
///   the album".
/// - PHOTOS_BACKUP_E2E_REPLICATE=1 drives the Replicate engine inside the app
///   (Engine/E2EReplicateHook.swift) and nothing else.
@MainActor
enum E2EHooks {
    nonisolated static func value(_ name: String) -> String? {
        guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else { return nil }
        return value
    }

    /// True when a hook took over the launch (no welcome guide, its own run).
    static func apply(to model: AppModel) async -> Bool {
        if value("PHOTOS_BACKUP_E2E_REPLICATE") == "1" {
            await replicate()
            return true
        }
        // The intent's run must be the only one this launch starts.
        if value("PHOTOS_BACKUP_E2E_SHORTCUT") == "1" || value("PHOTOS_BACKUP_E2E_QUIET") == "1" { return true }
        let email = value("PHOTOS_BACKUP_E2E_ACCOUNT")
        let album = value("PHOTOS_BACKUP_E2E_ALBUM")
        let run = value("PHOTOS_BACKUP_E2E_RUN") == "1"
        let held = value("PHOTOS_BACKUP_E2E_HELD")
        let pick = value("PHOTOS_BACKUP_E2E_PICK").flatMap(Int.init)
        guard email != nil || album != nil || run || held != nil || pick != nil else { return false }
        if pick != nil { model.settings.automatic = false }
        if let email {
            let account = GoogleSignIn.Account(email: email, masterToken: "aas_et/e2e-synthetic-not-a-token")
            model.signInForTesting(credential: GoogleSignIn.credential(for: account, androidID: GoogleSignIn.newAndroidID()), email: email)
            model.settings.onboardingCompleted = true
            model.showingOnboarding = false
        }
        // The script grants Photos access with `simctl privacy`; on a freshly
        // booted iOS 26.2 simulator on CI that grant did not take, and the
        // album step then sat behind the system's access prompt until the
        // run timed out (2026-11-26). Saying what access the app sees, and
        // not waiting on a prompt, lets the script grant again and relaunch.
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        model.log(.app, "E2E: Photos access \(Self.name(of: access))", problem: access != .authorized)
        guard access == .authorized else { return true }
        if let album {
            do {
                let id = try await ensureAlbum(named: album)
                if value("PHOTOS_BACKUP_E2E_ALBUM_ADD") == "1" { try await fill(albumID: id) }
                await model.reloadAlbums()
                model.selectForTesting(albumID: id)
            } catch {
                model.log(.app, "E2E: could not make the album (\(error.localizedDescription))", problem: true)
            }
        }
        if let archive = value("PHOTOS_BACKUP_E2E_WHATSAPP_ARCHIVE") { model.whatsApp.archiveFiled(archive == "on") }
        if let folder = value("PHOTOS_BACKUP_E2E_WHATSAPP") { await chooseWhatsApp(folder, in: model) }
        if run { model.backUpNow(to: .chosen, trigger: .automation) }
        if let held {
            for notice in model.heldAlbumAdds {
                if held == "add" { model.addHeldPhotos(notice) } else { model.skipHeldPhotos(notice) }
            }
        }
        if let pick { await choose(newest: pick, in: model) }
        return true
    }

    private static func chooseWhatsApp(_ path: String, in model: AppModel) async {
        model.settings.mirrorAlbums = false
        _ = await model.whatsApp.choose(URL(fileURLWithPath: path, isDirectory: true)).value
        let keys = model.whatsApp.chats.filter { !$0.displayName.contains("Off") }.map(\.key)
        model.whatsApp.set(keys, on: true)
    }

    private static func choose(newest count: Int, in model: AppModel) async {
        let unseen = "e2e-unseen/L0/001"
        var assetIDs: [String] = []
        PHAsset.fetchAssets(with: PhotoLibrary.listing).enumerateObjects { asset, index, stop in
            assetIDs.append(asset.localIdentifier)
            if assetIDs.count == count { stop.pointee = true }
        }
        await model.backUpChosen(assetIDs + [unseen]) { id in
            guard id == unseen else { return nil }
            let folder = PickedFile.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("IMG_E2E_PICK.jpg")
            let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48)).jpegData(withCompressionQuality: 0.9) { context in
                UIColor.magenta.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
            }
            try image.write(to: url)
            return url
        }
    }

    private static func fill(albumID: String) async throws {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject else { return }
        // Fetched before the change block (see ensureAlbum).
        var members = Set<String>()
        PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in members.insert(asset.localIdentifier) }
        var missing: [PHAsset] = []
        PHAsset.fetchAssets(with: PhotoLibrary.listing).enumerateObjects { asset, _, _ in
            if !members.contains(asset.localIdentifier) { missing.append(asset) }
        }
        guard !missing.isEmpty else { return }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album)?.addAssets(missing as NSArray)
        }
    }

    /// What iOS does to the app without a scene, asked for from App.init:
    ///
    /// - PHOTOS_BACKUP_E2E_SCHEDULE sets "When" first, and the timeline says
    ///   how far out the next request would be asked for.
    /// - PHOTOS_BACKUP_E2E_BACKGROUND_TASK hands BackgroundCoordinator's
    ///   handler a stand-in task, as a cold launch for a BGProcessingTask
    ///   ("1") or a BGAppRefreshTask ("refresh") would (the simulator cannot
    ///   submit a real one). The task writes its completion to the timeline.
    /// - PHOTOS_BACKUP_E2E_SHORTCUT=1 runs the "Back Up Photos" intent's
    ///   perform and writes its answer.
    static func simulateLaunchIfAsked(_ model: AppModel) {
        let coordinator = BackgroundCoordinator.shared
        if let word = value("PHOTOS_BACKUP_E2E_SCHEDULE"),
           let schedule = try? JSONDecoder().decode([BackupSchedule].self, from: Data("[\"\(word)\"]".utf8)).first {
            model.settings.schedule = schedule
            if let date = coordinator.nextRequestDate {
                model.log(.app, "E2E: next background request in \(Int((date.timeIntervalSinceNow / 60).rounded())) min")
            }
        }
        switch value("PHOTOS_BACKUP_E2E_BACKGROUND_TASK") {
        case "1": hand(StandInTask()) { coordinator.handle($0) }
        case "refresh": hand(StandInTask()) { coordinator.handleRefresh($0) }
        default: break
        }
        if value("PHOTOS_BACKUP_E2E_SHORTCUT") == "1" {
            Task {
                if let stale = value("PHOTOS_BACKUP_E2E_NETWORK") { await remember(stale, in: model) }
                if value("PHOTOS_BACKUP_E2E_JOIN") == "1" { model.backUpNow(to: .chosen, trigger: .manual) }
                do {
                    let result = try await BackUpPhotosIntent().perform()
                    model.log(.app, "E2E: shortcut answered: \(result.value ?? "nothing")")
                } catch {
                    model.log(.app, "E2E: shortcut failed: \(error.localizedDescription)", problem: true)
                }
                if value("PHOTOS_BACKUP_E2E_STOP") == "1" { model.stop() }
            }
        }
    }

    private static func hand(_ task: StandInTask, to handler: (StandInTask) -> Void) {
        handler(task)
        guard let seconds = value("PHOTOS_BACKUP_E2E_EXPIRE_AFTER").flatMap(Int.init) else { return }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            task.expirationHandler?()
        }
    }

    /// The app as it wakes from suspension: what it last heard is `stale`.
    private static func remember(_ stale: String, in model: AppModel) async {
        // The real monitor's first word first, so that it cannot overwrite.
        for _ in 0..<50 where model.conditions.network == nil { try? await Task.sleep(for: .milliseconds(100)) }
        let wifi = NetworkConditions(online: true, expensive: false, constrained: false, interface: .wifi)
        let cellular = NetworkConditions(online: true, expensive: true, constrained: false, interface: .cellular)
        model.conditions.use(network: stale == "stale-wifi" ? wifi : cellular, power: model.conditions.power)
        model.conditions.reportForTesting = stale == "stale-wifi" ? cellular : wifi
    }

    private final class StandInTask: BackgroundProcessingTask {
        var expirationHandler: (() -> Void)?

        func setTaskCompleted(success: Bool) {
            MainActor.assumeIsolated {
                BackgroundCoordinator.shared.logForTesting("E2E: background task completed (success: \(success))")
            }
        }
    }

    private static func name(of status: PHAuthorizationStatus) -> String {
        switch status {
        case .authorized: "authorized"
        case .limited: "limited"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "not determined"
        @unknown default: "unknown"
        }
    }

    /// The album's local identifier, made from every photo and video in the
    /// library when no album of that name exists.
    private static func ensureAlbum(named name: String) async throws -> String {
        let existing = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        var found: String?
        existing.enumerateObjects { collection, _, stop in
            if collection.localizedTitle == name {
                found = collection.localIdentifier
                stop.pointee = true
            }
        }
        if let found { return found }
        // Fetched before the change block: PhotoKit answers a fetch inside one
        // with an empty, unauthorized result ("can trigger deadlock").
        let assets = PHAsset.fetchAssets(with: PhotoLibrary.listing)
        var created: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
            request.addAssets(assets)
            created = request.placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let created else { throw CocoaError(.featureUnsupported) }
        return created
    }
}

extension AppModel {
    /// The E2E hook's sign-in: the same path as a real one after the
    /// exchange (Keychain item, AccountLibrary adoption), with no network.
    func signInForTesting(credential: String, email: String) {
        connectForTesting(credential: credential, email: email)
    }

    func selectForTesting(albumID: String) {
        guard !state.selectedAlbumIDs.contains(albumID) else { return }
        state.selectedAlbumIDs.insert(albumID)
        saveState()
    }
}
#endif
