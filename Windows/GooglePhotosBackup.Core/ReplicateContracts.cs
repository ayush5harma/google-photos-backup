using System.Text.Json;
using System.Text.Json.Nodes;

namespace GooglePhotosBackup.Core;

// What the Replicate commands of docs/REPLICATE.md answer, read tolerantly as the Mac reads it
// (Sources/PhotosBackupCore/ReplicateProtocol.swift): a missing or newer field never fails an answer.

internal static class ReplicateJson
{
    public static long Long(JsonObject? node, string name) =>
        node?[name] is JsonValue value && value.TryGetValue<long>(out var number) ? number : 0;
    public static int Count(JsonObject? node, string name) =>
        node?[name] is JsonValue value && value.TryGetValue<int>(out var number) ? number : 0;
    public static bool Flag(JsonObject? node, string name) =>
        node?[name] is JsonValue value && value.TryGetValue<bool>(out var flag) && flag;
    public static string? Text(JsonObject? node, string name) =>
        node?[name] is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;
}

/// <summary>The <c>snapshot</c> event: what one read of an account found.</summary>
/// <param name="Locked">Locked Folder items: never copied, never changed.</param>
/// <param name="Unreadable">Rows Google sent that could not be read: left alone like locked ones.</param>
/// <param name="Complete">False when the read is not whole: no removals are planned from such a reference.</param>
public sealed record SnapshotReport(int Items = 0, int Albums = 0, int Untitled = 0, int Unhashed = 0, int Locked = 0,
    int Undecoded = 0, int Unreadable = 0, int SharedAlbums = 0, bool Complete = false)
{
    public static SnapshotReport From(JsonObject node) => new(
        ReplicateJson.Count(node, "items"), ReplicateJson.Count(node, "albums"), ReplicateJson.Count(node, "untitled"),
        ReplicateJson.Count(node, "unhashed"), ReplicateJson.Count(node, "locked"), ReplicateJson.Count(node, "undecoded"),
        ReplicateJson.Count(node, "unreadable"), ReplicateJson.Count(node, "shared_albums"),
        ReplicateJson.Flag(node, "complete"));
}

/// <summary>The totals of one target's plan.</summary>
public sealed record ReplicatePlanSummary
{
    public int Copy { get; init; }
    public long CopyBytes { get; init; }
    public int AlbumsCreate { get; init; }
    public int AlbumsFill { get; init; }
    public int AlbumAdds { get; init; }
    public int Archive { get; init; }
    public int Favourite { get; init; }
    public int Trash { get; init; }
    public int AlbumRemovals { get; init; }
    /// <summary>Of <see cref="AlbumsFill"/>, albums matched by title alone: nothing is added to them unconfirmed.
    /// </summary>
    public int TitleFills { get; init; }
    /// <summary>Shared target albums left alone that would otherwise have received something.</summary>
    public int AlbumsHeldShared { get; init; }
    /// <summary>Reference albums not created because an untitled album on the target may be the same one.</summary>
    public int AlbumsHeldUntitled { get; init; }

    /// <summary>Nothing for Replicate to do for this account. Held albums are work deliberately not done.</summary>
    public bool IsEmpty => Copy == 0 && AlbumsCreate == 0 && AlbumsFill == 0 && AlbumAdds == 0 && Archive == 0
        && Favourite == 0 && Trash == 0 && AlbumRemovals == 0;

    public static ReplicatePlanSummary From(JsonObject? node) => new()
    {
        Copy = ReplicateJson.Count(node, "copy"),
        CopyBytes = ReplicateJson.Long(node, "copy_bytes"),
        AlbumsCreate = ReplicateJson.Count(node, "albums_create"),
        AlbumsFill = ReplicateJson.Count(node, "albums_fill"),
        AlbumAdds = ReplicateJson.Count(node, "album_adds"),
        Archive = ReplicateJson.Count(node, "archive"),
        Favourite = ReplicateJson.Count(node, "favourite"),
        Trash = ReplicateJson.Count(node, "trash"),
        AlbumRemovals = ReplicateJson.Count(node, "album_removals"),
        TitleFills = ReplicateJson.Count(node, "title_fills"),
        AlbumsHeldShared = ReplicateJson.Count(node, "albums_held_shared"),
        AlbumsHeldUntitled = ReplicateJson.Count(node, "albums_held_untitled")
    };
}

