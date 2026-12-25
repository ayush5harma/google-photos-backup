import PhotosBackupCore
import SwiftUI

/// The sidebar's Replicate section: choose a reference account, preview what
/// the other accounts lack, and bring them in line (docs/REPLICATE.md).
struct ReplicateView: View, ReplicateWording {
    /// Passed in rather than read from the model, so a test can draw the page
    /// on a controller that has no app behind it.
    let replicate: ReplicateController
    /// The target whose removals the warning sheet lists.
    @State private var reviewing: ReviewTarget?
    /// The target whose albums matched by title the albums sheet lists.
    @State private var reviewingAlbums: ReviewTarget?

    var body: some View {
        let eligibility = replicate.eligibility
        ScrollView {
            VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                introduction
                if eligibility.blocked == .needsTwoAccounts {
                    needsTwoAccounts
                } else {
                    accountsPanel(eligibility)
                    if let busy = replicate.busyNotice, !replicate.isRunning {
                        Banner(symbol: "arrow.up.circle", text: busy, color: .blue)
                    }
                    controls(eligibility)
                    if let notice = replicate.notice {
                        Banner(symbol: "exclamationmark.triangle", text: notice, color: .orange)
                    }
                    if let reading = replicate.reading { readingPanel(reading) }
                    if let applying = replicate.applying { applyingPanel(applying) }
                    ForEach(eligibility.targets) { target in
                        if let result = replicate.results[target.id] {
                            resultPanel(target, result)
                        } else if let plan = replicate.plans[target.id] {
                            planPanel(target, plan)
                        }
                    }
                }
                safetyPanel
            }
            .readablePage()
        }
        .navigationTitle("Replicate")
        .navigationSubtitle("Make other accounts match one")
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
        .task {
            #if DEBUG
            if Snapshots.isRequested { return }
            #endif
            replicate.discardLeftovers()
        }
    }

    struct ReviewTarget: Identifiable {
        let id: String
        let title: String
    }

    // MARK: - Header

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Replicate").font(.largeTitle.bold())
            Text(Self.introduction(device: "this Mac"))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var needsTwoAccounts: some View {
        Card {
            ContentUnavailableView {
                Label("Two Accounts Needed", systemImage: "person.2")
            } description: {
                Text(Self.needsTwoAccountsText)
            } actions: {
                Button("Open Account Settings") { AppRouter.shared.openSettings(.account) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            .frame(maxWidth: .infinity, minHeight: 240)
        }
    }

    // MARK: - Accounts

    private func accountsPanel(_ eligibility: ReplicateEligibility.Result) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                Label("Accounts", systemImage: "person.2").font(.headline)
                Picker("Reference account", selection: Binding(get: { eligibility.reference?.id ?? "" },
                                                               set: { replicate.chooseReference($0) })) {
                    ForEach(replicate.accounts) { account in
                        Text(account.title).tag(account.id)
                    }
                }
                .disabled(replicate.isRunning)
                Text(Self.referenceIsOnlyRead)
                    .font(.callout).foregroundStyle(.secondary)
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
                        HStack {
                            Toggle(isOn: Binding(get: { replicate.isTargetOn(target.id) }, set: { replicate.setTarget(target.id, on: $0) })) {
                                HStack {
                                    Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
                                    Text(target.title)
                                }
                            }
                            .toggleStyle(.switch)
                            .help("Replicate to this account")
                            .accessibilityLabel("Replicate to \(target.title)")
                            .disabled(replicate.isRunning)
                            Spacer()
                            if !replicate.isTargetOn(target.id) {
                                Text("Replicate to this account is off").font(.callout).foregroundStyle(.secondary)
                            } else if let read = replicate.reads[target.id] {
                                Text("\(read.items.formatted()) photos, \(read.albums.formatted()) albums")
                                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                }
                if !eligibility.excluded.isEmpty {
                    Divider()
                    Text("Not a target").font(.subheadline.weight(.semibold))
                    ForEach(eligibility.excluded, id: \.account.id) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.account.title)
                            Text(entry.reason.text).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    /// What the read of the reference found, first thing: an incomplete read
    /// or items Replicate cannot match are what the owner checks on a real
    /// account before trusting a plan.
    private func referenceRead(_ read: SnapshotReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Read of the reference: \(read.items.formatted()) photos, \(read.albums.formatted()) albums").font(.callout)
            if !read.complete {
                Banner(symbol: "exclamationmark.octagon.fill",
                       text: Self.incompleteRead,
                       color: .red, title: "Incomplete read")
            }
            if read.sharedAlbums > 0 {
                Text(Self.sharedAlbumsLine(read.sharedAlbums)).font(.callout).foregroundStyle(.secondary)
            }
            readFacts(read, isReference: true)
        }
    }

    @ViewBuilder
    private func readFacts(_ read: SnapshotReport, isReference: Bool) -> some View {
        let lines = Self.readFactLines(read, isReference: isReference)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(lines, id: \.self) { Text($0) }
            }
            .font(.callout).foregroundStyle(.orange)
        }
    }

    // MARK: - Controls

    private func controls(_ eligibility: ReplicateEligibility.Result) -> some View {
        HStack(spacing: 12) {
            if replicate.isRunning {
                Button("Stop") { replicate.stop() }
            } else {
                Button(replicate.state.phase == .idle ? "Preview" : "Preview Again") { replicate.preview() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!replicate.canPreview)
                Button("Replicate") { replicate.replicate() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!replicate.canReplicate)
            }
            if case .planned = replicate.state.phase, !replicate.plans.values.contains(where: \.hasWork) {
                Text("Every account is already in line.").foregroundStyle(.secondary)
            }
        }
        .controlSize(.large)
    }

    // MARK: - Progress

    private func readingPanel(_ progress: ReplicateReadProgress) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                switch progress.step {
                case .reading:
                    Text(progress.isReference ? "Reading the reference account" : "Reading \(progress.account)").font(.headline)
                    ProgressView(value: Double(progress.index - 1), total: Double(progress.count))
                    if let hold = progress.hold { holdBanner(hold) }
                    Text("\(progress.isReference ? progress.account + ", " : "")account \(progress.index) of \(progress.count): \(progress.pages.formatted()) pages, \(progress.items.formatted()) items read")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                case .planning:
                    Text("Planning \(progress.account)").font(.headline)
                    ProgressView(value: Double(progress.index - 1), total: Double(progress.count))
                    Text("Target \(progress.index) of \(progress.count)").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func applyingPanel(_ progress: ReplicateApplyProgress) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Text(progress.verifying ? "Checking \(progress.account)" : "Replicating to \(progress.account)").font(.headline)
                if progress.verifying {
                    ProgressView()
                    if let hold = progress.hold { holdBanner(hold) }
                    Text(Self.verifyingText)
                        .font(.callout).foregroundStyle(.secondary)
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
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Text("Account \(progress.index) of \(progress.count)"
                        + (progress.threads > 0 ? ", \(progress.threads) at a time" : ""))
                        .font(.callout).foregroundStyle(.secondary)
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
                Text(Self.slowDownTitle).font(.callout.weight(.semibold))
                HStack(spacing: 4) {
                    Text("Waiting")
                    Text(timerInterval: Date.now...max(hold.until, Date.now), countsDown: true).monospacedDigit()
                    Text(Self.holdFollowUp(hold))
                }
                .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Plan

    private func planPanel(_ account: BackupAccount, _ plan: ReplicateTargetPlan) -> some View {
        let summary = plan.summary
        return Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(account.title, systemImage: "person.crop.circle").font(.headline)
                    Spacer()
                    Text(plan.hasWork ? "Ready to replicate" : "In line").font(.callout).foregroundStyle(.secondary)
                }
                if plan.alarm {
                    Banner(symbol: "exclamationmark.octagon.fill",
                           text: Self.planAlarm,
                           color: .red, title: "Look closely at this one")
                }
                if let read = replicate.reads[account.id] { readFacts(read, isReference: false) }
                if plan.hasWork {
                    VStack(spacing: 8) {
                        ForEach(Self.planRows(summary), id: \.label) { row($0.label, $0.value) }
                    }
                } else {
                    Text(Self.nothingToDo).foregroundStyle(.secondary)
                }
                albumNotes(account, plan)
                removalsRow(account, plan)
                let skipped = Self.skippedLines(plan.skipped)
                if !skipped.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(skipped, id: \.self) { Text($0) }
                    }
                    .font(.callout).foregroundStyle(.secondary)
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
            Label(Self.albumCreateHeld(hold), systemImage: "rectangle.stack.badge.minus")
                .font(.callout).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(Self.unlistedAlbumLines(plan), id: \.self) { line in
            Text(line).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        let create = plan.albumsToCreate
        let paired = plan.albumsPaired
        let byTitle = plan.albumsTitleMatched
        let held = plan.albumsHeldShared
        let untitled = plan.albumsHeldUntitled
        let unknown = plan.albumsHeldUnknown
        if !create.isEmpty || !paired.isEmpty || !byTitle.isEmpty || !held.isEmpty || !untitled.isEmpty || !unknown.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if !create.isEmpty {
                    AlbumDisclosure(title: "Albums to create (\(create.count.formatted()))", albums: create, open: false)
                }
                if !paired.isEmpty {
                    AlbumDisclosure(title: "Paired by an earlier Replicate (\(paired.count.formatted()))", albums: paired,
                                    open: paired.count <= Self.albumListOpenLimit)
                    Text(Self.pairedAlbumsNote).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !byTitle.isEmpty {
                    // Open: these are the titles to read before anything is added to them.
                    AlbumDisclosure(title: "Matched by title (\(byTitle.count.formatted()))", albums: byTitle,
                                    open: byTitle.count <= Self.albumListOpenLimit)
                    titleFillsRow(account, byTitle)
                }
                if !held.isEmpty {
                    // With a list that is not whole, the counts above say it instead.
                    if !plan.albumsUnlisted {
                        Label(Self.heldSharedLine(held.count), systemImage: "person.2.slash")
                            .font(.callout).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    AlbumDisclosure(title: "Left alone (\(held.count.formatted()))", albums: held, open: held.count <= Self.albumListOpenLimit)
                }
                if !untitled.isEmpty {
                    // Open: the titles are what the owner looks for in Google Photos to name or remove the album.
                    if !plan.albumsUnlisted {
                        Label(Self.heldUntitledNote, systemImage: "rectangle.stack.badge.minus")
                            .font(.callout).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    AlbumDisclosure(title: "Not created (\(untitled.count.formatted()))", albums: untitled, open: untitled.count <= Self.albumListOpenLimit)
                }
                if !unknown.isEmpty {
                    Label(Self.heldUnknownLine(unknown.count), systemImage: "questionmark.circle")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    AlbumDisclosure(title: "Held back (\(unknown.count.formatted()))", albums: unknown, open: unknown.count <= Self.albumListOpenLimit)
                }
            }
        }
    }

    @ViewBuilder
    private func titleFillsRow(_ account: BackupAccount, _ albums: [ReplicatePlanAlbum]) -> some View {
            if replicate.titleFillsConfirmed(for: account.id) {
                HStack {
                    Label(Self.titleFillsConfirmedLine(albums.count), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Undo") { replicate.withdrawTitleFills(for: account.id) }
                        .disabled(replicate.isRunning)
                }
            } else {
                HStack {
                    Text(Self.titleFillsUnconfirmed)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Review\u{2026}") { reviewingAlbums = ReviewTarget(id: account.id, title: account.title) }
                        .disabled(!replicate.canConfirm || replicate.isRunning)
                }
            }
    }

    @ViewBuilder
    private func removalsRow(_ account: BackupAccount, _ plan: ReplicateTargetPlan) -> some View {
        let summary = plan.summary
        if summary.trash > 0 || summary.albumRemovals > 0 || plan.held.removals != nil {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Label("Removals", systemImage: "trash").font(.subheadline.weight(.semibold))
                if plan.held.removals != nil {
                    Text(Self.removalsHeld)
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if summary.trash > 0 {
                    if replicate.removalsConfirmed(for: account.id) {
                        HStack {
                            Label(Self.removalsConfirmedLine(plan.removalCount), systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("Undo") { replicate.withdrawRemovals(for: account.id) }
                                .disabled(replicate.isRunning)
                        }
                    } else if plan.removalsUnlisted {
                        Text(Self.removalsUnlistedLine(summary.trash))
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text(Self.removalsAwaitingLine(summary.trash))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button("Review\u{2026}") { reviewing = ReviewTarget(id: account.id, title: account.title) }
                                .disabled(!replicate.canConfirm)
                        }
                    }
                }
                if summary.albumRemovals > 0 {
                    Text(Self.albumRemovalsLine(summary.albumRemovals))
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - Result

    private func resultPanel(_ account: BackupAccount, _ result: ReplicateTargetResult) -> some View {
        let totals = result.totals
        return Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(account.title, systemImage: "person.crop.circle").font(.headline)
                    Spacer()
                    Text(Self.resultHeading(result, phase: replicate.state.phase))
                        .font(.callout).foregroundStyle(.secondary)
                }
                VStack(spacing: 8) {
                    ForEach(Self.resultRows(result), id: \.label) { row($0.label, $0.value) }
                }
                ForEach(Self.resultNotes(result, phase: replicate.state.phase), id: \.text) { note in
                    Text(note.text)
                        .font(.callout).foregroundStyle(note.warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                storageRows(result, phase: replicate.state.phase)
                if let left = result.left {
                    Text(Self.leftReading(left))
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !result.failedAlbums.isEmpty {
                    DisclosureGroup("Albums that failed") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(result.failedAlbums.enumerated()), id: \.offset) { _, album in
                                Text("\(album.title): \(album.message)").font(.callout).foregroundStyle(.secondary)
                            }
                            if totals.albumsFailed > result.failedAlbums.count {
                                Text("and \((totals.albumsFailed - result.failedAlbums.count).formatted()) more")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            Text("A new preview shows whether they still need filling.").font(.callout).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    }
                }
                if !result.failures.isEmpty {
                    DisclosureGroup("Files that failed") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(result.failures.enumerated()), id: \.offset) { _, failure in
                                Text("\(failure.name): \(failure.message)").font(.callout).foregroundStyle(.secondary)
                            }
                            if totals.failed > result.failures.count {
                                Text("and \((totals.failed - result.failures.count).formatted()) more")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    }
                }
            }
        }
    }

    // MARK: - Storage

    @ViewBuilder
    private func storageRows(_ result: ReplicateTargetResult, phase: ReplicateRunState.Phase) -> some View {
        ForEach(Array(Self.storageLines(result, phase: phase).enumerated()), id: \.offset) { _, line in
            Group {
                switch line.kind {
                case .free: Label(line.text, systemImage: "checkmark.seal").foregroundStyle(.green)
                case .charged: Label(line.text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                case .unknown: Label(line.text, systemImage: "questionmark.circle").foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Pieces

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    static let neverTogether = "Replicate does not start while a backup, an iCloud import or a Messages scan is running, and they do not start while it runs. Stop ends the run cleanly, and Preview then continues where it left off."

    private var safetyPanel: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Label("What Replicate does and does not do", systemImage: "checkmark.shield").font(.headline)
                Text(Self.matchingRule)
                Text(Self.additiveRule)
                    .foregroundStyle(.secondary)
                Text(Self.albumsRule).foregroundStyle(.secondary)
                Text(Self.neverTogether).foregroundStyle(.secondary)
            }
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
        DisclosureGroup(title, isExpanded: $isOpen) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(albums.prefix(ReplicateView.albumListLimit).enumerated()), id: \.offset) { _, album in
                    HStack(alignment: .firstTextBaseline) {
                        Text(album.title.isEmpty ? "Untitled" : album.title)
                        Spacer()
                        // A held album adds nothing; what it would have received is what the owner weighs.
                        let count = album.held == nil ? album.adds : album.wouldAdd
                        Text("\(count.formatted()) item\(count == 1 ? "" : "s")\(album.held == nil ? "" : " not added")")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                    .font(.callout)
                }
                if albums.count > ReplicateView.albumListLimit {
                    Text("and \((albums.count - ReplicateView.albumListLimit).formatted()) more").font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .padding(.top, 4)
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

    static func confirmTitle(count: Int, account: String) -> String {
        ReplicateText.removalConfirmTitle(count: count, account: account)
    }

    var body: some View {
        let trash = plan?.removals.trash ?? []
        let byHand = plan?.removals.album ?? []
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "trash.circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 30))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(ReplicateText.removalSheetTitle(trash.count)).font(.title2.bold())
                    Text(accountTitle).foregroundStyle(.secondary)
                }
            }
            Text(ReplicateText.removalSheetIntro)
                .fixedSize(horizontal: false, vertical: true)
            if plan?.alarm == true {
                Banner(symbol: "exclamationmark.octagon.fill",
                       text: ReplicateText.removalSheetAlarm,
                       color: .red, title: "Look closely")
            }
            List {
                Section(ReplicateText.removalTrashHeader(trash.count)) {
                    ForEach(Array(trash.enumerated()), id: \.offset) { _, entry in
                        Text(entry.name.isEmpty ? "Unnamed file" : entry.name).textSelection(.enabled)
                    }
                }
                if !byHand.isEmpty {
                    Section(ReplicateText.removalByHandHeader(byHand.count)) {
                        ForEach(Array(byHand.enumerated()), id: \.offset) { _, entry in
                            Text("\(entry.name.isEmpty ? "Unnamed file" : entry.name), in \(entry.title)").textSelection(.enabled)
                        }
                    }
                }
            }
            .frame(minHeight: 220)
            HStack {
                Spacer()
                Button("Keep Everything", action: onCancel).keyboardShortcut(.cancelAction)
                Button(Self.confirmTitle(count: trash.count, account: accountTitle), role: .destructive, action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(trash.isEmpty)
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 560)
    }
}

/// Lists, by title, the existing albums that would get photos added because
/// their title matched. Confirming is the one way they are filled.
struct TitleFillSheet: View {
    let accountTitle: String
    let plan: ReplicateTargetPlan?
    let onConfirm: () -> Void
    let onCancel: () -> Void

    static func confirmTitle(count: Int, account: String) -> String {
        ReplicateText.titleFillsConfirmTitle(count: count, account: account)
    }

    var body: some View {
        let albums = plan?.albumsTitleMatched ?? []
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "rectangle.stack.badge.plus")
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 30))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(ReplicateText.titleSheetTitle(albums.count)).font(.title2.bold())
                    Text(accountTitle).foregroundStyle(.secondary)
                }
            }
            Text(ReplicateView.titleSheetIntro)
                .fixedSize(horizontal: false, vertical: true)
            Text(ReplicateView.sharedAlbumsSentence).fixedSize(horizontal: false, vertical: true)
            List {
                Section(ReplicateText.titleSheetHeader(albums.count)) {
                    ForEach(Array(albums.enumerated()), id: \.offset) { _, album in
                        HStack(alignment: .firstTextBaseline) {
                            Text(album.title.isEmpty ? "Untitled" : album.title).textSelection(.enabled)
                            Spacer()
                            Text("\(album.adds.formatted()) item\(album.adds == 1 ? "" : "s")").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }
            .frame(minHeight: 220)
            HStack {
                Spacer()
                Button("Not Now", action: onCancel).keyboardShortcut(.cancelAction)
                Button(Self.confirmTitle(count: albums.count, account: accountTitle), action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .disabled(albums.isEmpty)
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 560)
    }
}
