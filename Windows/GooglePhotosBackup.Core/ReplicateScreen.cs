using System.Collections.Immutable;

namespace GooglePhotosBackup.Core;

/// <summary>What the preview found for one target.</summary>
public sealed record ReplicateTargetPlan
{
    public ReplicatePlanSummary Summary { get; init; } = new();
    public ReplicatePlanSkipped Skipped { get; init; } = new();
    /// <summary>Raised by the bridge: the removals are a large share of the target. Shown before anything else.
    /// </summary>
    public bool Alarm { get; init; }
    public ReplicatePlanHeld Held { get; init; } = new();
    public ReplicateRemovals Removals { get; init; } = ReplicateRemovals.None;
    public IReadOnlyList<ReplicatePlanAlbum> Albums { get; init; } = [];
    /// <summary>The removals could not be listed by name, so none is ever confirmable.</summary>
    public bool RemovalsUnlisted { get; init; }
    /// <summary>The albums could not be listed by title, so no title fill is ever confirmable.</summary>
    public bool AlbumsUnlisted { get; init; }

    public IReadOnlyList<ReplicatePlanAlbum> AlbumsToCreate => Where(album => album.Creates && album.Held is null);
    /// <summary>Paired by an earlier Replicate: filled without asking, since that pairing was confirmed then.</summary>
    public IReadOnlyList<ReplicatePlanAlbum> AlbumsPaired =>
        Where(album => !album.Creates && album.Held is null && album.Matched != ReplicateAlbumMatch.Title);
    /// <summary>Matched by title alone: nothing is added unless this list is confirmed for this account and run.
    /// </summary>
    public IReadOnlyList<ReplicatePlanAlbum> AlbumsTitleMatched =>
        Where(album => !album.Creates && album.Held is null && album.Matched == ReplicateAlbumMatch.Title);
    public IReadOnlyList<ReplicatePlanAlbum> AlbumsHeldShared => Where(album => album.Held == ReplicateAlbumHold.TargetShared);
    public IReadOnlyList<ReplicatePlanAlbum> AlbumsHeldUntitled => Where(album => album.Held == ReplicateAlbumHold.TargetUntitled);
    public IReadOnlyList<ReplicatePlanAlbum> AlbumsHeldUnknown => Where(album => album.Held == ReplicateAlbumHold.Other);

    public IReadOnlySet<string> TitleMatchedIds =>
        AlbumsTitleMatched.Select(album => album.Target).OfType<string>().ToHashSet(StringComparer.Ordinal);

    /// <summary>The items the warning lists, and the number a confirmation covers.</summary>
    public int RemovalCount => RemovalsUnlisted ? 0 : Removals.Trash.Count;

    public bool HasWork => !Summary.IsEmpty;

    private List<ReplicatePlanAlbum> Where(Func<ReplicatePlanAlbum, bool> wanted) => Albums.Where(wanted).ToList();
}

public sealed record ReplicateFailedItem(string Name, string Message);

/// <summary>The title is the person's own text: on the page, never in the timeline.</summary>
public sealed record ReplicateFailedAlbum(string Title, string Message);

public sealed record ReplicateTargetResult
{
    public ReplicateTotals Totals { get; init; } = new();
    /// <summary>What a fresh read and plan still find to do; null if that read did not happen.</summary>
    public ReplicatePlanSummary? Left { get; init; }
    /// <summary>What the target charges for what this run copied; null if unread.</summary>
    public ReplicateCharge? Charge { get; init; }
    public IReadOnlyList<ReplicateFailedItem> Failures { get; init; } = [];
    public IReadOnlyList<ReplicateFailedAlbum> FailedAlbums { get; init; } = [];
    public bool RemovalsConfirmed { get; init; }
    /// <summary>A try ran with removals confirmed, even if a later one lost the confirmation.</summary>
    public bool RemovalsAttempted { get; init; }
    /// <summary>Confirmed, but the plan made again after a rate-limit hold listed something unseen.</summary>
    public bool ConfirmationLapsed { get; init; }
    public bool TitleFillsLapsed { get; init; }
    /// <summary>A try ended without its totals, so some counts may be short.</summary>
    public bool CountsAreLowerBound { get; init; }
    /// <summary>The account stopped being a target during the run and was not touched from then on.</summary>
    public bool LeftOutDuringRun { get; init; }
}

/// <summary>Google asked the app to slow down: wait, then carry on more gently.</summary>
/// <param name="Threads">The width the next try runs with; 0 for a read.</param>
public sealed record ReplicateHold(DateTimeOffset Until, int Retry, int Of, int Threads);

/// <param name="Planning">False while the account is being read.</param>
/// <param name="Index">Position among the reads, or plans, of this preview.</param>
public sealed record ReplicateReadProgress(bool Planning, string Account, bool IsReference, int Index, int Count,
    int Pages = 0, int Items = 0, ReplicateHold? Hold = null);

/// <param name="Phase">The bridge's <c>replicate_progress.phase</c>.</param>
/// <param name="Verifying">After the copy: the target is read again and planned once more.</param>
public sealed record ReplicateApplyProgress(string Account, int Index, int Count, int Threads = 0, string Phase = "copy",
    long Done = 0, long Total = 0, long BytesDown = 0, long BytesUp = 0, double? RateDown = null, double? RateUp = null,
    ReplicateHold? Hold = null, bool Verifying = false);

/// <summary>Everything the page draws, as one unchanging value: the run moves on other threads.</summary>
public sealed record ReplicateScreen
{
    public IReadOnlyList<BackupAccount> Accounts { get; init; } = [];
    public required ReplicateEligibility Eligibility { get; init; }
    public IReadOnlySet<string> SwitchedOff { get; init; } = ImmutableHashSet<string>.Empty;
    public ReplicatePhase Phase { get; init; }
    /// <summary>What each account's read found, by account id.</summary>
    public IReadOnlyDictionary<string, SnapshotReport> Reads { get; init; } = ImmutableDictionary<string, SnapshotReport>.Empty;
    public IReadOnlyDictionary<string, ReplicateTargetPlan> Plans { get; init; } = ImmutableDictionary<string, ReplicateTargetPlan>.Empty;
    public IReadOnlyDictionary<string, ReplicateTargetResult> Results { get; init; } = ImmutableDictionary<string, ReplicateTargetResult>.Empty;
    public ReplicateReadProgress? Reading { get; init; }
    public ReplicateApplyProgress? Applying { get; init; }
    /// <summary>Why the last run did not go through, in words for the page.</summary>
    public string? Notice { get; init; }
    /// <summary>Why Replicate cannot start now.</summary>
    public string? BusyNotice { get; init; }
    public bool IsRunning { get; init; }
    public bool CanPreview { get; init; }
    public bool CanReplicate { get; init; }
    public IReadOnlySet<string> ConfirmedRemovals { get; init; } = ImmutableHashSet<string>.Empty;
    public IReadOnlySet<string> ConfirmedTitleFills { get; init; } = ImmutableHashSet<string>.Empty;
}
