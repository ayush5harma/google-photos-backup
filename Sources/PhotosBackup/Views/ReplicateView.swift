import PhotosBackupCore
import SwiftUI

/// The sidebar's Replicate section: choose a reference account, preview what
/// the other accounts lack, and bring them in line (docs/REPLICATE.md).
struct ReplicateView: View {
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
            Text("Pick one account as the reference. Replicate brings every other account in line with it: the same photos, the same albums with the same contents, the same archive and favourites. It copies what was done in Google Photos itself, which a backup from this Mac's library does not.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var needsTwoAccounts: some View {
        Card {
            ContentUnavailableView {
                Label("Two Accounts Needed", systemImage: "person.2")
            } description: {
                Text("Replicate copies from one Google account to another. Sign in a second account in Settings, then come back.")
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
                Text("Nothing is changed on the reference account. It is only read.")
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
                       text: "The reference account was not read completely, so photos it did not return look as if they had been deleted, and may be listed for removal. Preview again before replicating, and check any removal list closely.",
                       color: .red, title: "Incomplete read")
            }
            if read.sharedAlbums > 0 {
                Text(Self.sharedAlbumsLine(read.sharedAlbums)).font(.callout).foregroundStyle(.secondary)
            }
            readFacts(read, isReference: true)
        }
    }

    static func unreadableLine(_ count: Int) -> String {
        "\(count.formatted()) could not be read and \(count == 1 ? "is" : "are") left alone"
    }

    static func sharedAlbumsLine(_ count: Int) -> String {
        "\(count.formatted()) shared album\(count == 1 ? "" : "s"); \(count == 1 ? "it is" : "they are") replicated as private albums"
    }

    /// Counts the read could not use, stated plainly; nothing when there are none.
    @ViewBuilder
    private func readFacts(_ read: SnapshotReport, isReference: Bool) -> some View {
        if read.untitled > 0 || read.unhashed > 0 || read.locked > 0 || read.unreadable > 0 || read.undecoded > 0 || (!isReference && !read.complete) {
            VStack(alignment: .leading, spacing: 2) {
                if !isReference && !read.complete { Text("This account was not read completely.") }
                if read.undecoded > 0 {
                    Text("\(read.undecoded.formatted()) row\(read.undecoded == 1 ? "" : "s") Google sent could not be read, so the read counts as incomplete")
                }
                if read.locked > 0 { Text("\(read.locked.formatted()) in the Locked Folder, left alone") }
                if read.unreadable > 0 { Text(Self.unreadableLine(read.unreadable)) }
                if read.untitled > 0 { Text("\(read.untitled.formatted()) album\(read.untitled == 1 ? "" : "s") without a title, which Replicate skips") }
                if read.unhashed > 0 { Text("\(read.unhashed.formatted()) item\(read.unhashed == 1 ? "" : "s") with no content hash, which Replicate cannot match and skips") }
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
                    Text("Reading the account again to see what is left and what the copies cost in storage.")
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
                Text("Google asked the app to slow down").font(.callout.weight(.semibold))
                HStack(spacing: 4) {
                    Text("Waiting")
                    Text(timerInterval: Date.now...max(hold.until, Date.now), countsDown: true).monospacedDigit()
                    Text((hold.threads > 0 ? "then trying again with \(hold.threads) at a time" : "then reading again") + " (retry \(hold.retry) of \(hold.of)).")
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
                           text: "A large share of this account would be moved to the trash. Check the list before confirming anything.",
                           color: .red, title: "Look closely at this one")
                }
                if let read = replicate.reads[account.id] { readFacts(read, isReference: false) }
                if plan.hasWork {
                    VStack(spacing: 8) {
                        row("Photos to copy", summary.copy == 0 ? "None" : "\(summary.copy.formatted()), \(summary.copyBytes.byteString)")
                        row("Albums to create", summary.albumsCreate.formatted())
                        row("Albums to fill", "\(summary.albumsFill.formatted()), \(summary.albumAdds.formatted()) items to add")
                        row("Archive changes", summary.archive.formatted())
                        row("Favourite changes", summary.favourite.formatted())
                    }
                } else {
                    Text("Nothing to copy or change.").foregroundStyle(.secondary)
                }
                albumNotes(account, plan)
                removalsRow(account, plan)
                if plan.skipped.targetTrashed > 0 || plan.skipped.untitledAlbums > 0 || plan.skipped.unhashed > 0 || plan.skipped.unreadable > 0 {
                    Divider()
                    VStack(alignment: .leading, spacing: 2) {
                        if plan.skipped.targetTrashed > 0 {
                            Text("\(plan.skipped.targetTrashed.formatted()) already in this account's trash, not restored")
                        }
                        if plan.skipped.untitledAlbums > 0 { Text("\(plan.skipped.untitledAlbums.formatted()) albums without a title, skipped") }
                        if plan.skipped.unhashed > 0 { Text("\(plan.skipped.unhashed.formatted()) items Replicate cannot match by content, skipped") }
                        if plan.skipped.unreadable > 0 { Text(Self.unreadableLine(plan.skipped.unreadable)) }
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
                    Label("\(albums.count.formatted()) album\(albums.count == 1 ? "" : "s") will get the photos added",
                          systemImage: "checkmark.circle.fill")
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

    static let titleFillsUnconfirmed = "These albums have the same title as one of the reference account's, but Replicate did not pair them. Until you confirm them, nothing is added to them in this run, and they are offered again at the next preview."
    static let titleSheetIntro = "Each of these albums on this account has the same title as one of the reference account's. Replicate did not make them. Google's record marks none of them as shared, and an album it marks as shared is never filled and is not listed here. If you know one of these is shared, do not confirm."
    static let pairedAlbumsNote = "Replicate keeps adding to these albums. If you share one from this account later, Replicate stops adding to it at the next preview that reads it as shared and lists it as left alone. What was added before you shared it is shared with the rest of the album."
    static let leftOutDuringRun = "This account stopped being a target while the run was going (it was unticked, left out of backups or signed out), so it was not changed from then on. What was done before is counted above."
    static let sharedAlbumsSentence = "An album you have shared from this account shows whatever is added to it to the people it is shared with."

    static let albumListUnreadable = "The list of album titles could not be read."

    /// What is said when the album lists are not whole, from the plan's own
    /// counts: the bridge holds what it held whether or not it can be listed.
    static func unlistedAlbumLines(_ plan: ReplicateTargetPlan) -> [String] {
        guard plan.albumsUnlisted else { return [] }
        var lines = [albumListUnreadable]
        let titles = plan.summary.titleFills
        if titles > 0 { lines.append(titleFillsUnlisted(titles)) }
        let shared = max(plan.summary.albumsHeldShared, plan.albumsHeldShared.count)
        if shared > 0 { lines.append(heldSharedLine(shared)) }
        let untitled = max(plan.summary.albumsHeldUntitled, plan.albumsHeldUntitled.count)
        if untitled > 0 { lines.append(heldUntitledCount(untitled)) }
        return lines
    }

    /// `heldUntitledNote` for a preview that cannot list the titles under it.
    static func heldUntitledCount(_ count: Int) -> String {
        "\(count.formatted()) album\(count == 1 ? " is" : "s are") not created on this account: an album without a title there already holds some of the same photos. Give that album a title in Google Photos, or remove it, and preview again."
    }

    static func titleFillsUnlisted(_ count: Int) -> String {
        "\(count.formatted()) album\(count == 1 ? "" : "s") matched by title could not be listed, so nothing is added to \(count == 1 ? "it" : "them")."
    }

    static func heldSharedLine(_ count: Int) -> String {
        "\(count.formatted()) album\(count == 1 ? " is" : "s are") left alone on this account because \(count == 1 ? "it is shared or holds" : "they are shared or hold") other people's photos."
    }

    /// Said once above the list of albums not created for this reason; the titles below it are the albums to look for.
    static let heldUntitledNote = "Not created: an album without a title on this account already holds some of these photos, so it may be the same album. Give that album a title in Google Photos, or remove it, and preview again."

    /// An album the bridge held for a reason this version does not know: held, never filled or created.
    static func heldUnknownLine(_ count: Int) -> String {
        "\(count.formatted()) album\(count == 1 ? " is" : "s are") held back on this account for a reason this version of Photos Backup does not know, so nothing is created or added."
    }

    /// Past this many the list says "and N more": a plan can hold hundreds.
    static let albumListLimit = 500
    static let albumListOpenLimit = 12

    static func albumCreateHeld(_ hold: ReplicatePlanHeld.AlbumCreate) -> String {
        let why: String
        switch hold {
        case .targetIncomplete: why = "because its own albums could not all be read"
        case .targetUntitled: why = "because it has albums without a title, so one of the same name cannot be ruled out"
        case .other: why = "because Replicate could not rule out that an album of that name exists"
        }
        return "No albums will be created on this account in this run, \(why)."
    }

    static func titleFillsUnconfirmedResult(_ count: Int) -> String {
        "\(count.formatted()) album\(count == 1 ? "" : "s") matched by title \(count == 1 ? "was" : "were") not filled, because you did not confirm \(count == 1 ? "it" : "them"). Nothing was added to \(count == 1 ? "it" : "them"), and the next preview offers \(count == 1 ? "it" : "them") again."
    }

    static func flagsFailedResult(_ count: Int) -> String {
        "Google refused \(count.formatted()) archive or favourite change\(count == 1 ? "" : "s"). The run went on; a new preview shows whether \(count == 1 ? "it" : "they") still need doing."
    }

    static let removalsHeld = "No removals are proposed, because the reference account could not be read completely. There is nothing to confirm."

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
                            Label("\(plan.removalCount.formatted()) item\(plan.removalCount == 1 ? "" : "s") will be moved to the trash",
                                  systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("Undo") { replicate.withdrawRemovals(for: account.id) }
                                .disabled(replicate.isRunning)
                        }
                    } else if plan.removalsUnlisted {
                        Text("\(summary.trash.formatted()) removal\(summary.trash == 1 ? "" : "s") planned, but the list could not be read, so none will be applied.")
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text("\(summary.trash.formatted()) to move to the trash. Without your confirmation, nothing is removed, and the removals stay listed here until you confirm them.")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button("Review\u{2026}") { reviewing = ReviewTarget(id: account.id, title: account.title) }
                                .disabled(!replicate.canConfirm)
                        }
                    }
                }
                if summary.albumRemovals > 0 {
                    Text("\(summary.albumRemovals.formatted()) item\(summary.albumRemovals == 1 ? "" : "s") to take out of albums: do by hand in Google Photos. Replicate cannot do this yet.")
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
                if totals.removalsUnconfirmed > 0 {
                    Text("\(totals.removalsUnconfirmed.formatted()) planned removals were left alone, as you did not confirm them. They stay listed, and the next preview proposes them again until you confirm them.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if result.leftOutDuringRun {
                    Text(Self.leftOutDuringRun).font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if result.countsAreLowerBound {
                    Text(Self.lowerBoundNote(result, phase: replicate.state.phase))
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if result.confirmationLapsed {
                    Text("Google asked the app to slow down and the plan was made again. It listed removals you had not seen, so this account went on without removals. Preview again to review them.")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if totals.removalsStillInReference > 0 {
                    Text("\(totals.removalsStillInReference.formatted()) item\(totals.removalsStillInReference == 1 ? "" : "s") planned for the trash turned out to be in the reference account still, so \(totals.removalsStillInReference == 1 ? "it was" : "they were") left alone and stay\(totals.removalsStillInReference == 1 ? "s" : "") pending.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if totals.removalsUnchecked > 0 {
                    Text("\(totals.removalsUnchecked.formatted()) item\(totals.removalsUnchecked == 1 ? "" : "s") planned for the trash could not be checked against the reference account, so \(totals.removalsUnchecked == 1 ? "it was" : "they were") left alone and stay\(totals.removalsUnchecked == 1 ? "s" : "") pending.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if totals.titleFillsUnconfirmed > 0 {
                    Text(Self.titleFillsUnconfirmedResult(totals.titleFillsUnconfirmed))
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if result.titleFillsLapsed {
                    Text("Google asked the app to slow down and the plan was made again. It matched albums by title that you had not seen, so this account went on without adding to them. Preview again to review them.")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if totals.flagsFailed > 0 {
                    Text(Self.flagsFailedResult(totals.flagsFailed))
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if totals.albumsAdopted > 0 {
                    Text("Google made \(totals.albumsAdopted.formatted()) album\(totals.albumsAdopted == 1 ? "" : "s") although it answered with an error. Replicate kept \(totals.albumsAdopted == 1 ? "it" : "them") instead of creating another.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if totals.albumRemovalsUnsupported > 0 {
                    Text("\(totals.albumRemovalsUnsupported.formatted()) items still to take out of albums by hand.")
                        .font(.callout).foregroundStyle(.secondary)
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

    // MARK: - What a result may claim

    private static func isRunning(_ phase: ReplicateRunState.Phase) -> Bool {
        switch phase {
        case .reading, .applying, .verifying: true
        case .idle, .planned, .finished, .failed: false
        }
    }

    /// Only a fresh read says how the account stands. Without one the run is
    /// stopped, failed or still going: never "Done".
    static func resultHeading(_ result: ReplicateTargetResult, phase: ReplicateRunState.Phase) -> String {
        if result.leftOutDuringRun { return "Left out" }
        if let left = result.left { return left.isEmpty ? "In line" : "Some work left" }
        switch phase {
        case .failed(.stopped): return result.countsAreLowerBound ? "Stopped" : "Not checked"
        case .failed: return result.countsAreLowerBound ? "Failed" : "Not checked"
        default: return "Not checked yet"
        }
    }

    struct ResultRow: Equatable {
        var label: String
        var value: String
    }

    /// The counts of one target. Trash, archive and favourite changes come
    /// only in `replicate_done`, which a stopped or failed try never sends, so
    /// a 0 there is a count that was not received.
    static func resultRows(_ result: ReplicateTargetResult) -> [ResultRow] {
        let totals = result.totals
        let short = result.countsAreLowerBound
        func count(_ value: Int) -> String {
            guard short else { return value.formatted() }
            return value > 0 ? "at least \(value.formatted())" : "not known"
        }
        func pair(_ first: Int, _ second: Int) -> String {
            short && first == 0 && second == 0 ? "not known" : "\(count(first)), \(count(second))"
        }
        var rows = [ResultRow(label: "Photos copied", value: count(totals.copied))]
        if totals.existing > 0 { rows.append(ResultRow(label: "Already there", value: count(totals.existing))) }
        rows.append(ResultRow(label: "Failed", value: count(totals.failed)))
        rows.append(ResultRow(label: "Albums created, filled", value: pair(totals.albumsCreated, totals.albumsFilled)))
        if totals.albumsFailed > 0 { rows.append(ResultRow(label: "Albums that failed", value: count(totals.albumsFailed))) }
        rows.append(ResultRow(label: "Archive, favourites changed",
                              value: pair(totals.archived + totals.unarchived, totals.favourited + totals.unfavourited)))
        // A confirmation that lapsed on a retry had been sent with the first try.
        if result.removalsConfirmed || totals.trashed > 0 || (short && result.confirmationLapsed) {
            rows.append(ResultRow(label: "Moved to the trash", value: count(totals.trashed)))
        }
        return rows
    }

    static func lowerBoundNote(_ result: ReplicateTargetResult, phase: ReplicateRunState.Phase) -> String {
        let short = "Google asked the app to slow down or a step ended early, so these counts may be short."
        if result.left != nil { return short + " The check below, made by reading the account again, is what is true." }
        // An account left out during the run is not read again.
        if isRunning(phase) && !result.leftOutDuringRun { return short + " The account is read again after the copies." }
        return short + " The account was not read again, so nothing here is checked. Preview again to see what is left."
    }

    static let chargeNotChecked = "The account was not read again, so the charge of the copies is not known."
    static let chargeNotCheckedYet = "The charge of the copies is checked when the account is read again."

    static func storageLines(_ result: ReplicateTargetResult, phase: ReplicateRunState.Phase) -> [StorageLine] {
        guard result.left == nil else { return storageLines(result.charge, everyCopyReported: !result.countsAreLowerBound) }
        // Left out before anything was sent to it: there are no copies to ask about.
        if result.leftOutDuringRun && result.totals.copied == 0 && !result.countsAreLowerBound { return [] }
        let coming = isRunning(phase) && !result.leftOutDuringRun
        return [StorageLine(kind: .unknown, text: coming ? chargeNotCheckedYet : chargeNotChecked)]
    }

    struct StorageLine: Equatable {
        enum Kind: Equatable { case free, charged, unknown }
        var kind: Kind
        var text: String
    }

    static let nothingCharged = "Nothing the copies added counts against this account's storage."
    static let chargeUnread = "Storage charged for the copies could not be read."
    static let chargeReadIncomplete = "The account was not read completely, so it is not known that no copy is charged."
    static let chargeUnreported = "A step ended early, so there may be copies the app was not told about; their charge is not known."

    static func copiesNotFoundLine(_ count: Int, of copies: Int) -> String {
        "\(count.formatted()) of \(copies.formatted()) cop\(copies == 1 ? "y was" : "ies were") not found again, so \(count == 1 ? "its" : "their") charge is not known."
    }

    static func chargeUnreadableLine(_ count: Int, of copies: Int) -> String {
        "The charge of \(count.formatted()) of \(copies.formatted()) cop\(copies == 1 ? "y" : "ies") could not be read, so it is not known."
    }

    /// What the page says about the copies' storage. The reassuring line is
    /// ReplicateCharge's decision; anything short of it says what is not known.
    static func storageLines(_ charge: ReplicateCharge?, everyCopyReported: Bool) -> [StorageLine] {
        guard let charge else { return [StorageLine(kind: .unknown, text: chargeUnread)] }
        if charge.confirmsNothingCharged(everyCopyReported: everyCopyReported) { return [StorageLine(kind: .free, text: nothingCharged)] }
        var lines: [StorageLine] = []
        if charge.items > 0 {
            lines.append(StorageLine(kind: .charged, text: "\(charge.items.formatted()) copied item\(charge.items == 1 ? "" : "s") count against this account's storage: \(charge.bytes.byteString)."))
        }
        if charge.notFound > 0 { lines.append(StorageLine(kind: .unknown, text: copiesNotFoundLine(charge.notFound, of: charge.copies))) }
        if charge.unreadable > 0 { lines.append(StorageLine(kind: .unknown, text: chargeUnreadableLine(charge.unreadable, of: charge.copies))) }
        if !charge.complete && charge.notFound == 0 && charge.unreadable == 0 { lines.append(StorageLine(kind: .unknown, text: chargeReadIncomplete)) }
        if !everyCopyReported { lines.append(StorageLine(kind: .unknown, text: chargeUnreported)) }
        return lines
    }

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

    /// What a fresh plan still finds. Albums held back are work deliberately not
    /// done, so they never make the account "Some work left", but the owner is told
    /// the one that is theirs to resolve (the untitled album) rather than "nothing is left".
    static func leftReading(_ left: ReplicatePlanSummary) -> String {
        let base = left.isEmpty ? "Checked again: nothing is left to do." : leftLine(left)
        guard left.albumsHeldUntitled > 0 else { return base }
        return base + " " + heldUntitledResult(left.albumsHeldUntitled)
    }

    static func heldUntitledResult(_ count: Int) -> String {
        "\(count.formatted()) album\(count == 1 ? " was" : "s were") not created on purpose: an album without a title on this account already holds some of the same photos. Give the untitled album a title in Google Photos, or remove it, and preview again."
    }

    private static func leftLine(_ left: ReplicatePlanSummary) -> String {
        var parts: [String] = []
        if left.copy > 0 { parts.append("\(left.copy.formatted()) photo\(left.copy == 1 ? "" : "s") to copy") }
        func counted(_ count: Int, _ noun: String) -> String { "\(count.formatted()) \(noun)\(count == 1 ? "" : "s")" }
        if left.albumsCreate + left.albumsFill > 0 { parts.append(counted(left.albumsCreate + left.albumsFill, "album") + " to create or fill") }
        if left.archive + left.favourite > 0 { parts.append(counted(left.archive + left.favourite, "archive or favourite change")) }
        if left.trash > 0 { parts.append(counted(left.trash, "removal")) }
        if left.albumRemovals > 0 { parts.append(counted(left.albumRemovals, "album removal") + " to do by hand") }
        return "Checked again: left to do, " + parts.joined(separator: ", ") + ". Preview again to continue."
    }

    // MARK: - Pieces

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    static let albumsRule = "An album of the same title that already exists on another account gets photos only when you confirm it for that account. An album that is shared, or that holds other people's photos, is never filled: for a title match a private album is made instead, and an album paired earlier is left alone and nothing is created."
    static let neverTogether = "Replicate does not start while a backup, an iCloud import or a Messages scan is running, and they do not start while it runs. Stop ends the run cleanly, and Preview then continues where it left off."

    private var safetyPanel: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Label("What Replicate does and does not do", systemImage: "checkmark.shield").font(.headline)
                Text("Photos are matched by their content, never by name. Every copy is uploaded the way a backup's original-quality upload is, so it is not meant to be charged to storage; after a run each target is read again and any charge is shown.")
                Text("Replicate only adds, unless you confirm a list of removals for an account. A removal moves an item to that account's trash, and only for items the reference account has dropped since the last Replicate. Taking an item out of an album, and restoring from a trash, are not available yet.")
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

    /// The confirming action says how many and where: "Move 12 items to the
    /// trash on jane@example.com".
    static func confirmTitle(count: Int, account: String) -> String {
        "Move \(count.formatted()) item\(count == 1 ? "" : "s") to the trash on \(account)"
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
                    Text("Move \(trash.count.formatted()) item\(trash.count == 1 ? "" : "s") to the trash?").font(.title2.bold())
                    Text(accountTitle).foregroundStyle(.secondary)
                }
            }
            Text("These were in the reference account when Replicate last ran and are gone from it now. They would be moved to this account's trash, where Google keeps them for 60 days. Nothing else is removed.")
                .fixedSize(horizontal: false, vertical: true)
            if plan?.alarm == true {
                Banner(symbol: "exclamationmark.octagon.fill",
                       text: "This is a large share of the account. Make sure these are items you meant to delete.",
                       color: .red, title: "Look closely")
            }
            List {
                Section("To the trash (\(trash.count.formatted()))") {
                    ForEach(Array(trash.enumerated()), id: \.offset) { _, entry in
                        Text(entry.name.isEmpty ? "Unnamed file" : entry.name).textSelection(.enabled)
                    }
                }
                if !byHand.isEmpty {
                    Section("Not applied: take out of albums by hand (\(byHand.count.formatted()))") {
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

    /// The confirming action says how many and where: "Add to these 3 albums
    /// on jane@example.com".
    static func confirmTitle(count: Int, account: String) -> String {
        "Add to \(count == 1 ? "this" : "these \(count.formatted())") album\(count == 1 ? "" : "s") on \(account)"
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
                    Text("Add photos to \(albums.count.formatted()) existing album\(albums.count == 1 ? "" : "s")?").font(.title2.bold())
                    Text(accountTitle).foregroundStyle(.secondary)
                }
            }
            Text(ReplicateView.titleSheetIntro)
                .fixedSize(horizontal: false, vertical: true)
            Text(ReplicateView.sharedAlbumsSentence).fixedSize(horizontal: false, vertical: true)
            List {
                Section("Albums that get photos added (\(albums.count.formatted()))") {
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

extension ReplicatePhase {
    var label: String {
        switch self {
        case .copy: "Copying photos"
        case .albums: "Albums"
        case .archive: "Archive"
        case .favourite: "Favourites"
        case .removals: "Moving to the trash"
        case .unknown: "Working"
        }
    }
}
