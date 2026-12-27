using System.Security.Cryptography;
using System.Text.Json;
using GooglePhotosBackup.Core;

namespace GooglePhotosBackup.App;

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
    private readonly PreferencesFile _preferences;

    public LocalStore(string? root = null)
    {
        Root = root ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "GooglePhotosBackup");
        _preferences = new PreferencesFile(Path.Combine(Root, "settings.json"));
    }

    public string Root { get; }

    public string StateDirectory => Path.Combine(Root, "State");
    public string DeviceStagingDirectory => Path.Combine(Root, "Device staging");

    private string HistoryFile => Path.Combine(Root, "history.json");

    /// <summary>A line per account per run.</summary>
    public const int HistoryLimit = 200;

    public AccountStore OpenAccounts() => new(Root, new DpapiProtector());

    public AppPreferences LoadPreferences() => _preferences.Load();

    public void SavePreferences(AppPreferences preferences) => _preferences.Save(preferences);

    public string SettingsFile => Path.Combine(Root, "settings.json");

    /// <summary>See <see cref="PreferencesFile.StartOver"/>.</summary>
    public StartedOver? StartOverPreferences(DateTimeOffset now) => _preferences.StartOver(now, DeviceStagingDirectory);

    /// <summary>See <see cref="PreferencesFile.SaveUpdateState"/>.</summary>
    public void SaveUpdateState(AppPreferences preferences) => _preferences.SaveUpdateState(preferences);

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