/// <summary>What the plan left out on purpose.</summary>
/// <param name="TargetTrashed">In the target's trash: never restored.</param>
public sealed record ReplicatePlanSkipped(int TargetTrashed = 0, int UntitledAlbums = 0, int Unhashed = 0, int Unreadable = 0)
{
    public static ReplicatePlanSkipped From(JsonObject? node) => new(
        ReplicateJson.Count(node, "target_trashed"), ReplicateJson.Count(node, "untitled_albums"),
        ReplicateJson.Count(node, "unhashed"), ReplicateJson.Count(node, "unreadable"));
}

/// <summary>A reason this version does not know is <c>Other</c>: still held, and said so.</summary>
public enum ReplicateHeldRemovals { SourceIncomplete, Other }

/// <summary><see cref="TargetUntitled"/> is only sent by a bridge older than the per-album hold.</summary>
public enum ReplicateHeldAlbumCreate { TargetIncomplete, TargetUntitled, Other }

public sealed record ReplicatePlanHeld(ReplicateHeldRemovals? Removals = null, ReplicateHeldAlbumCreate? AlbumCreate = null)
{
    public static ReplicatePlanHeld From(JsonObject? node) => new(
        ReplicateJson.Text(node, "removals") switch
        {
            null => null,
            "source_incomplete" => ReplicateHeldRemovals.SourceIncomplete,
            _ => ReplicateHeldRemovals.Other
        },
        ReplicateJson.Text(node, "album_create") switch
        {
            null => null,
            "target_incomplete" => ReplicateHeldAlbumCreate.TargetIncomplete,
            "target_untitled" => ReplicateHeldAlbumCreate.TargetUntitled,
            _ => ReplicateHeldAlbumCreate.Other
        });
}

/// <summary>How an album of the plan found its place. An unknown value reads as <see cref="Title"/>, the kind that
/// asks first.</summary>
public enum ReplicateAlbumMatch { Ledger, Title, New }

public enum ReplicateAlbumHold { TargetShared, TargetUntitled, Other }

/// <param name="Target">The target album's id; null for one to create. Confirmations compare these, never titles:
/// two albums may share one.</param>
/// <param name="WouldAdd">What a held album would have received.</param>
public sealed record ReplicatePlanAlbum(string Title, bool Creates, int Adds, string? Target, ReplicateAlbumMatch Matched,
    ReplicateAlbumHold? Held = null, int WouldAdd = 0)
{
    internal static ReplicatePlanAlbum From(JsonObject node)
    {
        var target = ReplicateJson.Text(node, "target");
        ReplicateAlbumMatch? wire = ReplicateJson.Text(node, "matched") switch
        {
            null => null,
            "ledger" => ReplicateAlbumMatch.Ledger,
            "new" => ReplicateAlbumMatch.New,
            _ => ReplicateAlbumMatch.Title
        };
        var creates = wire is { } found ? found == ReplicateAlbumMatch.New : target is null;
        return new ReplicatePlanAlbum(ReplicateJson.Text(node, "title") ?? "", creates,
            node["add"] is JsonArray add ? add.Count : 0, target,
            wire ?? (creates ? ReplicateAlbumMatch.New : ReplicateAlbumMatch.Title),
            ReplicateJson.Text(node, "held") switch
            {
                null => null,
                "target_shared" => ReplicateAlbumHold.TargetShared,
                "target_untitled" => ReplicateAlbumHold.TargetUntitled,
                _ => ReplicateAlbumHold.Other
            },
            ReplicateJson.Count(node, "would_add"));
    }
}

public sealed record ReplicateTrashEntry(string Dedup, string Name);

/// <summary>Out of an album: the bridge cannot, so these are for the person to do by hand.</summary>
public sealed record ReplicateAlbumRemoval(string Title, string Name);

