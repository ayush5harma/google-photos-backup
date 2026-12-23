using System.Globalization;

namespace GooglePhotosBackup.Core;

/// <summary>Every sentence of the Replicate page, word for word the Mac's (Views/ReplicateView.swift) except where
/// this app differs: folders instead of the Photos library, Settings > Google accounts, and no Messages scan.
/// </summary>
public static class ReplicateText
{
    public const string Introduction = "Pick one account as the reference. Replicate brings every other account in line "
        + "with it: the same photos, the same albums with the same contents, the same archive and favourites. It copies "
        + "what was done in Google Photos itself, which a backup from this PC's folders does not.";
    public const string NeedsTwoAccounts = "Replicate copies from one Google account to another. Sign in a second "
        + "account in Settings, then come back.";
    public const string ReferenceOnlyRead = "Nothing is changed on the reference account. It is only read.";
    public const string SwitchedOff = "Replicate to this account is off";
    public const string IncompleteReference = "The reference account was not read completely, so photos it did not "
        + "return look as if they had been deleted, and may be listed for removal. Preview again before replicating, "
        + "and check any removal list closely.";
    public const string Alarm = "A large share of this account would be moved to the trash. Check the list before "
        + "confirming anything.";
    public const string AlbumListUnreadable = "The list of album titles could not be read.";
    public const string PairedAlbumsNote = "Replicate keeps adding to these albums. If you share one from this account "
        + "later, Replicate stops adding to it at the next preview that reads it as shared and lists it as left alone. "
        + "What was added before you shared it is shared with the rest of the album.";
    public const string TitleFillsUnconfirmed = "These albums have the same title as one of the reference account's, but "
        + "Replicate did not pair them. Until you confirm them, nothing is added to them in this run, and they are "
        + "offered again at the next preview.";
    public const string TitleSheetIntro = "Each of these albums on this account has the same title as one of the "
        + "reference account's. Replicate did not make them. Google's record marks none of them as shared, and an album "
        + "it marks as shared is never filled and is not listed here. If you know one of these is shared, do not confirm.";
    public const string SharedAlbumsSentence = "An album you have shared from this account shows whatever is added to it "
        + "to the people it is shared with.";
    public const string HeldUntitledNote = "Not created: an album without a title on this account already holds some of "
        + "these photos, so it may be the same album. Give that album a title in Google Photos, or remove it, and "
        + "preview again.";
    public const string RemovalsHeld = "No removals are proposed, because the reference account could not be read "
        + "completely. There is nothing to confirm.";
    public const string RemovalSheetIntro = "These were in the reference account when Replicate last ran and are gone "
        + "from it now. They would be moved to this account's trash, where Google keeps them for 60 days. Nothing else "
        + "is removed.";
    public const string RemovalSheetAlarm = "This is a large share of the account. Make sure these are items you meant "
        + "to delete.";
    public const string LeftOutDuringRun = "This account stopped being a target while the run was going (it was "
        + "unticked, left out of backups or signed out), so it was not changed from then on. What was done before is "
        + "counted above.";
    public const string CountsMayBeShort = "Google asked the app to slow down or a step ended early, so these counts may "
        + "be short.";
    public const string TheCheckIsTrue = "The check below, made by reading the account again, is what is true.";
    public const string PreviewToCheck = "Preview again to see what is left.";
    public const string ConfirmationLapsed = "Google asked the app to slow down and the plan was made again. It listed "
        + "removals you had not seen, so this account went on without removals. Preview again to review them.";
    public const string TitleFillsLapsed = "Google asked the app to slow down and the plan was made again. It matched "
        + "albums by title that you had not seen, so this account went on without adding to them. Preview again to "
        + "review them.";
    public const string Verifying = "Reading the account again to see what is left and what the copies cost in storage.";
    public const string Stopped = "Stopped. Preview again to continue where it left off.";
    public const string RemovalKeepsRecord = "Replicate's pairing record between this account and your others is kept, "
        + "without album titles: it holds content hashes and a short hash of each address. It is used again if you add "
        + "this account back.";

