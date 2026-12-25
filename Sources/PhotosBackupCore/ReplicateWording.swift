import Foundation

/// What the Replicate page says, on every Apple device: the sentences and the
/// rules that pick them, so the Mac and iOS pages cannot drift apart on what a
/// run may claim. A page takes them by conforming (`ReplicateView.nothingCharged`);
/// `ReplicateText` is the same set for code that has no page.
public protocol ReplicateWording {}

public enum ReplicateText: ReplicateWording {}

public struct ReplicateResultRow: Equatable, Sendable {
    public var label: String
    public var value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

public struct ReplicateStorageLine: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case free, charged, unknown }
    public var kind: Kind
    public var text: String

    public init(kind: Kind, text: String) {
        self.kind = kind
        self.text = text
    }
}

/// One sentence under a target's counts; `warning` asks for the page's warning colour.
public struct ReplicateNote: Equatable, Sendable {
    public var text: String
    public var warning: Bool

    public init(_ text: String, warning: Bool = false) {
        self.text = text
        self.warning = warning
    }
}

private func plural(_ count: Int, _ one: String, _ many: String) -> String { count == 1 ? one : many }

private func byteCount(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

extension ReplicatePhase {
    public var label: String {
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

extension ReplicateWording {
    public typealias ResultRow = ReplicateResultRow
    public typealias StorageLine = ReplicateStorageLine

    // MARK: - The page

    /// `device` is how this platform names itself: "this Mac", "this iPhone".
    public static func introduction(device: String) -> String {
        "Pick one account as the reference. Replicate brings every other account in line with it: the same photos, the same albums with the same contents, the same archive and favourites. It copies what was done in Google Photos itself, which a backup from \(device)'s library does not."
    }

    public static var needsTwoAccountsText: String { "Replicate copies from one Google account to another. Sign in a second account in Settings, then come back." }
    public static var referenceIsOnlyRead: String { "Nothing is changed on the reference account. It is only read." }
    public static var matchingRule: String { "Photos are matched by their content, never by name. Every copy is uploaded the way a backup's original-quality upload is, so it is not meant to be charged to storage; after a run each target is read again and any charge is shown." }
    public static var additiveRule: String { "Replicate only adds, unless you confirm a list of removals for an account. A removal moves an item to that account's trash, and only for items the reference account has dropped since the last Replicate. Taking an item out of an album, and restoring from a trash, are not available yet." }
    public static var albumsRule: String { "An album of the same title that already exists on another account gets photos only when you confirm it for that account. An album that is shared, or that holds other people's photos, is never filled: for a title match a private album is made instead, and an album paired earlier is left alone and nothing is created." }

    // MARK: - What a read found

    public static var incompleteRead: String { "The reference account was not read completely, so photos it did not return look as if they had been deleted, and may be listed for removal. Preview again before replicating, and check any removal list closely." }

    public static func unreadableLine(_ count: Int) -> String {
        "\(count.formatted()) could not be read and \(plural(count, "is", "are")) left alone"
    }

    public static func sharedAlbumsLine(_ count: Int) -> String {
        "\(count.formatted()) shared album\(plural(count, "", "s")); \(plural(count, "it is", "they are")) replicated as private albums"
    }

    /// Counts the read could not use, stated plainly; empty when there are none.
    public static func readFactLines(_ read: SnapshotReport, isReference: Bool) -> [String] {
        var lines: [String] = []
        if !isReference && !read.complete { lines.append("This account was not read completely.") }
        if read.undecoded > 0 {
            lines.append("\(read.undecoded.formatted()) row\(plural(read.undecoded, "", "s")) Google sent could not be read, so the read counts as incomplete")
        }
        if read.locked > 0 { lines.append("\(read.locked.formatted()) in the Locked Folder, left alone") }
        if read.unreadable > 0 { lines.append(unreadableLine(read.unreadable)) }
        if read.untitled > 0 { lines.append("\(read.untitled.formatted()) album\(plural(read.untitled, "", "s")) without a title, which Replicate skips") }
        if read.unhashed > 0 { lines.append("\(read.unhashed.formatted()) item\(plural(read.unhashed, "", "s")) with no content hash, which Replicate cannot match and skips") }
        return lines
    }

    // MARK: - A plan

    public static var planAlarm: String { "A large share of this account would be moved to the trash. Check the list before confirming anything." }
    public static var nothingToDo: String { "Nothing to copy or change." }

    public static func planRows(_ summary: ReplicatePlanSummary) -> [ResultRow] {
        [ResultRow(label: "Photos to copy", value: summary.copy == 0 ? "None" : "\(summary.copy.formatted()), \(byteCount(summary.copyBytes))"),
         ResultRow(label: "Albums to create", value: summary.albumsCreate.formatted()),
         ResultRow(label: "Albums to fill", value: "\(summary.albumsFill.formatted()), \(summary.albumAdds.formatted()) items to add"),
         ResultRow(label: "Archive changes", value: summary.archive.formatted()),
         ResultRow(label: "Favourite changes", value: summary.favourite.formatted())]
    }

    /// What the plan left out on purpose.
    public static func skippedLines(_ skipped: ReplicatePlanSkipped) -> [String] {
        var lines: [String] = []
        if skipped.targetTrashed > 0 { lines.append("\(skipped.targetTrashed.formatted()) already in this account's trash, not restored") }
        if skipped.untitledAlbums > 0 { lines.append("\(skipped.untitledAlbums.formatted()) albums without a title, skipped") }
        if skipped.unhashed > 0 { lines.append("\(skipped.unhashed.formatted()) items Replicate cannot match by content, skipped") }
        if skipped.unreadable > 0 { lines.append(unreadableLine(skipped.unreadable)) }
        return lines
    }

    // MARK: - Albums

    public static var titleFillsUnconfirmed: String { "These albums have the same title as one of the reference account's, but Replicate did not pair them. Until you confirm them, nothing is added to them in this run, and they are offered again at the next preview." }
    public static var titleSheetIntro: String { "Each of these albums on this account has the same title as one of the reference account's. Replicate did not make them. Google's record marks none of them as shared, and an album it marks as shared is never filled and is not listed here. If you know one of these is shared, do not confirm." }
    public static var pairedAlbumsNote: String { "Replicate keeps adding to these albums. If you share one from this account later, Replicate stops adding to it at the next preview that reads it as shared and lists it as left alone. What was added before you shared it is shared with the rest of the album." }
    public static var sharedAlbumsSentence: String { "An album you have shared from this account shows whatever is added to it to the people it is shared with." }
    public static var albumListUnreadable: String { "The list of album titles could not be read." }

    /// Past this many the list says "and N more": a plan can hold hundreds.
    public static var albumListLimit: Int { 500 }
    public static var albumListOpenLimit: Int { 12 }

    /// What is said when the album lists are not whole, from the plan's own
    /// counts: the bridge holds what it held whether or not it can be listed.
    public static func unlistedAlbumLines(_ plan: ReplicateTargetPlan) -> [String] {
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
    public static func heldUntitledCount(_ count: Int) -> String {
        "\(count.formatted()) album\(plural(count, " is", "s are")) not created on this account: an album without a title there already holds some of the same photos. Give that album a title in Google Photos, or remove it, and preview again."
    }

    public static func titleFillsUnlisted(_ count: Int) -> String {
        "\(count.formatted()) album\(plural(count, "", "s")) matched by title could not be listed, so nothing is added to \(plural(count, "it", "them"))."
    }

    public static func heldSharedLine(_ count: Int) -> String {
        "\(count.formatted()) album\(plural(count, " is", "s are")) left alone on this account because \(plural(count, "it is shared or holds", "they are shared or hold")) other people's photos."
    }

    /// Said once above the list of albums not created for this reason; the titles below it are the albums to look for.
    public static var heldUntitledNote: String { "Not created: an album without a title on this account already holds some of these photos, so it may be the same album. Give that album a title in Google Photos, or remove it, and preview again." }

    /// An album the bridge held for a reason this version does not know: held, never filled or created.
    public static func heldUnknownLine(_ count: Int) -> String {
        "\(count.formatted()) album\(plural(count, " is", "s are")) held back on this account for a reason this version of Photos Backup does not know, so nothing is created or added."
    }

    public static func albumCreateHeld(_ hold: ReplicatePlanHeld.AlbumCreate) -> String {
        let why: String
        switch hold {
        case .targetIncomplete: why = "because its own albums could not all be read"
        case .targetUntitled: why = "because it has albums without a title, so one of the same name cannot be ruled out"
        case .other: why = "because Replicate could not rule out that an album of that name exists"
        }
        return "No albums will be created on this account in this run, \(why)."
    }

    public static func titleFillsConfirmedLine(_ count: Int) -> String {
        "\(count.formatted()) album\(plural(count, "", "s")) will get the photos added"
    }

    public static func titleSheetTitle(_ count: Int) -> String {
        "Add photos to \(count.formatted()) existing album\(plural(count, "", "s"))?"
    }

    public static func titleSheetHeader(_ count: Int) -> String { "Albums that get photos added (\(count.formatted()))" }

    /// The confirming action says how many and where: "Add to these 3 albums
    /// on jane@example.com".
    public static func titleFillsConfirmTitle(count: Int, account: String) -> String {
        "Add to \(count == 1 ? "this" : "these \(count.formatted())") album\(plural(count, "", "s")) on \(account)"
    }

    // MARK: - Removals

    public static var removalsHeld: String { "No removals are proposed, because the reference account could not be read completely. There is nothing to confirm." }
    public static var removalSheetIntro: String { "These were in the reference account when Replicate last ran and are gone from it now. They would be moved to this account's trash, where Google keeps them for 60 days. Nothing else is removed." }
    public static var removalSheetAlarm: String { "This is a large share of the account. Make sure these are items you meant to delete." }

    public static func removalsConfirmedLine(_ count: Int) -> String {
        "\(count.formatted()) item\(plural(count, "", "s")) will be moved to the trash"
    }

    public static func removalsUnlistedLine(_ count: Int) -> String {
        "\(count.formatted()) removal\(plural(count, "", "s")) planned, but the list could not be read, so none will be applied."
    }

    public static func removalsAwaitingLine(_ count: Int) -> String {
        "\(count.formatted()) to move to the trash. Without your confirmation, nothing is removed, and the removals stay listed here until you confirm them."
    }

    public static func albumRemovalsLine(_ count: Int) -> String {
        "\(count.formatted()) item\(plural(count, "", "s")) to take out of albums: do by hand in Google Photos. Replicate cannot do this yet."
    }

    public static func removalSheetTitle(_ count: Int) -> String {
        "Move \(count.formatted()) item\(plural(count, "", "s")) to the trash?"
    }

    public static func removalTrashHeader(_ count: Int) -> String { "To the trash (\(count.formatted()))" }
    public static func removalByHandHeader(_ count: Int) -> String { "Not applied: take out of albums by hand (\(count.formatted()))" }

    /// The confirming action says how many and where: "Move 12 items to the
    /// trash on jane@example.com".
    public static func removalConfirmTitle(count: Int, account: String) -> String {
        "Move \(count.formatted()) item\(plural(count, "", "s")) to the trash on \(account)"
    }

    // MARK: - Progress

    public static var slowDownTitle: String { "Google asked the app to slow down" }
    public static var verifyingText: String { "Reading the account again to see what is left and what the copies cost in storage." }

    public static func holdFollowUp(_ hold: ReplicateHold) -> String {
        (hold.threads > 0 ? "then trying again with \(hold.threads) at a time" : "then reading again") + " (retry \(hold.retry) of \(hold.of))."
    }

    // MARK: - What a result may claim

    static func isRunning(_ phase: ReplicateRunState.Phase) -> Bool {
        switch phase {
        case .reading, .applying, .verifying: true
        case .idle, .planned, .finished, .failed: false
        }
    }

    /// Only a fresh read says how the account stands. Without one the run is
    /// stopped, failed or still going: never "Done".
    public static func resultHeading(_ result: ReplicateTargetResult, phase: ReplicateRunState.Phase) -> String {
        if result.leftOutDuringRun { return "Left out" }
        if let left = result.left { return left.isEmpty ? "In line" : "Some work left" }
        switch phase {
        case .failed(.stopped): return result.countsAreLowerBound ? "Stopped" : "Not checked"
        case .failed: return result.countsAreLowerBound ? "Failed" : "Not checked"
        default: return "Not checked yet"
        }
    }

    /// The counts of one target. Trash, archive and favourite changes come
    /// only in `replicate_done`, which a stopped or failed try never sends, so
    /// a 0 there is a count that was not received.
    public static func resultRows(_ result: ReplicateTargetResult) -> [ResultRow] {
        let totals = result.totals
        let short = result.countsAreLowerBound
        let count = result.countText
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
        if result.removalsSent {
            rows.append(ResultRow(label: "Moved to the trash", value: count(totals.trashed)))
        }
        return rows
    }

    public static var leftOutDuringRun: String { "This account stopped being a target while the run was going (it was unticked, left out of backups or signed out), so it was not changed from then on. What was done before is counted above." }

    public static func lowerBoundNote(_ result: ReplicateTargetResult, phase: ReplicateRunState.Phase) -> String {
        let short = "Google asked the app to slow down or a step ended early, so these counts may be short."
        if result.left != nil { return short + " The check below, made by reading the account again, is what is true." }
        // An account left out during the run is not read again.
        if isRunning(phase) && !result.leftOutDuringRun { return short + " The account is read again after the copies." }
        return short + " The account was not read again, so nothing here is checked. Preview again to see what is left."
    }

    public static func titleFillsUnconfirmedResult(_ count: Int) -> String {
        "\(count.formatted()) album\(plural(count, "", "s")) matched by title \(plural(count, "was", "were")) not filled, because you did not confirm \(plural(count, "it", "them")). Nothing was added to \(plural(count, "it", "them")), and the next preview offers \(plural(count, "it", "them")) again."
    }

    public static func flagsFailedResult(_ count: Int) -> String {
        "Google refused \(count.formatted()) archive or favourite change\(plural(count, "", "s")). The run went on; a new preview shows whether \(plural(count, "it", "they")) still need doing."
    }

    /// Everything to say under a target's counts, in the order it is read.
    public static func resultNotes(_ result: ReplicateTargetResult, phase: ReplicateRunState.Phase) -> [ReplicateNote] {
        let totals = result.totals
        var notes: [ReplicateNote] = []
        if totals.removalsUnconfirmed > 0 {
            notes.append(ReplicateNote("\(totals.removalsUnconfirmed.formatted()) planned removals were left alone, as you did not confirm them. They stay listed, and the next preview proposes them again until you confirm them."))
        }
        if result.leftOutDuringRun { notes.append(ReplicateNote(leftOutDuringRun, warning: true)) }
        if result.countsAreLowerBound { notes.append(ReplicateNote(lowerBoundNote(result, phase: phase), warning: true)) }
        if result.confirmationLapsed {
            notes.append(ReplicateNote("Google asked the app to slow down and the plan was made again. It listed removals you had not seen, so this account went on without removals. Preview again to review them.", warning: true))
        }
        let still = totals.removalsStillInReference
        if still > 0 {
            notes.append(ReplicateNote("\(still.formatted()) item\(plural(still, "", "s")) planned for the trash turned out to be in the reference account still, so \(plural(still, "it was", "they were")) left alone and stay\(plural(still, "s", "")) pending."))
        }
        let unchecked = totals.removalsUnchecked
        if unchecked > 0 {
            notes.append(ReplicateNote("\(unchecked.formatted()) item\(plural(unchecked, "", "s")) planned for the trash could not be checked against the reference account, so \(plural(unchecked, "it was", "they were")) left alone and stay\(plural(unchecked, "s", "")) pending."))
        }
        if totals.titleFillsUnconfirmed > 0 { notes.append(ReplicateNote(titleFillsUnconfirmedResult(totals.titleFillsUnconfirmed))) }
        if result.titleFillsLapsed {
            notes.append(ReplicateNote("Google asked the app to slow down and the plan was made again. It matched albums by title that you had not seen, so this account went on without adding to them. Preview again to review them.", warning: true))
        }
        if totals.flagsFailed > 0 { notes.append(ReplicateNote(flagsFailedResult(totals.flagsFailed))) }
        let adopted = totals.albumsAdopted
        if adopted > 0 {
            notes.append(ReplicateNote("Google made \(adopted.formatted()) album\(plural(adopted, "", "s")) although it answered with an error. Replicate kept \(plural(adopted, "it", "them")) instead of creating another."))
        }
        if totals.albumRemovalsUnsupported > 0 {
            notes.append(ReplicateNote("\(totals.albumRemovalsUnsupported.formatted()) item\(plural(totals.albumRemovalsUnsupported, "", "s")) still to take out of albums by hand."))
        }
        return notes
    }

    // MARK: - Storage

    public static var chargeNotChecked: String { "The account was not read again, so the charge of the copies is not known." }
    public static var chargeNotCheckedYet: String { "The charge of the copies is checked when the account is read again." }
    public static var nothingCharged: String { "Nothing the copies added counts against this account's storage." }
    public static var chargeUnread: String { "Storage charged for the copies could not be read." }
    public static var chargeReadIncomplete: String { "The account was not read completely, so it is not known that no copy is charged." }
    public static var chargeUnreported: String { "A step ended early, so there may be copies the app was not told about; their charge is not known." }

    public static func copiesNotFoundLine(_ count: Int, of copies: Int) -> String {
        "\(count.formatted()) of \(copies.formatted()) cop\(plural(copies, "y was", "ies were")) not found again, so \(plural(count, "its", "their")) charge is not known."
    }

    public static func chargeUnreadableLine(_ count: Int, of copies: Int) -> String {
        "The charge of \(count.formatted()) of \(copies.formatted()) cop\(plural(copies, "y", "ies")) could not be read, so it is not known."
    }

    public static func storageLines(_ result: ReplicateTargetResult, phase: ReplicateRunState.Phase) -> [StorageLine] {
        guard result.left == nil else { return storageLines(result.charge, everyCopyReported: !result.countsAreLowerBound) }
        // Left out before anything was sent to it: there are no copies to ask about.
        if result.leftOutDuringRun && result.totals.copied == 0 && !result.countsAreLowerBound { return [] }
        let coming = isRunning(phase) && !result.leftOutDuringRun
        return [StorageLine(kind: .unknown, text: coming ? chargeNotCheckedYet : chargeNotChecked)]
    }

    /// What the page says about the copies' storage. The reassuring line is
    /// ReplicateCharge's decision; anything short of it says what is not known.
    public static func storageLines(_ charge: ReplicateCharge?, everyCopyReported: Bool) -> [StorageLine] {
        guard let charge else { return [StorageLine(kind: .unknown, text: chargeUnread)] }
        if charge.confirmsNothingCharged(everyCopyReported: everyCopyReported) { return [StorageLine(kind: .free, text: nothingCharged)] }
        var lines: [StorageLine] = []
        if charge.items > 0 {
            lines.append(StorageLine(kind: .charged, text: "\(charge.items.formatted()) copied item\(plural(charge.items, "", "s")) count against this account's storage: \(byteCount(charge.bytes))."))
        }
        if charge.notFound > 0 { lines.append(StorageLine(kind: .unknown, text: copiesNotFoundLine(charge.notFound, of: charge.copies))) }
        if charge.unreadable > 0 { lines.append(StorageLine(kind: .unknown, text: chargeUnreadableLine(charge.unreadable, of: charge.copies))) }
        if !charge.complete && charge.notFound == 0 && charge.unreadable == 0 { lines.append(StorageLine(kind: .unknown, text: chargeReadIncomplete)) }
        if !everyCopyReported { lines.append(StorageLine(kind: .unknown, text: chargeUnreported)) }
        return lines
    }

    // MARK: - What is left

    /// What a fresh plan still finds. Albums held back are work deliberately not
    /// done, so they never make the account "Some work left", but the owner is told
    /// the one that is theirs to resolve (the untitled album) rather than "nothing is left".
    public static func leftReading(_ left: ReplicatePlanSummary) -> String {
        let base = left.isEmpty ? "Checked again: nothing is left to do." : leftLine(left)
        guard left.albumsHeldUntitled > 0 else { return base }
        return base + " " + heldUntitledResult(left.albumsHeldUntitled)
    }

    public static func heldUntitledResult(_ count: Int) -> String {
        "\(count.formatted()) album\(plural(count, " was", "s were")) not created on purpose: an album without a title on this account already holds some of the same photos. Give the untitled album a title in Google Photos, or remove it, and preview again."
    }

    private static func leftLine(_ left: ReplicatePlanSummary) -> String {
        var parts: [String] = []
        if left.copy > 0 { parts.append("\(left.copy.formatted()) photo\(plural(left.copy, "", "s")) to copy") }
        func counted(_ count: Int, _ noun: String) -> String { "\(count.formatted()) \(noun)\(plural(count, "", "s"))" }
        if left.albumsCreate + left.albumsFill > 0 { parts.append(counted(left.albumsCreate + left.albumsFill, "album") + " to create or fill") }
        if left.archive + left.favourite > 0 { parts.append(counted(left.archive + left.favourite, "archive or favourite change")) }
        if left.trash > 0 { parts.append(counted(left.trash, "removal")) }
        if left.albumRemovals > 0 { parts.append(counted(left.albumRemovals, "album removal") + " to do by hand") }
        return "Checked again: left to do, " + parts.joined(separator: ", ") + ". Preview again to continue."
    }
}