/// <param name="Trash">Moved to the target's trash, and only when confirmed.</param>
/// <param name="Alarm">The removals are a large share of the account: said before anything is confirmed.</param>
public sealed record ReplicateRemovals(IReadOnlyList<ReplicateTrashEntry> Trash,
    IReadOnlyList<ReplicateAlbumRemoval> Album, bool Alarm)
{
    public static ReplicateRemovals None { get; } = new([], [], false);
}

/// <summary>The parts of a plan file the app reads. The copy list stays in the file for the bridge.</summary>
public sealed record ReplicatePlanFile(ReplicatePlanSummary Summary, ReplicateRemovals Removals,
    IReadOnlyList<ReplicatePlanAlbum> Albums)
{
    /// <summary>False when the album list is missing or has an entry that cannot be read.</summary>
    public bool AlbumsRead { get; init; } = true;

    /// <summary>Throws <see cref="JsonException"/> for a file that is not a plan.</summary>
    public static ReplicatePlanFile Parse(string json)
    {
        var root = JsonNode.Parse(json) as JsonObject ?? throw new JsonException("The plan is not an object.");
        var removals = root["removals"] as JsonObject;
        var albums = Whole(root["albums"], ReplicatePlanAlbum.From);
        return new ReplicatePlanFile(
            ReplicatePlanSummary.From(root["summary"] as JsonObject),
            new ReplicateRemovals(
                // One entry that cannot be read empties its whole list: the coordinator then sees a list shorter
                // than its count and never lets it be confirmed.
                Whole(removals?["trash"], entry => ReplicateJson.Text(entry, "dedup") is { } dedup
                    && ReplicateJson.Text(entry, "name") is { } name ? new ReplicateTrashEntry(dedup, name) : null) ?? [],
                Whole(removals?["album"], entry => ReplicateJson.Text(entry, "title") is { } title
                    && ReplicateJson.Text(entry, "name") is { } name ? new ReplicateAlbumRemoval(title, name) : null) ?? [],
                ReplicateJson.Flag(removals, "alarm")),
            (albums ?? []).Where(album => album.Adds > 0 || album.Held is not null).ToList())
        {
            AlbumsRead = albums is not null
        };
    }

    /// <summary>Null when this is not a list, or one entry of it cannot be read.</summary>
    private static IReadOnlyList<T>? Whole<T>(JsonNode? node, Func<JsonObject, T?> read) where T : class
    {
        if (node is not JsonArray array) return null;
        var list = new List<T>(array.Count);
        foreach (var entry in array)
        {
            if (entry is not JsonObject item || read(item) is not { } value) return null;
            list.Add(value);
        }
        return list;
    }
}

/// <summary>The <c>replicate_done</c> counters.</summary>
public sealed record ReplicateTotals
{
    public int Copied { get; init; }
    public int Existing { get; init; }
    public int Failed { get; init; }
    public int AlbumsCreated { get; init; }
    public int AlbumsFilled { get; init; }
    public int AlbumsFailed { get; init; }
    /// <summary>Albums Google made although it answered an error: kept rather than created again.</summary>
    public int AlbumsAdopted { get; init; }
    public int AlbumAdds { get; init; }
    public int Archived { get; init; }
    public int Unarchived { get; init; }
    public int Favourited { get; init; }
    public int Unfavourited { get; init; }
    public int Trashed { get; init; }
    public int RemovalsUnconfirmed { get; init; }
    public int AlbumRemovalsUnsupported { get; init; }
    public int RemovalsStillInReference { get; init; }
    public int RemovalsUnchecked { get; init; }
    public int TitleFillsUnconfirmed { get; init; }
    public int FlagsFailed { get; init; }

