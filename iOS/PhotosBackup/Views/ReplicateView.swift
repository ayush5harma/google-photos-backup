import PhotosBackupCore
import SwiftUI
import UIKit

/// The Replicate tab: the Mac's page (Sources/PhotosBackup/Views/ReplicateView.swift)
/// laid out for a phone. Choose a reference account, preview what the other
/// accounts lack, and bring them in line (docs/REPLICATE.md). The controls
/// stay at the bottom edge, since a plan can be many screens long.
struct ReplicateView: View, ReplicateWording {
    @Environment(AppModel.self) private var model
    let replicate: ReplicateController
    /// The target whose removals the warning sheet lists.
    @State private var reviewing: ReviewTarget?
    /// The target whose albums matched by title the albums sheet lists.
    @State private var reviewingAlbums: ReviewTarget?

    struct ReviewTarget: Identifiable {
        let id: String
        let title: String
    }

    private static var deviceName: String { "this " + AppEnvironment.deviceName }

    var body: some View {
        WidthReader { wide in page(wide: wide) }
            .navigationTitle("Replicate")
        .sheet(item: $reviewing) { review in
            RemovalWarningSheet(accountTitle: review.title, plan: replicate.plans[review.id], onConfirm: {
                replicate.confirmRemovals(for: review.id)
                reviewing = nil
            }, onCancel: { reviewing = nil })
        }
        .sheet(item: $reviewingAlbums) { review in
            TitleFillSheet(accountTitle: review.title, plan: replicate.plans[review.id], onConfirm: {
                replicate.confirmTitleFills(for: review.id)
                reviewingAlbums = nil
            }, onCancel: { reviewingAlbums = nil })
        }
        // A sheet lists one plan; once that plan is gone there is nothing to confirm.
        .onChange(of: replicate.canConfirm) { _, canConfirm in
            if !canConfirm {
                reviewing = nil
                reviewingAlbums = nil
            }
        }
    }