    /// <summary>What to add once an account is removed; null when the record stayed as promised or there was none.
    /// </summary>
    public static string? LedgerNotice(ReplicateLedgerFate fate) => fate switch
    {
        ReplicateLedgerFate.Deleted => "Replicate's pairing record could not be rewritten without album titles, so it "
            + "was deleted. If you add this account back, Replicate can create a second album beside one it had filled.",
        ReplicateLedgerFate.Failed => "Replicate's pairing record could not be rewritten or deleted, so it may still "
            + "hold album titles. It is in the Replicate folder under %LOCALAPPDATA%\\GooglePhotosBackup.",
        _ => null
    };

    public const string BackupRanSincePreview = "A backup ran since the preview. Preview again.";
    public const string SlowDown = "Google asked the app to slow down";

    public const string Matching = "Photos are matched by their content, never by name. Every copy is uploaded the way a "
        + "backup's original-quality upload is, so it is not meant to be charged to storage; after a run each target is "
        + "read again and any charge is shown.";
    public const string Additive = "Replicate only adds, unless you confirm a list of removals for an account. A removal "
        + "moves an item to that account's trash, and only for items the reference account has dropped since the last "
        + "Replicate. Taking an item out of an album, and restoring from a trash, are not available yet.";
    public const string AlbumsRule = "An album of the same title that already exists on another account gets photos only "
        + "when you confirm it for that account. An album that is shared, or that holds other people's photos, is never "
        + "filled: for a title match a private album is made instead, and an album paired earlier is left alone and "
        + "nothing is created.";
    public const string NeverTogether = "Replicate does not start while a backup or an iCloud transfer is running, and "
        + "they do not start while it runs. Stop ends the run cleanly, and Preview then continues where it left off.";

    private static string N(long number) => number.ToString("N0", CultureInfo.CurrentCulture);
    private static string S(long number) => number == 1 ? "" : "s";

    public static string Excluded(ReplicateExclusion reason) => reason switch
    {
        ReplicateExclusion.LeftOutOfBackups =>
            "It is left out of backups (Settings > Google accounts), so Replicate does not fill it",
        _ => "Its sign-in is missing; sign in again in Settings > Google accounts"
    };

    public static string Blocked(ReplicateBlock block) => block switch
    {
        ReplicateBlock.NeedsTwoAccounts => "Sign in a second Google account to use Replicate.",
        ReplicateBlock.ReferenceSignedOut =>
            "The reference account's sign-in is missing. Sign in again in Settings > Google accounts.",
        ReplicateBlock.NoTarget => "No other account can be replicated to yet.",
        _ => "Every account's \"Replicate to this account\" switch is off. Turn one on to preview."
    };

    public static string Busy(string what) => $"{what} is running. Replicate can start when it ends.";

    /// <summary><c>j***@gmail.com</c>: enough to tell two accounts apart, not to write to one.</summary>
    public static string MaskEmail(string email)
    {
        var at = email.LastIndexOf('@');
        return at > 0 ? $"{email[0]}***{email[at..]}" : "***";
    }

    public static string Bytes(long bytes) => bytes switch
    {
        >= 1_000_000_000 => (bytes / 1e9).ToString("0.0", CultureInfo.CurrentCulture) + " GB",
        >= 1_000_000 => (bytes / 1e6).ToString("0.0", CultureInfo.CurrentCulture) + " MB",
        >= 1_000 => N(bytes / 1_000) + " KB",
        _ => $"{N(bytes)} byte{S(bytes)}"
    };

    public static string ReferenceRead(SnapshotReport read) =>
        $"Read of the reference: {N(read.Items)} photos, {N(read.Albums)} albums";

    public static string AccountRead(SnapshotReport read) => $"{N(read.Items)} photos, {N(read.Albums)} albums";

    public static string SharedAlbumsLine(int count) =>
        $"{N(count)} shared album{S(count)}; {(count == 1 ? "it is" : "they are")} replicated as private albums";

    public static string UnreadableLine(int count) =>
        $"{N(count)} could not be read and {(count == 1 ? "is" : "are")} left alone";

    /// <summary>Counts a read could not use; empty when there are none.</summary>
    public static IReadOnlyList<string> ReadFacts(SnapshotReport read, bool isReference)
    {
        var lines = new List<string>();
        if (!isReference && !read.Complete) lines.Add("This account was not read completely.");
        if (read.Undecoded > 0)
            lines.Add($"{N(read.Undecoded)} row{S(read.Undecoded)} Google sent could not be read, so the read counts as incomplete");
        if (read.Locked > 0) lines.Add($"{N(read.Locked)} in the Locked Folder, left alone");
        if (read.Unreadable > 0) lines.Add(UnreadableLine(read.Unreadable));
        if (read.Untitled > 0) lines.Add($"{N(read.Untitled)} album{S(read.Untitled)} without a title, which Replicate skips");
        if (read.Unhashed > 0)
            lines.Add($"{N(read.Unhashed)} item{S(read.Unhashed)} with no content hash, which Replicate cannot match and skips");
        return lines;
    }