    public static ReplicateTotals From(JsonObject node) => new()
    {
        Copied = ReplicateJson.Count(node, "copied"),
        Existing = ReplicateJson.Count(node, "existing"),
        Failed = ReplicateJson.Count(node, "failed"),
        AlbumsCreated = ReplicateJson.Count(node, "albums_created"),
        AlbumsFilled = ReplicateJson.Count(node, "albums_filled"),
        AlbumsFailed = ReplicateJson.Count(node, "albums_failed"),
        AlbumsAdopted = ReplicateJson.Count(node, "albums_adopted"),
        AlbumAdds = ReplicateJson.Count(node, "album_adds"),
        Archived = ReplicateJson.Count(node, "archived"),
        Unarchived = ReplicateJson.Count(node, "unarchived"),
        Favourited = ReplicateJson.Count(node, "favourited"),
        Unfavourited = ReplicateJson.Count(node, "unfavourited"),
        Trashed = ReplicateJson.Count(node, "trashed"),
        RemovalsUnconfirmed = ReplicateJson.Count(node, "removals_unconfirmed"),
        AlbumRemovalsUnsupported = ReplicateJson.Count(node, "album_removals_unsupported"),
        RemovalsStillInReference = ReplicateJson.Count(node, "removals_still_in_reference"),
        RemovalsUnchecked = ReplicateJson.Count(node, "removals_unchecked"),
        TitleFillsUnconfirmed = ReplicateJson.Count(node, "title_fills_unconfirmed"),
        FlagsFailed = ReplicateJson.Count(node, "flags_failed")
    };

    /// <summary>Every counter of another try of the same target added to these.</summary>
    public ReplicateTotals Add(ReplicateTotals other) => new()
    {
        Copied = Copied + other.Copied,
        Existing = Existing + other.Existing,
        Failed = Failed + other.Failed,
        AlbumsCreated = AlbumsCreated + other.AlbumsCreated,
        AlbumsFilled = AlbumsFilled + other.AlbumsFilled,
        AlbumsFailed = AlbumsFailed + other.AlbumsFailed,
        AlbumsAdopted = AlbumsAdopted + other.AlbumsAdopted,
        AlbumAdds = AlbumAdds + other.AlbumAdds,
        Archived = Archived + other.Archived,
        Unarchived = Unarchived + other.Unarchived,
        Favourited = Favourited + other.Favourited,
        Unfavourited = Unfavourited + other.Unfavourited,
        Trashed = Trashed + other.Trashed,
        RemovalsUnconfirmed = RemovalsUnconfirmed + other.RemovalsUnconfirmed,
        AlbumRemovalsUnsupported = AlbumRemovalsUnsupported + other.AlbumRemovalsUnsupported,
        RemovalsStillInReference = RemovalsStillInReference + other.RemovalsStillInReference,
        RemovalsUnchecked = RemovalsUnchecked + other.RemovalsUnchecked,
        TitleFillsUnconfirmed = TitleFillsUnconfirmed + other.TitleFillsUnconfirmed,
        FlagsFailed = FlagsFailed + other.FlagsFailed
    };
}

/// <summary>The storage the target charges for what Replicate copied: the design says none.</summary>
/// <param name="Copied">Items the run saw uploaded.</param>
/// <param name="Found">Of those, items in the fresh read of the target whose charge could be read.</param>
/// <param name="Items">Of those, items with charged bytes.</param>
/// <param name="Complete">The fresh read of the target was whole.</param>
public sealed record ReplicateCharge(int Copied, int Found, int Items, long Bytes, bool Complete)
{
    /// <summary>Only then is <see cref="Bytes"/> the whole charge, and only then may a zero be said.</summary>
    public bool Known => Found == Copied && (Complete || Copied == 0);

    /// <summary>Read from a snapshot file: <c>q</c> of each copied item.</summary>
    public static ReplicateCharge Of(string snapshotJson, IReadOnlySet<string> copied, bool complete)
    {
        var items = (JsonNode.Parse(snapshotJson) as JsonObject)?["items"] as JsonObject
            ?? throw new JsonException("The snapshot lists no items.");
        int found = 0, charged = 0;
        long bytes = 0;
        foreach (var key in copied)
        {
            // A row Google sent that could not be read (u) carries a placeholder zero.
            if (items[key] is not JsonObject item || ReplicateJson.Count(item, "u") != 0
                || item["q"] is not JsonValue value || !value.TryGetValue<long>(out var quota)) continue;
            found++;
            if (quota <= 0) continue;
            charged++;
            bytes += quota;
        }
        return new ReplicateCharge(copied.Count, found, charged, bytes, complete);
    }
}
