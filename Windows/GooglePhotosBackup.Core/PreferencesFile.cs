using System.Text.Json;

namespace GooglePhotosBackup.Core;

/// <summary><c>settings.json</c> on disk. Here rather than in the app so that what an unreadable one leads to is
/// tested.</summary>
public sealed class PreferencesFile(string path)
{
    // 2026-12-28: a load that fails answers with defaults; written back they would wipe what was chosen, also when the
    // person has since changed one setting. So nothing is written until a load succeeds.
    private bool _unreadable;

    public AppPreferences Load()
    {
        _unreadable = false;
        try
        {
            return JsonSerializer.Deserialize<AppPreferences>(File.ReadAllText(path))?.Normalized()
                ?? throw new JsonException("The settings are null.");
        }
        catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException)
        {
            return new AppPreferences();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException)
        {
            _unreadable = true;
            return new AppPreferences { LoadFailed = true };
        }
    }

    /// <summary>For a change the person made.</summary>
    /// <returns>False, with nothing written, after a load that could not read the file.</returns>
    public bool Save(AppPreferences preferences)
    {
        if (_unreadable) return false;
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temporary = path + ".tmp";
        File.WriteAllText(temporary, JsonSerializer.Serialize(preferences));
        File.Move(temporary, path, true);
        return true;
    }

    /// <summary>What the app remembers by itself: the update check, and the schedule's times. A failure to write is not
    /// worth interrupting anyone for.</summary>
    public void SaveUpdateState(AppPreferences preferences)
    {
        try { Save(preferences); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }
}
