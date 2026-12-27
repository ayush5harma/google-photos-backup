using System.Globalization;
using System.Text.Json;

namespace GooglePhotosBackup.Core;

/// <summary><c>settings.json</c> on disk. Here rather than in the app so that what an unreadable one leads to is
/// tested.</summary>
/// <summary>What starting over did.</summary>
/// <param name="KeptAs">Where the unreadable file now is; null when it was already gone.</param>
/// <param name="KeptCopies">Where the device copies that were waiting now are; null when there were none.</param>
public sealed record StartedOver(AppPreferences Preferences, string? KeptAs, string? KeptCopies);

public sealed class PreferencesFile(string path, Action<string, string>? move = null)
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

    /// <summary>The way out of an unreadable file, for when the person asks: it is moved aside under a dated name, never
    /// deleted or written over, and saving works again from defaults.</summary>
    /// <param name="stagedCopies">The device import folder. Which copies in it still wait was in the file, and the next
    /// delivered run clears it, so it is moved aside too.</param>
    /// <returns>Null, with everything as it was, when something could not be moved or the file had been read.</returns>
    public StartedOver? StartOver(DateTimeOffset now, string? stagedCopies = null)
    {
        if (!_unreadable) return null;
        var stamp = now.ToString("yyyy-MM-dd HH.mm.ss", CultureInfo.InvariantCulture);
        try
        {
            string? copies = null;
            if (stagedCopies is not null && Directory.Exists(stagedCopies)
                && Directory.EnumerateFileSystemEntries(stagedCopies).Any())
            {
                copies = Unused($"{stagedCopies} kept {stamp}", "");
                Directory.Move(stagedCopies, copies);
            }
            string? kept = Unused(Path.Combine(Path.GetDirectoryName(path)!, "settings unreadable " + stamp), ".json");
            try { (move ?? File.Move)(path, kept); }
            catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException) { kept = null; }
            catch
            {
                if (copies is not null) Directory.Move(copies, stagedCopies!);
                throw;
            }
            _unreadable = false;
            return new(new AppPreferences(), kept, copies);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
    }

    private static string Unused(string stem, string extension)
    {
        var name = stem + extension;
        for (var next = 2; File.Exists(name) || Directory.Exists(name); next++) name = $"{stem} {next}{extension}";
        return name;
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