    /// Narrow: one column in reading order. Wide: the accounts on the left and
    /// what a run reads, plans and did on the right; until there is any of
    /// that, the right column holds what Replicate does and does not do.
    private func page(wide: Bool) -> some View {
        let eligibility = replicate.eligibility
        let hasWork = replicate.reading != nil || replicate.applying != nil
            || eligibility.targets.contains { replicate.results[$0.id] != nil || replicate.plans[$0.id] != nil }
        return ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                    Text(Self.introduction(device: Self.deviceName))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.settings.replicateInterrupted {
                        Banner(symbol: "exclamationmark.triangle", text: AppModel.replicateInterruptedText, color: .orange)
                    }
                    Columns(wide: wide) {
                        if eligibility.blocked == .needsTwoAccounts {
                            needsTwoAccounts
                        } else {
                            accountsPanel(eligibility).id(Anchor.accounts)
                            if let busy = replicate.busyNotice, !replicate.isRunning {
                                Banner(symbol: "arrow.up.circle", text: busy, color: .blue)
                            }
                            if let notice = replicate.notice {
                                Banner(symbol: "exclamationmark.triangle", text: notice, color: .orange)
                            }
                            if model.conditions.network?.expensive == true, replicate.isRunning || replicate.canReplicate {
                                Banner(symbol: "antenna.radiowaves.left.and.right", text: Self.meteredText, color: .orange)
                            }
                        }
                        if wide, hasWork { safetyPanel.id(Anchor.safety) }
                    } trailing: {
                        if eligibility.blocked != .needsTwoAccounts {
                            if let reading = replicate.reading { readingPanel(reading).id(Anchor.progress) }
                            if let applying = replicate.applying { applyingPanel(applying).id(Anchor.progress) }
                            ForEach(eligibility.targets) { target in
                                Group {
                                    if let result = replicate.results[target.id] {
                                        resultPanel(target, result)
                                    } else if let plan = replicate.plans[target.id] {
                                        planPanel(target, plan)
                                    }
                                }
                                .id(Anchor.target(target.id))
                            }
                        }
                        // One column ends with it, as before.
                        if !wide || !hasWork { safetyPanel.id(Anchor.safety) }
                    }
                }
                .pageLayout(wide: wide)
            }
            #if DEBUG
            .task { await showFixture(scroll, targets: eligibility.targets) }
            #endif
        }
        .background(Color.pageBackground)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if eligibility.blocked != .needsTwoAccounts { controlBar(wide: wide) }
        }
    }

    private enum Anchor: Hashable {
        case accounts, progress, safety
        case target(String)
    }

    #if DEBUG
    /// Screenshots only: the sheet or the part of the page the fixture asks for.
    private func showFixture(_ scroll: ScrollViewProxy, targets: [BackupAccount]) async {
        guard model.isFixture, let view = AppEnvironment.requestedReplicateView else { return }
        try? await Task.sleep(for: .milliseconds(600))
        switch view {
        case .accounts: scroll.scrollTo(Anchor.accounts, anchor: .top)
        case .removals: if let target = targets.last { reviewing = ReviewTarget(id: target.id, title: target.title) }
        case .fills: if let target = targets.first { reviewingAlbums = ReviewTarget(id: target.id, title: target.title) }
        case .progress: scroll.scrollTo(Anchor.progress, anchor: .top)
        case .first: if let target = targets.first { scroll.scrollTo(Anchor.target(target.id), anchor: .top) }
        case .firstEnd: if let target = targets.first { scroll.scrollTo(Anchor.target(target.id), anchor: .bottom) }
        case .second: if let target = targets.last { scroll.scrollTo(Anchor.target(target.id), anchor: .top) }
        case .safety: scroll.scrollTo(Anchor.safety, anchor: .bottom)
        }
    }
    #endif

    private var needsTwoAccounts: some View {
        Card {
            ContentUnavailableView {
                Label("Two Accounts Needed", systemImage: "person.2")
            } description: {
                Text(Self.needsTwoAccountsText)
            } actions: {
                Button("Open Settings") {
                    model.settingsPath = []
                    model.tab = .settings
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Accounts

    private func accountsPanel(_ eligibility: ReplicateEligibility.Result) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Reference account").font(.headline)
                    Picker("Reference account", selection: Binding(get: { eligibility.reference?.id ?? "" },
                                                                   set: { replicate.chooseReference($0) })) {
                        ForEach(replicate.accounts) { account in
                            Text(account.title).tag(account.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    // The menu's own inset would set the address off the column.
                    .padding(.leading, -12)
                    .disabled(replicate.isRunning)
                    note(Self.referenceIsOnlyRead)
                }
                if let blocked = eligibility.blocked, blocked != .needsTwoAccounts {
                    Banner(symbol: "exclamationmark.triangle", text: blocked.text, color: .orange)
                }
                if let reference = eligibility.reference, let read = replicate.reads[reference.id] {
                    referenceRead(read)
                }
                if !eligibility.eligible.isEmpty {
                    Divider()
                    Text("Brought in line with the reference").font(.subheadline.weight(.semibold))
                    ForEach(eligibility.eligible) { target in
                        Toggle(isOn: Binding(get: { replicate.isTargetOn(target.id) }, set: { replicate.setTarget(target.id, on: $0) })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(target.title).lineLimit(1).truncationMode(.middle)
                                if !replicate.isTargetOn(target.id) {
                                    note("Replicate to this account is off")
                                } else if let read = replicate.reads[target.id] {
                                    note("\(read.items.formatted()) photos, \(read.albums.formatted()) albums")
                                }
                            }
                        }
                        .accessibilityLabel("Replicate to \(target.title)")
                        .disabled(replicate.isRunning)
                    }
                }
                if !eligibility.excluded.isEmpty {
                    Divider()
                    Text("Not a target").font(.subheadline.weight(.semibold))
                    ForEach(eligibility.excluded, id: \.account.id) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.account.title).lineLimit(1).truncationMode(.middle)
                            note(entry.reason.text)
                        }
                    }
                }
            }
        }
    }

    /// What the read of the reference found: an incomplete read or items
    /// Replicate cannot match are what the owner checks before trusting a plan.
    private func referenceRead(_ read: SnapshotReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Read of the reference: \(read.items.formatted()) photos, \(read.albums.formatted()) albums").font(.subheadline)
            if !read.complete {
                Banner(symbol: "exclamationmark.octagon.fill", text: Self.incompleteRead, color: .red, title: "Incomplete read")
            }
            if read.sharedAlbums > 0 { note(Self.sharedAlbumsLine(read.sharedAlbums)) }
            readFacts(read, isReference: true)
        }
    }

    @ViewBuilder
    private func readFacts(_ read: SnapshotReport, isReference: Bool) -> some View {
        ForEach(Self.readFactLines(read, isReference: isReference), id: \.self) { warning($0) }
    }

    // MARK: - Controls

    private func controlBar(wide: Bool) -> some View {
        BarLayout(wide: wide) {
            Text(controlCaption)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(wide ? .leading : .center)
                .fixedSize(horizontal: false, vertical: true)
        } buttons: {
            if replicate.isRunning {
                Button { replicate.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(TintedButtonStyle(color: .red))
            } else {
                HStack(spacing: 10) {
                    let preview = Button(replicate.state.phase == .idle ? "Preview" : "Preview Again") { replicate.preview() }
                    // One filled button at a time: the next thing to do.
                    if replicate.canReplicate {
                        preview.buttonStyle(TintedButtonStyle(color: .accentColor))
                    } else {
                        preview.buttonStyle(ProminentButtonStyle()).disabled(!replicate.canPreview)
                    }
                    Button("Replicate") { replicate.replicate() }
                        .buttonStyle(ProminentButtonStyle())
                        .disabled(!replicate.canReplicate)
                }
            }
        }
        .padding(.horizontal, wide ? Metrics.widePagePadding : Metrics.pagePadding)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private var controlCaption: String {
        if replicate.isRunning {
            return "Keep Photos Backup open until this ends. The screen stays on; leaving the app pauses the run, and iOS may end it."
        }
        if case .planned = replicate.state.phase {
            return replicate.plans.values.contains(where: \.hasWork)
                ? "A run can take 20 minutes or more, with Photos Backup open for all of it."
                : "Every account is already in line."
        }
        return "Preview only reads. Nothing is changed on any account."
    }

    private static let meteredText = "This connection is metered. Replicate downloads and uploads every photo it copies, whatever \"When to back up\" says."

    // MARK: - Progress

    private func readingPanel(_ progress: ReplicateReadProgress) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                switch progress.step {
                case .reading:
                    Text(progress.isReference ? "Reading the reference account" : "Reading \(progress.account)").font(.headline)
                    ProgressView(value: Double(progress.index - 1), total: Double(progress.count))
                    if let hold = progress.hold { holdBanner(hold) }
                    note("\(progress.isReference ? progress.account + ", " : "")account \(progress.index) of \(progress.count): \(progress.pages.formatted()) pages, \(progress.items.formatted()) items read")
                        .monospacedDigit()
                case .planning:
                    Text("Planning \(progress.account)").font(.headline)
                    ProgressView(value: Double(progress.index - 1), total: Double(progress.count))
                    note("Target \(progress.index) of \(progress.count)")
                }
            }
        }
    }

    private func applyingPanel(_ progress: ReplicateApplyProgress) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Text(progress.verifying ? "Checking \(progress.account)" : "Replicating to \(progress.account)").font(.headline)
                if progress.verifying {
                    ProgressView().frame(maxWidth: .infinity)
                    if let hold = progress.hold { holdBanner(hold) }
                    note(Self.verifyingText)
                } else {
                    ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1))) {
                        Text("\(progress.phase.label): \(progress.done.formatted()) of \(progress.total.formatted())")
                            .monospacedDigit()
                    }
                    if let hold = progress.hold {
                        holdBanner(hold)
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Download: \(progress.bytesDown.byteString) so far" + (progress.rateDown.map { ", \($0)" } ?? ""),
                                  systemImage: "arrow.down.circle")
                            Label("Upload: \(progress.bytesUp.byteString) so far" + (progress.rateUp.map { ", \($0)" } ?? ""),
                                  systemImage: "arrow.up.circle")
                        }
                        .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                    }
                    note("Account \(progress.index) of \(progress.count)" + (progress.threads > 0 ? ", \(progress.threads) at a time" : ""))
                }
            }
        }
    }

    /// Google's 429: the run waits, then reads the account again and goes on
    /// with fewer threads. Stop still works.
    private func holdBanner(_ hold: ReplicateHold) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "hourglass").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.slowDownTitle).font(.subheadline.weight(.semibold))
                Text("Waiting \(Text(timerInterval: Date.now...max(hold.until, Date.now), countsDown: true).monospacedDigit()), \(Self.holdFollowUp(hold))")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Plan

    private func planPanel(_ account: BackupAccount, _ plan: ReplicateTargetPlan) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                targetHeader(account, status: plan.hasWork ? "Ready to replicate" : "In line")
                if plan.alarm {
                    Banner(symbol: "exclamationmark.octagon.fill", text: Self.planAlarm, color: .red, title: "Look closely at this one")
                }
                if let read = replicate.reads[account.id] { readFacts(read, isReference: false) }
                if plan.hasWork {
                    VStack(spacing: 8) {
                        ForEach(Self.planRows(plan.summary), id: \.label) { row($0) }
                    }
                } else {
                    Text(Self.nothingToDo).foregroundStyle(.secondary)
                }
                albumNotes(account, plan)
                removalsRow(account, plan)
                let skipped = Self.skippedLines(plan.skipped)
                if !skipped.isEmpty {
                    Divider()
                    ForEach(skipped, id: \.self) { note($0) }
                }
            }
        }
    }

    /// Why no album is created on this account this run, and the album titles
    /// the run would create or fill: the owner reads them before running,
    /// because an existing album of the same title is filled whoever it is
    /// shared with.
    @ViewBuilder
    private func albumNotes(_ account: BackupAccount, _ plan: ReplicateTargetPlan) -> some View {
        if let hold = plan.held.albumCreate {
            held(Self.albumCreateHeld(hold), symbol: "rectangle.stack.badge.minus")
        }
        ForEach(Self.unlistedAlbumLines(plan), id: \.self) { note($0) }
        let create = plan.albumsToCreate
        let paired = plan.albumsPaired
        let byTitle = plan.albumsTitleMatched
        let shared = plan.albumsHeldShared
        let untitled = plan.albumsHeldUntitled
        let unknown = plan.albumsHeldUnknown
        if !create.isEmpty || !paired.isEmpty || !byTitle.isEmpty || !shared.isEmpty || !untitled.isEmpty || !unknown.isEmpty {
            Divider()
            if !create.isEmpty {
                AlbumDisclosure(title: "Albums to create (\(create.count.formatted()))", albums: create, open: false)
            }
            if !paired.isEmpty {
                AlbumDisclosure(title: "Paired by an earlier Replicate (\(paired.count.formatted()))", albums: paired,
                                open: paired.count <= Self.albumListOpenLimit)
                note(Self.pairedAlbumsNote)
            }
            if !byTitle.isEmpty {
                // Open: these are the titles to read before anything is added to them.
                AlbumDisclosure(title: "Matched by title (\(byTitle.count.formatted()))", albums: byTitle,
                                open: byTitle.count <= Self.albumListOpenLimit)
                titleFillsRow(account, byTitle)
            }
            if !shared.isEmpty {
                // With a list that is not whole, the counts above say it instead.
                if !plan.albumsUnlisted { held(Self.heldSharedLine(shared.count), symbol: "person.2.slash") }
                AlbumDisclosure(title: "Left alone (\(shared.count.formatted()))", albums: shared, open: shared.count <= Self.albumListOpenLimit)
            }
            if !untitled.isEmpty {
                // Open: the titles are what the owner looks for in Google Photos to name or remove the album.
                if !plan.albumsUnlisted { held(Self.heldUntitledNote, symbol: "rectangle.stack.badge.minus") }
                AlbumDisclosure(title: "Not created (\(untitled.count.formatted()))", albums: untitled, open: untitled.count <= Self.albumListOpenLimit)
            }
            if !unknown.isEmpty {
                held(Self.heldUnknownLine(unknown.count), symbol: "questionmark.circle")
                AlbumDisclosure(title: "Held back (\(unknown.count.formatted()))", albums: unknown, open: unknown.count <= Self.albumListOpenLimit)
            }
        }
    }

    @ViewBuilder
    private func titleFillsRow(_ account: BackupAccount, _ albums: [ReplicatePlanAlbum]) -> some View {
        if replicate.titleFillsConfirmed(for: account.id) {
            confirmed(Self.titleFillsConfirmedLine(albums.count)) { replicate.withdrawTitleFills(for: account.id) }
        } else {
            note(Self.titleFillsUnconfirmed)
            Button("Review Albums\u{2026}") { reviewingAlbums = ReviewTarget(id: account.id, title: account.title) }
                .buttonStyle(TintedButtonStyle(color: .orange))
                .disabled(!replicate.canConfirm)
        }
    }

    @ViewBuilder
    private func removalsRow(_ account: BackupAccount, _ plan: ReplicateTargetPlan) -> some View {
        let summary = plan.summary
        if summary.trash > 0 || summary.albumRemovals > 0 || plan.held.removals != nil {
            Divider()
            Label("Removals", systemImage: "trash").font(.subheadline.weight(.semibold))
            if plan.held.removals != nil { warning(Self.removalsHeld) }
            if summary.trash > 0 {
                if replicate.removalsConfirmed(for: account.id) {
                    confirmed(Self.removalsConfirmedLine(plan.removalCount)) { replicate.withdrawRemovals(for: account.id) }
                } else if plan.removalsUnlisted {
                    note(Self.removalsUnlistedLine(summary.trash))
                } else {
                    note(Self.removalsAwaitingLine(summary.trash))
                    Button("Review Removals\u{2026}") { reviewing = ReviewTarget(id: account.id, title: account.title) }
                        .buttonStyle(TintedButtonStyle(color: .red))
                        .disabled(!replicate.canConfirm)
                }
            }
            if summary.albumRemovals > 0 { note(Self.albumRemovalsLine(summary.albumRemovals)) }
        }
    }

    /// What has been confirmed for this plan, with the way back.
    private func confirmed(_ text: String, undo: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Label(text, systemImage: "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Undo", action: undo)
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .disabled(replicate.isRunning)
        }
    }

    // MARK: - Result

    private func resultPanel(_ account: BackupAccount, _ result: ReplicateTargetResult) -> some View {
        let totals = result.totals
        let phase = replicate.state.phase
        return Card {
            VStack(alignment: .leading, spacing: 12) {
                targetHeader(account, status: Self.resultHeading(result, phase: phase))
                VStack(spacing: 8) {
                    ForEach(Self.resultRows(result), id: \.label) { row($0) }
                }
                ForEach(Self.resultNotes(result, phase: phase), id: \.text) { line in
                    if line.warning { warning(line.text) } else { note(line.text) }
                }
                Divider()
                ForEach(Array(Self.storageLines(result, phase: phase).enumerated()), id: \.offset) { _, line in
                    storageRow(line)
                }
                if let left = result.left { note(Self.leftReading(left)) }
                if !result.failedAlbums.isEmpty {
                    DisclosureGroup("Albums that failed") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(result.failedAlbums.enumerated()), id: \.offset) { _, album in
                                note("\(album.title): \(album.message)")
                            }
                            if totals.albumsFailed > result.failedAlbums.count {
                                note("and \((totals.albumsFailed - result.failedAlbums.count).formatted()) more")
                            }
                            note("A new preview shows whether they still need filling.")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(.top, 4)
                    }
                }
                if !result.failures.isEmpty {
                    DisclosureGroup("Files that failed") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(result.failures.enumerated()), id: \.offset) { _, failure in
                                note("\(failure.name): \(failure.message)")
                            }
                            if totals.failed > result.failures.count {
                                note("and \((totals.failed - result.failures.count).formatted()) more")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(.top, 4)
                    }
                }
            }
        }
    }

    private func storageRow(_ line: StorageLine) -> some View {
        let (symbol, color): (String, Color) = switch line.kind {
        case .free: ("checkmark.seal", .green)
        case .charged: ("exclamationmark.triangle.fill", .orange)
        case .unknown: ("questionmark.circle", .secondary)
        }
        return held(line.text, symbol: symbol, color: color)
    }

    // MARK: - Pieces

    private func targetHeader(_ account: BackupAccount, status: String) -> some View {
        HStack(spacing: 12) {
            AccountAvatar(size: 32, email: account.email)
            VStack(alignment: .leading, spacing: 1) {
                Text(account.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(status).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func row(_ row: ResultRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(row.label)
            Spacer(minLength: 0)
            Text(row.value).foregroundStyle(.secondary).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }

    private func held(_ text: String, symbol: String, color: Color = .orange) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).frame(width: 20)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline)
        .foregroundStyle(color)
        .accessibilityElement(children: .combine)
    }

    private static let neverTogether = "Replicate does not start while a backup is running, and backups do not start while it runs. Stop ends the run cleanly, and Preview then continues where it left off."

    private static let phoneRule = "A run can take 20 minutes or more, and Photos Backup must stay open for all of it: iOS pauses an app that is not in front, and Replicate does not run in the background. Photos pass through this device on their way to each account, using its network and up to 512 MB of its free space at a time (more for a single larger video)."

    private var safetyPanel: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Label("What Replicate does and does not do", systemImage: "checkmark.shield").font(.headline)
                Text(Self.matchingRule)
                Group {
                    Text(Self.additiveRule)
                    Text(Self.albumsRule)
                    Text(Self.neverTogether)
                    Text(Self.phoneRule)
                }
                .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A titled list of album names with their item counts.
private struct AlbumDisclosure: View {
    let title: String
    let albums: [ReplicatePlanAlbum]
    @State private var isOpen: Bool

    init(title: String, albums: [ReplicatePlanAlbum], open: Bool) {
        self.title = title
        self.albums = albums
        _isOpen = State(initialValue: open)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(albums.prefix(ReplicateView.albumListLimit).enumerated()), id: \.offset) { _, album in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(album.title.isEmpty ? "Untitled" : album.title)
                        Spacer(minLength: 0)
                        // A held album adds nothing; what it would have received is what the owner weighs.
                        let count = album.held == nil ? album.adds : album.wouldAdd
                        Text("\(count.formatted()) item\(count == 1 ? "" : "s")\(album.held == nil ? "" : " not added")")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                    .font(.subheadline)
                    .accessibilityElement(children: .combine)
                }
                if albums.count > ReplicateView.albumListLimit {
                    Text("and \((albums.count - ReplicateView.albumListLimit).formatted()) more")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 6)
        } label: {
            Text(title).font(.subheadline.weight(.medium))
        }
    }
}

