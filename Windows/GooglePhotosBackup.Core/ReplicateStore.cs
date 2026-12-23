using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace GooglePhotosBackup.Core;

/// <summary>What became of an account's ledgers when it was removed, from the least to the most worth saying.
/// <see cref="Failed"/>: one may still hold album titles.</summary>
public enum ReplicateLedgerFate { None, Kept, Deleted, Failed }

/// <summary>
/// <c>Replicate\</c> in the app's data folder, the Mac's ReplicateStore. Snapshots hold every file name and album
/// title of an account and plans hold names too, so snapshots, plans and downloaded files are deleted when a run ends
/// and no file is named after an address. Only the ledger of the last completed run per reference and target pair
/// stays: it is what lets the next run tell "the reference dropped this" from "the target has something extra". It
/// holds content hashes, album ids and titles, and a short hash of each address; see <see cref="StripLedgers"/>.
/// On Windows the folder is private through the user profile's permissions; elsewhere it is made 0700 and 0600.
/// </summary>
public sealed class ReplicateStore(string dataDirectory)
{
    public string Directory { get; } = Path.Combine(dataDirectory, "Replicate");

    /// <summary>Where the bridge puts the files it downloads before an upload.</summary>
    public string WorkDirectory => Path.Combine(Directory, "work");

    public string SnapshotPath(string account) => Path.Combine(Directory, $"snapshot-{AccountStore.Reference(account)}.json");

    public string PlanPath(string target) => Path.Combine(Directory, $"plan-{AccountStore.Reference(target)}.json");

    /// <summary>One per reference and target pair: reversing them is another ledger.</summary>
    public string LedgerPath(string reference, string target)
    {
        var digest = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes($"{reference}\n{target}")));
        return Path.Combine(Directory, $"ledger-{digest[..16]}.json");
    }

    /// <summary>An account was removed: the ledgers it shared with each other account, as reference and as target,
    /// stay without their album titles. The pairing they record is what keeps an album renamed or shared since from
    /// getting a second one if the account comes back; a title is the person's own text. A ledger that cannot be
    /// rewritten is deleted rather than left with titles. A ledger is named by a hash of the pair, so the pairs are
    /// enumerated rather than found by name.</summary>
    /// <returns>The worst that happened to any of them.</returns>
    public ReplicateLedgerFate StripLedgers(string account, IEnumerable<string> others)
    {
        var worst = ReplicateLedgerFate.None;
        foreach (var other in others.Where(other => other != account))
            foreach (var path in new[] { LedgerPath(account, other), LedgerPath(other, account) })
            {
                var fate = Strip(path);
                if (fate > worst) worst = fate;
            }
        return worst;
    }

    private ReplicateLedgerFate Strip(string path)
    {
        var temporary = path + ".strip.tmp";
        // The bridge writes through a temporary file of its own, which a killed run leaves behind, titles and all.
        // Matched here, not by a search pattern: "name.*" also matches the ledger itself.
        var cleared = true;
        if (System.IO.Directory.Exists(Directory))
            foreach (var left in System.IO.Directory.EnumerateFiles(Directory)
                .Where(file => Path.GetFileName(file).StartsWith(Path.GetFileName(path) + ".", StringComparison.Ordinal)))
                cleared &= TryDelete(left);
        var stays = cleared ? ReplicateLedgerFate.None : ReplicateLedgerFate.Failed;
        if (!File.Exists(path) && !System.IO.Directory.Exists(path)) return stays;
        if (TryRewrite(path, temporary)) return cleared ? ReplicateLedgerFate.Kept : ReplicateLedgerFate.Failed;
        TryDelete(temporary);
        return TryDelete(path) && cleared ? ReplicateLedgerFate.Deleted : ReplicateLedgerFate.Failed;
    }

    private static bool TryRewrite(string path, string temporary)
    {
        try
        {
            if (JsonNode.Parse(File.ReadAllText(path)) is not JsonObject ledger || ledger["albums"] is not JsonObject albums)
                return false;
            foreach (var (_, record) in albums)
            {
                if (record is not JsonObject album) return false;
                album.Remove("title");
            }
            File.WriteAllText(temporary, ledger.ToJsonString());
            if (!OperatingSystem.IsWindows())
                File.SetUnixFileMode(temporary, UnixFileMode.UserRead | UnixFileMode.UserWrite);
            File.Move(temporary, path, overwrite: true);
            return true;
        }
        // ArgumentException: a JSON object that names a property twice.
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException
            or ArgumentException)
        {
            return false;
        }
    }

    public void Prepare()
    {
        foreach (var folder in new[] { Directory, WorkDirectory })
        {
            System.IO.Directory.CreateDirectory(folder);
            if (!OperatingSystem.IsWindows())
                File.SetUnixFileMode(folder, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        }
    }

    /// <summary>Every file in the folder 0600, whoever wrote it.</summary>
    public void Harden()
    {
        if (OperatingSystem.IsWindows() || !System.IO.Directory.Exists(Directory)) return;
        foreach (var file in System.IO.Directory.EnumerateFiles(Directory))
            File.SetUnixFileMode(file, UnixFileMode.UserRead | UnixFileMode.UserWrite);
    }

    /// <summary>A run ended: its snapshots, plans and downloaded files go; ledgers stay. A file still held open is
    /// left for the next sweep.</summary>
    public void FinishRun()
    {
        foreach (var file in RunFiles()) TryDelete(file);
        try
        {
            if (System.IO.Directory.Exists(WorkDirectory)) System.IO.Directory.Delete(WorkDirectory, recursive: true);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    /// <summary>Files a run may leave behind when the app or the PC dies.</summary>
    public bool HasRunFiles => RunFiles().Count > 0 || System.IO.Directory.Exists(WorkDirectory);

    private List<string> RunFiles() => !System.IO.Directory.Exists(Directory) ? [] :
        System.IO.Directory.EnumerateFiles(Directory)
            .Where(file => Path.GetFileName(file) is var name
                && (name.StartsWith("snapshot-", StringComparison.Ordinal) || name.StartsWith("plan-", StringComparison.Ordinal)))
            .ToList();

    /// <summary>False when the file is still there.</summary>
    private static bool TryDelete(string path)
    {
        try
        {
            File.Delete(path);
            return true;
        }
        catch (DirectoryNotFoundException) { return true; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
    }
}
