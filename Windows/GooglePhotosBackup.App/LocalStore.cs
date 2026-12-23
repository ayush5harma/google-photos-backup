using System.Security.Cryptography;
using System.Text.Json;
using GooglePhotosBackup.Core;

namespace GooglePhotosBackup.App;

internal sealed class AppPreferences
{
    public List<string> Folders { get; set; } = [];
    public string Quality { get; set; } = "original";
    public bool MirrorFolders { get; set; } = true;
    /// <summary>The parallel uploads Manual uses. Settings before issue #58 saved 2 here without showing it;
    /// that only matters once automatic is turned off.</summary>
    public int Threads { get; set; } = UploadParallelism.Initial;
    /// <summary>Absent from settings saved before issue #58, so those users get automatic.</summary>
    public bool ThreadsAutomatic { get; set; } = true;
    public int BatchSize { get; set; } = BackupOptions.DefaultBatchSize;
    public string? ICloudAccount { get; set; }
    /// <summary>The account Replicate copies from; null is the first one.</summary>
    public string? ReplicateReference { get; set; }
    /// <summary>Accounts whose "Replicate to this account" switch is off.</summary>
    public List<string> ReplicateTargetsOff { get; set; } = [];

    /// <summary>A hand-edited or older settings file cannot start a run the coordinator would refuse.</summary>
    public AppPreferences Normalized()
    {
        Threads = Math.Clamp(Threads, 1, UploadParallelism.MaximumThreads);
        BatchSize = Math.Clamp(BatchSize, BackupOptions.MinimumChosenBatchSize, BackupOptions.MaximumBatchSize);
        return this;
    }
}

/// <summary>One account's part of one backup, or a line Replicate wrote.</summary>
/// <param name="Account">The account's reference (no address is kept here); null in records from before there were
/// several.</param>
/// <param name="Error">Why the account's part ended early.</param>
/// <param name="Note">Replicate's line, which holds no address, album title or file name; the counts are then unused.
/// </param>
internal sealed record RunRecord(DateTimeOffset Started, int Uploaded, int Existing, int Failed, bool Canceled,
    string? Account = null, string? Error = null, string? Note = null);

/// <summary>Credentials are encrypted with DPAPI for this Windows user.</summary>
internal sealed class DpapiProtector : ICredentialProtector
{
    public byte[] Protect(byte[] clear) => ProtectedData.Protect(clear, null, DataProtectionScope.CurrentUser);
    public byte[] Unprotect(byte[] protectedBytes) =>
        ProtectedData.Unprotect(protectedBytes, null, DataProtectionScope.CurrentUser);
}

internal sealed class LocalStore
{
    public LocalStore(string? root = null)
    {
        Root = root ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "GooglePhotosBackup");
    }

    public string Root { get; }

    public string StateDirectory => Path.Combine(Root, "State");
    public string DeviceStagingDirectory => Path.Combine(Root, "Device staging");

    private string PreferencesFile => Path.Combine(Root, "settings.json");
    private string HistoryFile => Path.Combine(Root, "history.json");

    /// <summary>A line per account per run.</summary>
    public const int HistoryLimit = 200;

    public AccountStore OpenAccounts() => new(Root, new DpapiProtector());

    public AppPreferences LoadPreferences()
    {
        try
        {
            return (JsonSerializer.Deserialize<AppPreferences>(File.ReadAllText(PreferencesFile)) ?? new AppPreferences()).Normalized();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException)
        {
            return new AppPreferences();
        }
    }

    public void SavePreferences(AppPreferences preferences)
    {
        Directory.CreateDirectory(Root);
        WriteAtomically(PreferencesFile, JsonSerializer.Serialize(preferences));
    }

    public List<RunRecord> LoadHistory()
    {
        try
        {
            return JsonSerializer.Deserialize<List<RunRecord>>(File.ReadAllText(HistoryFile)) ?? [];
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException)
        {
            return [];
        }
    }

    public void SaveHistory(IEnumerable<RunRecord> history)
    {
        Directory.CreateDirectory(Root);
        WriteAtomically(HistoryFile, JsonSerializer.Serialize(history.Take(HistoryLimit)));
    }

    private static void WriteAtomically(string path, string contents)
    {
        var temporary = path + ".tmp";
        File.WriteAllText(temporary, contents);
        File.Move(temporary, path, true);
    }
}