    public static IReadOnlyList<string> Skipped(ReplicatePlanSkipped skipped)
    {
        var lines = new List<string>();
        if (skipped.TargetTrashed > 0) lines.Add($"{N(skipped.TargetTrashed)} already in this account's trash, not restored");
        if (skipped.UntitledAlbums > 0) lines.Add($"{N(skipped.UntitledAlbums)} albums without a title, skipped");
        if (skipped.Unhashed > 0) lines.Add($"{N(skipped.Unhashed)} items Replicate cannot match by content, skipped");
        if (skipped.Unreadable > 0) lines.Add(UnreadableLine(skipped.Unreadable));
        return lines;
    }

    public static IReadOnlyList<(string Label, string Value)> PlanRows(ReplicatePlanSummary summary) =>
    [
        ("Photos to copy", summary.Copy == 0 ? "None" : $"{N(summary.Copy)}, {Bytes(summary.CopyBytes)}"),
        ("Albums to create", N(summary.AlbumsCreate)),
        ("Albums to fill", $"{N(summary.AlbumsFill)}, {N(summary.AlbumAdds)} items to add"),
        ("Archive changes", N(summary.Archive)),
        ("Favourite changes", N(summary.Favourite))
    ];

    public static string AlbumCreateHeld(ReplicateHeldAlbumCreate hold) =>
        "No albums will be created on this account in this run, " + hold switch
        {
            ReplicateHeldAlbumCreate.TargetIncomplete => "because its own albums could not all be read.",
            ReplicateHeldAlbumCreate.TargetUntitled =>
                "because it has albums without a title, so one of the same name cannot be ruled out.",
            _ => "because Replicate could not rule out that an album of that name exists."
        };

    public static string TitleFillsUnlisted(int count) =>
        $"{N(count)} album{S(count)} matched by title could not be listed, so nothing is added to {(count == 1 ? "it" : "them")}.";

    public static string TitleFillsChosen(int count) => $"{N(count)} album{S(count)} will get the photos added";

    public static string HeldSharedLine(int count) =>
        $"{N(count)} album{(count == 1 ? " is" : "s are")} left alone on this account because "
        + $"{(count == 1 ? "it is shared or holds" : "they are shared or hold")} other people's photos.";

    public static string HeldUnknownLine(int count) =>
        $"{N(count)} album{(count == 1 ? " is" : "s are")} held back on this account for a reason this version of Photos "
        + "Backup does not know, so nothing is created or added.";

    public static string HeldUntitledLine(int count) =>
        $"{N(count)} album{(count == 1 ? " is" : "s are")} not created on this account because an album without a title "
        + "already holds some of the same photos.";

    /// <summary>What is still said when the albums cannot all be listed: that they cannot, and how many the plan
    /// counts as matched by title or held back. Empty when they can.</summary>
    public static IReadOnlyList<string> UnlistedAlbums(ReplicateTargetPlan plan)
    {
        if (!plan.AlbumsUnlisted) return [];
        var lines = new List<string> { AlbumListUnreadable };
        if (plan.Summary.TitleFills > 0) lines.Add(TitleFillsUnlisted(plan.Summary.TitleFills));
        if (plan.Summary.AlbumsHeldShared > 0) lines.Add(HeldSharedLine(plan.Summary.AlbumsHeldShared));
        if (plan.Summary.AlbumsHeldUntitled > 0) lines.Add(HeldUntitledLine(plan.Summary.AlbumsHeldUntitled));
        return lines;
    }

    public static string AlbumItems(ReplicatePlanAlbum album)
    {
        var count = album.Held is null ? album.Adds : album.WouldAdd;
        return $"{N(count)} item{S(count)}{(album.Held is null ? "" : " not added")}";
    }

    public static string TrashPlanned(int count) =>
        $"{N(count)} to move to the trash. Without your confirmation, nothing is removed, and the removals stay listed "
        + "here until you confirm them.";

