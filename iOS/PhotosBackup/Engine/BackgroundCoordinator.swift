import BackgroundTasks
import Foundation
import PhotosBackupCore
import UIKit

/// Keeps a backup going when the app is not in front, within what iOS
/// allows:
///
/// - A run the person started: on iOS 26 and later a continued-processing
///   task (BGContinuedProcessingTaskRequest), so it carries on with the
///   system's progress UI after they leave the app; earlier, a background
///   task (beginBackgroundTask) long enough to finish the commits in flight
///   and save.
/// - Automatic backups: a processing task (network required, external power
///   only with "Only while charging") that runs a pass and saves when iOS
///   takes the time back. It is asked for no earlier than "When" makes a
///   backup due, when the app goes to the background, when that setting or
///   "Only while charging" changes, and after every run. An app refresh task
///   is asked for with it, as a second chance: iOS runs processing tasks only
///   while the device is idle and ends them when someone picks it up (Apple,
///   "BGProcessingTask", read 2026-12-27), which it does not do to refresh
///   tasks; those get up to 30 seconds ("Choosing Background Strategies for
///   Your App"), so one sends only a backlog ShortWindow says fits.
///   A run iOS cuts off is owed again (ScheduleMarks.cutOff).
/// - The "Back Up Photos" action (runShortcut).
/// - The screen stays awake only during a run the person started, or a
///   Replicate, while the app is in front. Replicate gets no background time:
///   iOS suspends it with the app.
///
/// Task identifiers are read from Info.plist at run time: sideloading tools
/// re-sign the app under another bundle id and rewrite them (technique from
/// g8row/PhotosBackup, MIT: AutomaticBackupCoordinator and ContinuedBackup).
/// What the handlers need of a background task: a seam, so the debug E2E
/// hook can drive the same handlers (the simulator cannot submit a real
/// request: BGTaskScheduler answers "not available on this platform",
/// measured on the iOS 27.0 simulator, 2026-11-26).
protocol BackgroundProcessingTask: AnyObject {
    var expirationHandler: (() -> Void)? { get set }
    func setTaskCompleted(success: Bool)
}

extension BGProcessingTask: BackgroundProcessingTask {}
extension BGAppRefreshTask: BackgroundProcessingTask {}

@MainActor
final class BackgroundCoordinator: BackupRunObserver {
    static let shared = BackgroundCoordinator()

    /// The automatic backup's identifiers: the permitted ones without a
    /// wildcard, the refresh one told apart by its ending.
    let processingID: String?
    let refreshID: String?
    /// "<bundle id>.continued-backup." or whatever the installer rewrote it to.
    let continuedPrefix: String?

    private weak var model: AppModel?
    private var registered = false
    /// The background tasks iOS has open, each ended with the run.
    private var openTasks: [OpenTask] = []
    private struct OpenTask {
        let task: any BackgroundProcessingTask
        let isRefresh: Bool
    }
    /// How long the "Back Up Photos" action waits for its run: under the 30
    /// seconds iOS gives an intent in the background (Apple,
    /// "LongRunningIntent", read 2026-12-27). That protocol, which extends the
    /// time, is iOS 27 and not in the SDK of the Xcode 26.3 CI builds with.
    private static let shortcutWait: Duration = .seconds(25)
    /// What a WhatsApp read may take of a short turn, leaving most of it to
    /// send (not measured, 2026-12-29).
    private static let sizingRead: Duration = .seconds(10)
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var personStarted = false
    private var isActive = true
    private var continued: AnyObject?
    /// Short windows looking at what they may start.
    private var deciding = 0
    var isDeciding: Bool { deciding > 0 }

    init(info: [String: Any]? = Bundle.main.infoDictionary) {
        let permitted = info?["BGTaskSchedulerPermittedIdentifiers"] as? [String] ?? []
        processingID = permitted.first { !$0.hasSuffix("*") && !$0.hasSuffix(".refresh") }
        refreshID = permitted.first { $0.hasSuffix(".refresh") }
        continuedPrefix = permitted.first { $0.hasSuffix(".continued-backup.*") }.map { String($0.dropLast()) }
    }

