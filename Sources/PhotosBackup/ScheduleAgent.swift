import AppKit
import Observation
import PhotosBackupCore
import ServiceManagement

/// What "When" is measured against, in the app's settings domain, where the
/// app and the agent's check both read it. Its own keys: writing them must not
/// run the settings' didSet, and clearing the activity must not make a backup due.
enum ScheduleStore {
    private static let marksKey = "scheduleMarks"
    private static let openedKey = "scheduleAgentOpened"
    private static let registeredKey = "scheduleAgentRegistered"

    static var marks: ScheduleMarks {
        get {
            AppEnvironment.defaults.data(forKey: marksKey)
                .flatMap { try? JSONDecoder().decode(ScheduleMarks.self, from: $0) } ?? ScheduleMarks()
        }
        set { AppEnvironment.defaults.set(try? JSONEncoder().encode(newValue), forKey: marksKey) }
    }

    /// When the check last opened the app.
    static var lastOpened: Date? {
        get { AppEnvironment.defaults.object(forKey: openedKey) as? Date }
        set { AppEnvironment.defaults.set(newValue, forKey: openedKey) }
    }

    /// The build and place the agent was last registered from.
    static var registeredFrom: String? {
        get { AppEnvironment.defaults.string(forKey: registeredKey) }
        set { AppEnvironment.defaults.set(newValue, forKey: registeredKey) }
    }
}

/// The LaunchAgent in the bundle, registered through SMAppService, so macOS
/// lists it under the app's name and it is the person's to switch off. Apple's
/// "SMAppService" (read 2026-12-28) has apps for macOS 13 and later keep their
/// agents in the bundle rather than write into ~/Library/LaunchAgents.
@MainActor
@Observable
final class ScheduleAgent {
    static let shared = ScheduleAgent()

    enum State: Equatable {
        /// No timed choice asks for it.
        case off
        case registered
        /// Switched off in Login Items: only the person can turn it back on.
        case requiresApproval
        /// The app is on its disk image or a temporary copy of it.
        case notInstalled
        case failed(String)
        /// Not the installed app (a debug binary, a test or screenshot run).
        case unavailable
    }

    private(set) var state: State = .off
    @ObservationIgnored private var work: Task<Void, Never>?

    /// 2026-12-28: switched off for now, so nothing is registered and the
    /// check is never run by macOS. Two things come first. Registration has
    /// never run with launchd: releases were ad-hoc signed then, and whether
    /// SMAppService takes that, and what an in-app update or the Trash leave
    /// behind, is unproven. And review found that the check, which knows no
    /// network or power condition, would open a quit app again every hour
    /// while a metered network held the due backup, each opening asking
    /// Google about every account. Turn on only after both are settled.
    static let isReleased = false

    /// Only the real app registers anything with launchd: never a test, an
    /// end-to-end or screenshot run, or a bare binary.
    static var isAvailable: Bool {
        guard isReleased else { return false }
        #if DEBUG
        if Snapshots.isRequested || AppEnvironment.isSandboxed { return false }
        #endif
        return Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.bundleIdentifier == "io.github.ayush5harma.PhotosBackup"
            && Bundle.main.object(forInfoDictionaryKey: "PhotosBackupE2ECopy") == nil
    }

    static var service: SMAppService { SMAppService.agent(plistName: ScheduledStart.plistName) }

    /// Changes are applied one after another: two quick ones must not leave
    /// the older one last.
    func sync(wanted: Bool) {
        guard Self.isAvailable else {
            state = .unavailable
            return
        }
        let previous = work
        work = Task {
            await previous?.value
            await apply(wanted: wanted)
        }
    }

    private func apply(wanted: Bool) async {
        let service = Self.service
        let registered = service.status == .enabled || service.status == .requiresApproval
        guard wanted else {
            if registered {
                do {
                    try await service.unregister()
                } catch {
                    // The check removes an agent no setting asks for.
                    state = .failed(error.localizedDescription)
                    return
                }
            }
            ScheduleStore.registeredFrom = nil
            state = .off
            return
        }
        let url = Bundle.main.bundleURL
        let readOnly = (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
        guard ScheduledStart.canRegister(bundlePath: url.path, readOnlyVolume: readOnly) else {
            state = .notInstalled
            return
        }
        // Registered again after an update or a move. SMAppService.h (read
        // 2026-12-28): once an app updates an agent's plist or executable it
        // "must be re-registered or it may not launch", unregistered first.
        let stamp = "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "") \(url.path)"
        do {
            if service.status == .enabled, ScheduleStore.registeredFrom != stamp { try await service.unregister() }
            if service.status != .enabled, service.status != .requiresApproval {
                try service.register()
                // Only what was registered just now: one switched off in Login
                // Items through an update is registered again once it is on.
                ScheduleStore.registeredFrom = stamp
            }
            state = Self.state(of: service.status)
        } catch {
            // register() throws for a job the person has switched off too.
            state = service.status == .requiresApproval ? .requiresApproval : .failed(error.localizedDescription)
        }
    }

    /// The person may have switched it in System Settings meanwhile.
    func refresh() {
        guard Self.isAvailable, state == .registered || state == .requiresApproval else { return }
        state = Self.state(of: Self.service.status)
    }

    private static func state(of status: SMAppService.Status) -> State {
        switch status {
        case .enabled: .registered
        case .requiresApproval: .requiresApproval
        case .notRegistered: .off
        case .notFound: .failed("macOS does not find it in the app")
        @unknown default: .off
        }
    }
}

/// The agent's quarter-hourly check, run in a process of its own that never
/// becomes the app: it opens the app, in the background, only for a due backup.
enum ScheduledCheck {
    static func run() {
        #if DEBUG
        E2EHooks.refuseUnsandboxedCopy()
        #endif
        let settings = BackupSettings.load()
        var marks = ScheduleStore.marks
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppEnvironment.bundleID)
            .contains { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        // A running app keeps the marks itself.
        if !running, settings.automatic, settings.schedule.waitsForATime {
            marks.keep(settings.schedule, now: Date())
            ScheduleStore.marks = marks
        }
        let wake = ScheduledStart.Wake(automatic: settings.automatic, schedule: settings.schedule,
                                       onboardingCompleted: settings.onboardingCompleted, bundlePath: Bundle.main.bundlePath,
                                       appRunning: running, marks: marks, lastOpened: ScheduleStore.lastOpened)
        let action = ScheduledStart.action(wake, now: Date())
        #if DEBUG
        // A sandboxed run says what it would do and does nothing outside it.
        if AppEnvironment.isSandboxed {
            print("scheduled check: \(action)")
            return
        }
        #endif
        switch action {
        case .openApp:
            ScheduleStore.lastOpened = Date()
            // Written before this process ends.
            AppEnvironment.defaults.synchronize()
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            // -g: not brought to the front; -j: hidden.
            open.arguments = ["-g", "-j", "-a", Bundle.main.bundlePath, "--args", ScheduledStart.openedArgument]
            if (try? open.run()) != nil { open.waitUntilExit() }
        case .remove:
            // Also reached by an app moved to the Trash: its job goes with it.
            try? SMAppService.agent(plistName: ScheduledStart.plistName).unregister()
        case .nothing:
            break
        }
    }
}