/// Lists, by file name, what would be moved to a target's trash. Confirming
/// is the one way a removal ever runs.
struct RemovalWarningSheet: View {
    let accountTitle: String
    let plan: ReplicateTargetPlan?
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let trash = plan?.removals.trash ?? []
        let byHand = plan?.removals.album ?? []
        ConfirmationSheet(title: ReplicateText.removalSheetTitle(trash.count), symbol: "trash.circle.fill", account: accountTitle,
                          cancel: "Keep Everything",
                          confirm: ReplicateText.removalConfirmTitle(count: trash.count, account: accountTitle),
                          tint: .red, disabled: trash.isEmpty, onConfirm: onConfirm, onCancel: onCancel) {
            Section {
                Text(ReplicateText.removalSheetIntro)
                if plan?.alarm == true {
                    Label(ReplicateText.removalSheetAlarm, systemImage: "exclamationmark.octagon.fill").foregroundStyle(.red)
                }
            }
            Section(ReplicateText.removalTrashHeader(trash.count)) {
                ForEach(Array(trash.enumerated()), id: \.offset) { _, entry in
                    Text(entry.name.isEmpty ? "Unnamed file" : entry.name)
                }
            }
            if !byHand.isEmpty {
                Section(ReplicateText.removalByHandHeader(byHand.count)) {
                    ForEach(Array(byHand.enumerated()), id: \.offset) { _, entry in
                        Text("\(entry.name.isEmpty ? "Unnamed file" : entry.name), in \(entry.title)")
                    }
                }
            }
        }
    }
}