    public static string TrashChosen(int count) => $"{N(count)} item{S(count)} will be moved to the trash";

    public static string TrashUnlisted(int count) =>
        $"{N(count)} removal{S(count)} planned, but the list could not be read, so none will be applied.";

    public static string AlbumRemovalsByHand(int count) =>
        $"{N(count)} item{S(count)} to take out of albums: do by hand in Google Photos. Replicate cannot do this yet.";

    public static string RemovalSheetTitle(int count, string account) => $"Move {N(count)} item{S(count)} to the trash on {account}?";

    public static string RemovalSheetConfirm(int count) => $"Move {N(count)} item{S(count)} to the trash";

    public static string TitleSheetTitle(int count, string account) =>
        $"Add photos to {N(count)} existing album{S(count)} on {account}?";

    public static string TitleSheetConfirm(int count) =>
        $"Add to {(count == 1 ? "this" : $"these {N(count)}")} album{S(count)}";

    public static IReadOnlyList<(string Label, string Value)> ResultRows(ReplicateTargetResult result)
    {
        var totals = result.Totals;
        // The bridge sends the trash, archive and favourite counts only when it finishes, so a nought from a try that
        // ended early says nothing.
        string Count(int count) => !result.CountsAreLowerBound ? N(count)
            : count > 0 ? $"at least {N(count)}" : "not known";
        var rows = new List<(string, string)> { ("Photos copied", Count(totals.Copied)) };
        if (totals.Existing > 0) rows.Add(("Already there", Count(totals.Existing)));
        rows.Add(("Failed", Count(totals.Failed)));
        rows.Add(("Albums created, filled", $"{Count(totals.AlbumsCreated)}, {Count(totals.AlbumsFilled)}"));
        if (totals.AlbumsFailed > 0) rows.Add(("Albums that failed", Count(totals.AlbumsFailed)));
        rows.Add(("Archive, favourites changed",
            $"{Count(totals.Archived + totals.Unarchived)}, {Count(totals.Favourited + totals.Unfavourited)}"));
        if (result.RemovalsConfirmed || result.RemovalsAttempted || totals.Trashed > 0)
            rows.Add(("Moved to the trash", Count(totals.Trashed)));
        return rows;
    }

    /// <summary>"In line" and "Some work left" come from reading the account again; without that read the run's own
    /// state says why it is missing.</summary>
    public static string ResultStatus(ReplicateTargetResult result, ReplicatePhase phase)
    {
        if (result.LeftOutDuringRun) return "Left out";
        if (result.Left is { } left) return left.IsEmpty ? "In line" : "Some work left";
        return phase switch
        {
            ReplicatePhase.Stopped => "Stopped",
            ReplicatePhase.Applying or ReplicatePhase.Verifying => "Not checked yet",
            _ => "Not finished"
        };
    }

    /// <summary>What the person is told about a result, beyond its counts.</summary>
    public static IReadOnlyList<string> ResultNotes(ReplicateTargetResult result)
    {
        var totals = result.Totals;
        var notes = new List<string>();
        if (totals.RemovalsUnconfirmed > 0)
            notes.Add($"{N(totals.RemovalsUnconfirmed)} planned removals were left alone, as you did not confirm them. "
                + "They stay listed, and the next preview proposes them again until you confirm them.");
        if (result.LeftOutDuringRun) notes.Add(LeftOutDuringRun);
        if (result.CountsAreLowerBound)
            notes.Add($"{CountsMayBeShort} {(result.Left is null ? PreviewToCheck : TheCheckIsTrue)}");
        if (result.ConfirmationLapsed) notes.Add(ConfirmationLapsed);
        if (totals.RemovalsStillInReference is var still and > 0)
            notes.Add($"{N(still)} item{S(still)} planned for the trash turned out to be in the reference account still, "
                + $"so {(still == 1 ? "it was" : "they were")} left alone and stay{(still == 1 ? "s" : "")} pending.");
        if (totals.RemovalsUnchecked is var unchecked_ and > 0)
            notes.Add($"{N(unchecked_)} item{S(unchecked_)} planned for the trash could not be checked against the "
                + $"reference account, so {(unchecked_ == 1 ? "it was" : "they were")} left alone and "
                + $"stay{(unchecked_ == 1 ? "s" : "")} pending.");
        if (totals.TitleFillsUnconfirmed is var titles and > 0)
        {
            var them = titles == 1 ? "it" : "them";
            notes.Add($"{N(titles)} album{S(titles)} matched by title {(titles == 1 ? "was" : "were")} not filled, "
                + $"because you did not confirm {them}. Nothing was added to {them}, and the next preview offers {them} again.");
        }
        if (result.TitleFillsLapsed) notes.Add(TitleFillsLapsed);
        if (totals.FlagsFailed is var flags and > 0)
            notes.Add($"Google refused {N(flags)} archive or favourite change{S(flags)}. The run went on; a new preview "
                + $"shows whether {(flags == 1 ? "it" : "they")} still need doing.");
        if (totals.AlbumsAdopted is var adopted and > 0)
            notes.Add($"Google made {N(adopted)} album{S(adopted)} although it answered with an error. Replicate kept "
                + $"{(adopted == 1 ? "it" : "them")} instead of creating another.");
        if (totals.AlbumRemovalsUnsupported > 0)
            notes.Add($"{N(totals.AlbumRemovalsUnsupported)} items still to take out of albums by hand.");
        return notes;
    }

