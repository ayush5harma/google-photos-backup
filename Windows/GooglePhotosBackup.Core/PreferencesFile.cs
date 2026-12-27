using System.Text.Json;

namespace GooglePhotosBackup.Core;

/// <summary><c>settings.json</c> on disk. Here rather than in the app so that what an unreadable one leads to is
/// tested.</summary>
public sealed class PreferencesFile(string path)
{
    // 2026-12-27: a load that fails answers with defaults; written back unasked they would wipe what was chosen.
    private bool _unreadable;

    public AppPreferences Load()
    {
        _unreadable = false;
        try
        {
            return (JsonSerializer.Deserialize<AppPreferences>(File.ReadAllText(path)) ?? new AppPreferences()).Normalized();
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
    public void Save(AppPreferences preferences)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temporary = path + ".tmp";
        File.WriteAllText(temporary, JsonSerializer.Serialize(preferences));
        File.Move(temporary, path, true);
        _unreadable = false;
        if (preferences.LoadFailed) preferences.SavedSinceFailedLoad = true;
    }

    /// <summary>What the app remembers by itself: the update check, and the schedule's times. Never written over a file
    /// that could not be read, and a failure to write is not worth interrupting anyone for.</summary>
    public void SaveUpdateState(AppPreferences preferences)
    {
        if (_unreadable) return;
        try { Save(preferences); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }
}