/// Lists, by title, the existing albums that would get photos added because
/// their title matched. Confirming is the one way they are filled.
struct TitleFillSheet: View {
    let accountTitle: String
    let plan: ReplicateTargetPlan?
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let albums = plan?.albumsTitleMatched ?? []
        ConfirmationSheet(title: ReplicateText.titleSheetTitle(albums.count), symbol: "rectangle.stack.badge.plus", account: accountTitle,
                          cancel: "Not Now",
                          confirm: ReplicateText.titleFillsConfirmTitle(count: albums.count, account: accountTitle),
                          tint: .orange, disabled: albums.isEmpty, onConfirm: onConfirm, onCancel: onCancel) {
            Section {
                Text(ReplicateText.titleSheetIntro)
                Text(ReplicateText.sharedAlbumsSentence)
            }
            Section(ReplicateText.titleSheetHeader(albums.count)) {
                ForEach(Array(albums.enumerated()), id: \.offset) { _, album in
                    HStack(alignment: .firstTextBaseline) {
                        Text(album.title.isEmpty ? "Untitled" : album.title)
                        Spacer()
                        Text("\(album.adds.formatted()) item\(album.adds == 1 ? "" : "s")").foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
        }
    }
}

/// The frame both confirmations share: what is asked, the whole list, and a
/// confirming button that says how many and on which account.
private struct ConfirmationSheet<Content: View>: View {
    let title: String
    let symbol: String
    let account: String
    let cancel: String
    let confirm: String
    let tint: Color
    let disabled: Bool
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: symbol)
                            .symbolRenderingMode(.hierarchical)
                            .font(.system(size: 30))
                            .foregroundStyle(tint)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title).font(.title3.bold())
                            Text(account).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                content
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button(action: onConfirm) {
                    Text(confirm).frame(maxWidth: .infinity).multilineTextAlignment(.center)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(tint)
                .disabled(disabled)
                .padding(Metrics.pagePadding)
                .background(.bar)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(cancel, action: onCancel) }
            }
            .navigationBarTitleDisplayMode(.inline)
        }
        .pageSizedSheet()
    }
}