    /// <summary>What the target charges for the copies; null charge means it could not be read.</summary>
    public static string Storage(ReplicateCharge? charge)
    {
        if (charge is null) return "Storage charged for the copies could not be read.";
        var charged = charge.Items == 0 ? null : $"{N(charge.Items)} copied item{S(charge.Items)} "
            + $"{(charge.Items == 1 ? "counts" : "count")} against this account's storage: {Bytes(charge.Bytes)}.";
        var missing = charge.Copied - charge.Found;
        var unknown = missing > 0
            ? $"{N(missing)} of {N(charge.Copied)} copies {(missing == 1 ? "was" : "were")} not found again, so "
                + $"{(missing == 1 ? "its" : "their")} charge is not known."
            : null;
        if (charged is not null) return unknown is null ? charged : $"{charged} {unknown}";
        if (unknown is not null) return unknown;
        return charge.Known ? "Nothing the copies added counts against this account's storage."
            : "The account was not read completely, so what the copies cost in storage is not known.";
    }

    /// <summary>What a fresh plan still finds. Albums held back never make it "work left", but the untitled one is the
    /// person's to resolve, so it is said.</summary>
    public static string LeftReading(ReplicatePlanSummary left)
    {
        var text = left.IsEmpty ? "Checked again: nothing is left to do." : LeftLine(left);
        var held = left.AlbumsHeldUntitled;
        return held == 0 ? text : $"{text} {N(held)} album{(held == 1 ? " was" : "s were")} not created on purpose: an "
            + "album without a title on this account already holds some of the same photos. Give the untitled album a "
            + "title in Google Photos, or remove it, and preview again.";
    }

    private static string LeftLine(ReplicatePlanSummary left)
    {
        var parts = new List<string>();
        void Counted(long count, string noun, string after = "")
        {
            if (count > 0) parts.Add($"{N(count)} {noun}{S(count)}{after}");
        }
        Counted(left.Copy, "photo", " to copy");
        Counted(left.AlbumsCreate + left.AlbumsFill, "album", " to create or fill");
        Counted(left.Archive + left.Favourite, "archive or favourite change");
        Counted(left.Trash, "removal");
        Counted(left.AlbumRemovals, "album removal", " to do by hand");
        return $"Checked again: left to do, {string.Join(", ", parts)}. Preview again to continue.";
    }

    public static string PhaseLabel(string phase) => phase switch
    {
        "copy" => "Copying photos",
        "albums" => "Albums",
        "archive" => "Archive",
        "favourite" => "Favourites",
        "removals" => "Moving to the trash",
        _ => "Working"
    };

    public static string Waiting(ReplicateHold hold, DateTimeOffset now) =>
        $"Waiting {N(Math.Max(0, (int)Math.Ceiling((hold.Until - now).TotalSeconds)))} s, "
        + (hold.Threads > 0 ? $"then trying again with {hold.Threads} at a time" : "then reading again")
        + $" (retry {hold.Retry} of {hold.Of}).";

    public static string Speed(double bytesPerSecond) => ICloudBackupProgress.FormatSpeed(bytesPerSecond);
}
