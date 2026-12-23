using System.Security.Cryptography;
using System.Text;

namespace GooglePhotosBackup.Core;

/// <summary>
/// <c>Replicate\</c> in the app's data folder, the Mac's ReplicateStore. Snapshots hold every file name and album
/// title of an account and plans hold names too, so snapshots, plans and downloaded files are deleted when a run ends
/// and no file is named after an address. Only the ledger of the last completed run per reference and target pair
/// stays: it is what lets the next run tell "the reference dropped this" from "the target has something extra".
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

    /// <summary>An account was removed: the ledgers it shared with each other account, as reference and as target.
    /// A ledger is named by a hash of the pair, so the pairs are enumerated rather than found by name.</summary>
    public void RemoveLedgers(string account, IEnumerable<string> others)
    {
        foreach (var other in others.Where(other => other != account))
        {
            TryDelete(LedgerPath(account, other));
            TryDelete(LedgerPath(other, account));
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

    private static void TryDelete(string path)
    {
        try { File.Delete(path); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }
}