    /// Before the app finishes launching, as BGTaskScheduler requires.
    func register() {
        guard !registered, let processingID else { return }
        // The main queue, so the handler can act at once: a hop through a
        // Task let the root view's own launch run start first (finding 1).
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: processingID, using: .main) { task in
            onMainNow {
                guard let task = task as? BGProcessingTask else { return task.setTaskCompleted(success: false) }
                BackgroundCoordinator.shared.handle(task)
            }
        }
        if !registered { Log.app.error("The background backup task could not be registered") }
        guard let refreshID else { return }
        let refresh = BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshID, using: .main) { task in
            onMainNow {
                guard let task = task as? BGAppRefreshTask else { return task.setTaskCompleted(success: false) }
                BackgroundCoordinator.shared.handleRefresh(task)
            }
        }
        if !refresh { Log.app.error("The background refresh task could not be registered") }
    }

    func attach(_ model: AppModel) {
        self.model = model
    }

    // MARK: - Scene

    func sceneChanged(active: Bool) {
        isActive = active
        updateIdleTimer()
        guard let model else { return }
        if active {
            endBackgroundTask()
            return
        }
        model.engine.saveNow()
        scheduleProcessing()
        if model.status.isActive, continued == nil { beginBackgroundTask() }
    }

    /// The next automatic backup in the background; iOS picks the moment.
    /// A request replaces the one already waiting under its identifier.
    /// - Parameter soon: ask for no earliest start; so is a timed backup that
    ///   is owed, or an automatic run that is still going.
    /// - Parameter fromTask: asked by a task as it starts, which keeps the
    ///   shortest wait: a wake that may start nothing must not ask for the
    ///   next one at once.
    func scheduleProcessing(soon: Bool = false, fromTask: Bool = false) {
        guard registered, let processingID, let model else { return }
        guard model.settings.automatic else {
            for id in [processingID, refreshID].compactMap({ $0 }) {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
            }
            return
        }
        guard model.hasAuthData else { return }
        let now = soon || model.scheduleMarks.wantsTimeNow(model.settings.schedule)
        let atOnce = fromTask ? Date().addingTimeInterval(BackupSchedule.shortestWait) : nil
        let earliest = now ? atOnce : requestDate(for: model)
        #if DEBUG
        if E2EHooks.value("PHOTOS_BACKUP_GOOGLE_ENDPOINT") != nil {
            let when = earliest.map { "in \(Int(($0.timeIntervalSinceNow / 60).rounded())) min" } ?? "now"
            model.log(.app, "E2E: processing asked for \(when)")
        }
        #endif
        let request = BGProcessingTaskRequest(identifier: processingID)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = model.settings.pauseOnBattery
        request.earliestBeginDate = earliest
        submit(request)
        guard let refreshID else { return }
        let refresh = BGAppRefreshTaskRequest(identifier: refreshID)
        refresh.earliestBeginDate = earliest
        submit(refresh)
    }

    private func requestDate(for model: AppModel) -> Date {
        model.keepScheduleSlot()
        let marks = model.scheduleMarks
        return model.settings.schedule.requestDate(after: Date(), lastRun: marks.lastRun, aimedAt: marks.aimedAt)
    }

    private func submit(_ request: BGTaskRequest) {
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Log.app.notice("The background backup could not be scheduled: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The time iOS gives belongs to a run: the one this starts, or one
    /// already going (a launch's, a person's), which the task then keeps
    /// open until it ends or iOS takes the time back. The next one is
    /// scheduled first, whatever happens after.
    func handle(_ task: any BackgroundProcessingTask) {
        scheduleProcessing(fromTask: true)
        let id = open(task, isRefresh: false)
        guard let model else {
            // Cannot happen since AppModel.init attaches itself; kept so a
            // task is never left open.
            Log.app.error("A background backup task arrived before the model existed")
            return complete(id, success: false)
        }
        // A run of picks takes no albums: the backup this task is for is
        // queued behind it.
        if model.status.isActive, !model.engine.takesOnlyPicks { return }
        if !model.status.isActive { model.conditions.distrustMemory() }
        // The network is asked afresh: a cold launch has not heard of it yet
        // (finding 6), and a warm one remembers where it fell asleep.
        // conditionsChanged may start the run meanwhile; the task owns it too.
        Task { @MainActor in
            // Not under a run of picks, which is reading the network now.
            if !model.status.isActive { await model.conditions.refreshNetwork() }
            // Expired while it was looking.
            guard self.isOpen(id) else { return }
            if !model.status.isActive || model.engine.takesOnlyPicks { model.backgroundRun() }
            if !model.status.isActive { self.complete(id, success: true) }
        }
    }

    /// The short second chance. A run already going needs nothing from it. It
    /// starts one only for a backlog that fits the half minute by count and
    /// bytes, and none after a run that was cut off (ShortWindow); a time that
    /// is due stays due.
    func handleRefresh(_ task: any BackgroundProcessingTask) {
        scheduleProcessing(fromTask: true)
        guard let model, !model.status.isActive else { return task.setTaskCompleted(success: true) }
        let id = open(task, isRefresh: true)
        // This request does not ask for the charger, so the app must.
        model.conditions.distrustMemory()
        deciding += 1
        Task { @MainActor in
            defer { self.deciding -= 1 }
            await model.reloadAlbums()
            if !model.status.isActive {
                model.conditions.readPower()
                await model.conditions.refreshNetwork()
            }
            // Read only when a run could go ahead. Its items count against the
            // half minute, and so does the read.
            if model.settings.automatic, model.conditions.blocking(for: model.settings) == nil {
                await model.prepareWhatsApp(within: Self.sizingRead)
            }
            guard self.isOpen(id) else { return }
            if !model.status.isActive,
               ShortWindow.refreshMayStart(model.engine.backlogSizes(), unfinished: model.scheduleMarks.unfinished) {
                model.backgroundRun()
            }
            if !model.status.isActive { self.complete(id, success: true) }
        }
    }

    private func isOpen(_ id: ObjectIdentifier) -> Bool {
        openTasks.contains { ObjectIdentifier($0.task) == id }
    }

    private func open(_ task: any BackgroundProcessingTask, isRefresh: Bool) -> ObjectIdentifier {
        let id = ObjectIdentifier(task)
        openTasks.append(OpenTask(task: task, isRefresh: isRefresh))
        task.expirationHandler = { onMainNow { BackgroundCoordinator.shared.expired(id) } }
        return id
    }

    /// iOS takes a task's time back: the run stops where it is and saves. A
    /// refresh task's half minute does not end a run that something else
    /// keeps going: the app in front, another task or background time.
    private func expired(_ id: ObjectIdentifier) {
        guard let open = openTasks.first(where: { ObjectIdentifier($0.task) == id }) else { return }
        let keptByAnother = open.isRefresh && (openTasks.count > 1 || backgroundTask != .invalid || continued != nil
                                               || UIApplication.shared.applicationState == .active)
        if !keptByAnother { model?.engine.expire() }
        complete(id, success: false)
    }

    // MARK: - The "Back Up Photos" action

    /// An automatic run asked for by a Shortcuts automation or Siri, with
    /// the app possibly not on screen: held by what holds a background run,
    /// except "When", since the automation is the schedule the person asked
    /// for. Returns what to tell them.
    func runShortcut() async -> String {
        guard let model else { return "Photos Backup is not ready yet. Open it and try again." }
        let answer = await shortcutAnswer(model)
        model.log(.app, "Back Up Photos action: \(answer)")
        return answer
    }

    private func shortcutAnswer(_ model: AppModel) async -> String {
        if let refusal = shortcutRefusal(model) { return "Nothing was backed up: \(refusal)" }
        let started = Date()
        let deadline = ContinuousClock.now + Self.shortcutWait
        // Background time, asked for before the work: the answer may come
        // before the run ends, and iOS can suspend the app straight after it.
        // The run's end gives it back.
        beginBackgroundTask()
        // Given back here when no run came of it.
        defer { if !model.status.isActive { endBackgroundTask() } }
        if !model.status.isActive || model.engine.takesOnlyPicks {
            if let refusal = await startForShortcut(model, deadline: deadline) { return refusal }
        }
        while model.status.isActive, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { break }
        }
        if model.status.isActive {
            // The rest goes on for as long as the background time lasts; the
            // processing task, which can take minutes, is asked for now in
            // case iOS suspends the app. An automatic run that is cut off is
            // owed by its own record; a run the action only joined is not.
            scheduleProcessing(soon: true)
            return ShortcutReport.unfinished(done: model.status.runDone, total: model.status.runTotal,
                                             waiting: model.status.waitReason)
        }
        let runs = model.diagnostics.runs.filter { $0.kind == .photos && ($0.finishedAt ?? .distantPast) >= started }
        return runs.isEmpty ? "Nothing was backed up." : ShortcutReport.finished(runs)
    }

    /// Starts the action's run; the answer when there is to be none.
    private func startForShortcut(_ model: AppModel, deadline: ContinuousClock.Instant) async -> String? {
        deciding += 1
        defer { deciding -= 1 }
        // An app iOS woke for this may not have heard of the charger or the
        // network it is on now.
        model.conditions.readPower()
        await model.reloadAlbums()
        if !model.status.isActive { await model.conditions.refreshNetwork() }
        if let reason = model.conditions.blocking(for: model.settings) {
            model.holdAutomaticRun(.shortcut)
            return "Nothing was backed up: \(reason.title)."
        }
        // Only now: nothing is read for a run that is not going to happen.
        await model.prepareWhatsApp(within: min(Self.sizingRead, deadline - .now))
        if let waiting = leaveToLongerTurn(model) { return ShortcutReport.tooMuch(waiting: waiting) }
        model.automaticRun(trigger: .shortcut)
        return nil
    }

    /// Not in front and with no longer task open there is about half a minute:
    /// more than that can hold is owed, and left to the processing task.
    /// - Returns: how many items were left, or nil to go ahead.
    private func leaveToLongerTurn(_ model: AppModel) -> Int? {
        guard isShortTurn else { return nil }
        let sizes = model.engine.backlogSizes()
        guard !ShortWindow.fits(sizes) else { return nil }
        model.updateScheduleMarks { $0.owe(at: Date()) }
        scheduleProcessing(soon: true)
        return sizes.count
    }

    /// About half a minute is all there is: the app is not in front and holds
    /// no longer task.
    var isShortTurn: Bool {
        UIApplication.shared.applicationState != .active && continued == nil && openTasks.allSatisfy(\.isRefresh)
    }

    /// A short turn with the app really in the background. `.inactive` is the
    /// app on screen under Control Center or a system alert, where a run has
    /// the time to read the WhatsApp folder.
    var isShortBackgroundTurn: Bool {
        isShortTurn && UIApplication.shared.applicationState == .background
    }

    /// Whether a held action's run may start now that the network allows it.
    func mayStartLate() -> Bool {
        guard let model, leaveToLongerTurn(model) == nil else { return false }
        if UIApplication.shared.applicationState != .active { beginBackgroundTask() }
        return true
    }

    private func shortcutRefusal(_ model: AppModel) -> String? {
        if !model.settings.automatic { return "Back up automatically is off in Photos Backup." }
        if !model.settings.onboardingCompleted { return "open Photos Backup once to finish setting it up." }
        if !model.hasAuthData { return "sign in with Google in Photos Backup first." }
        if !model.canReadPhotos { return "Photos Backup has no access to your photos." }
        if model.isReplicating { return "Replicate is running." }
        if model.targetAccounts.isEmpty { return "no Google account is ready; open Photos Backup." }
        return nil
    }

    #if DEBUG
    /// The E2E hook's look at what the next request would ask for; the
    /// simulator cannot submit one.
    var nextRequestDate: Date? { model.map(requestDate(for:)) }
    #endif

    #if DEBUG
    func logForTesting(_ message: String) { model?.log(.app, message) }
    #endif

    /// A background task is open and its run has not started (it waits for
    /// the first network report): other paths leave the run to it.
    var isAwaitingRun: Bool { !openTasks.isEmpty && !(model?.status.isActive ?? false) }
    /// The same for a processing task, which takes whatever run starts.
    var processingAwaitsRun: Bool { isAwaitingRun && openTasks.contains { !$0.isRefresh } }

    private func complete(_ id: ObjectIdentifier, success: Bool) {
        guard let index = openTasks.firstIndex(where: { ObjectIdentifier($0.task) == id }) else { return }
        openTasks.remove(at: index).task.setTaskCompleted(success: success)
    }

    /// A preview or a Replicate started or ended.
    func replicateRunningChanged() {
        updateIdleTimer()
    }

    // MARK: - Runs

    func runStarted(personStarted: Bool) {
        self.personStarted = personStarted
        updateIdleTimer()
        guard personStarted, let continuedPrefix else { return }
        if #available(iOS 26, *) {
            let session = ContinuedRun()
            do {
                try session.start(prefix: continuedPrefix) { [weak self] in self?.model?.engine.expire() }
                continued = session
            } catch {
                Log.app.notice("Continued processing was not granted: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func runProgressed(done: Int, total: Int, waiting: WaitReason?) {
        if #available(iOS 26, *), let session = continued as? ContinuedRun {
            session.update(done: done, total: total, waiting: waiting)
        }
    }

    func runEnded(anotherFollows: Bool) {
        personStarted = false
        updateIdleTimer()
        if #available(iOS 26, *), let session = continued as? ContinuedRun { session.finish() }
        continued = nil
        // The background time stays for the run that starts next.
        if anotherFollows { return }
        for open in openTasks { complete(ObjectIdentifier(open.task), success: true) }
        endBackgroundTask()
        // The run that just ended may have moved the time "When" waits for.
        scheduleProcessing()
    }

    private func updateIdleTimer() {
        let backingUp = personStarted && (model?.status.isActive ?? false)
        UIApplication.shared.isIdleTimerDisabled = isActive && (backingUp || (model?.isReplicating ?? false))
    }

    // MARK: - Before iOS 26

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        // UIKit calls this expiration handler synchronously on the main
        // thread; the save and the end must happen before it returns, or
        // iOS suspends the app first (finding 8).
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish the backup in progress") {
            onMainNow {
                let coordinator = BackgroundCoordinator.shared
                // A continued or processing task still holds the run: this
                // time running out is not the run's (the Back Up Photos
                // action takes it for a run it only joins too).
                if coordinator.continued == nil, coordinator.openTasks.allSatisfy(\.isRefresh) {
                    coordinator.model?.engine.expire()
                }
                coordinator.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

/// One person-started run continued in the background with the system's
/// progress UI (iOS 26). Progress is reported in thousandths of an item
/// and nudged every few seconds, because iOS ends a continued task whose
/// progress stops moving (the reference's measurement).
@available(iOS 26, *)
@MainActor
private final class ContinuedRun {
    static let title = "Backing up to Google Photos"
    private static let unitsPerItem: Int64 = 1000

    private var identifier: String?
    private var task: BGContinuedProcessingTask?
    private var heartbeat: Task<Void, Never>?
    private var done: Int64 = 0
    private var total: Int64 = 0
    private var reported: Int64 = 0

    func start(prefix: String, onExpired: @escaping @MainActor () -> Void) throws {
        let identifier = prefix + UUID().uuidString
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            onMainNow {
                guard let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
                task.expirationHandler = { onMainNow { onExpired() } }
                guard let self, self.identifier == identifier else { return task.setTaskCompleted(success: false) }
                self.adopt(task)
            }
        }
        guard registered else { throw BGTaskScheduler.Error(.notPermitted) }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: Self.title, subtitle: "Starting")
        request.strategy = .fail
        self.identifier = identifier
        try BGTaskScheduler.shared.submit(request)
    }

    func update(done: Int, total: Int, waiting: WaitReason?) {
        self.done = Int64(done)
        self.total = Int64(total)
        report(nudge: false)
        task?.updateTitle(Self.title, subtitle: waiting?.phoneTitle ?? "\(done.formatted()) of \(total.formatted()) done")
    }

    func finish() {
        heartbeat?.cancel()
        heartbeat = nil
        identifier = nil
        task?.expirationHandler = nil
        task?.setTaskCompleted(success: true)
        task = nil
    }

    private func adopt(_ task: BGContinuedProcessingTask) {
        self.task = task
        report(nudge: false)
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                self?.report(nudge: true)
            }
        }
    }

    /// Within the current item's thousand units, so a nudge never reads as
    /// an item finished.
    private func report(nudge: Bool) {
        guard let task else { return }
        let floor = done * Self.unitsPerItem
        let ceiling = max(floor, min((done + 1) * Self.unitsPerItem - 1, total * Self.unitsPerItem))
        reported = min(max(max(reported, floor) + (nudge ? 1 : 0), floor), ceiling)
        task.progress.totalUnitCount = max(1, total * Self.unitsPerItem)
        task.progress.completedUnitCount = reported
    }
}

/// Runs `body` on the main actor before returning. The task handlers are
/// registered on the main queue and UIKit calls a background task's
/// expiration handler on the main thread, so this is normally the
/// assumeIsolated branch; an expiration handler BGTaskScheduler calls on
/// another queue (its documentation does not say which) waits on main
/// instead, so the save is still done when the handler returns (finding 8).
nonisolated func onMainNow(_ body: @MainActor () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated(body)
    } else {
        DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }
}
