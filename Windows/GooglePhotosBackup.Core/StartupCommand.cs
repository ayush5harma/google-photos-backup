namespace GooglePhotosBackup.Core;

/// <summary>What a start of the app does: nothing, stay in the notification area, or show the window.</summary>
public enum Launch { Exit, Hidden, Window }

/// <summary>The command Windows runs at sign-in, from the per-user Run key.</summary>
public static class StartupCommand
{
    /// <summary>Opens into the notification area instead of putting a window in front of someone signing in.</summary>
    public const string BackgroundSwitch = "--background";

    /// <summary>A mutex the installer holds while it runs (SetupMutex in scripts/windows-installer.iss). A hidden start
    /// then would run files that are being replaced.</summary>
    public const string SetupMutex = "GooglePhotosBackupSetup";

    /// <summary>"The data value for a key is a command line no longer than 260 characters" (Microsoft's Run and
    /// RunOnce documentation).</summary>
    private const int LongestCommand = 260;

    public static string? For(string executable)
    {
        var command = $"\"{executable}\" {BackgroundSwitch}";
        return command.Length <= LongestCommand ? command : null;
    }

    /// <summary>Whether the sign-in entry should be there; null to leave it as it is, because settings that could not
    /// be read are defaults and say nothing about what was asked for.</summary>
    public static bool? Wanted(AppPreferences preferences) =>
        preferences.LoadFailed ? null : preferences.AutomaticBackups && preferences.StartAtSignIn;

    /// <summary>A hidden start with unread settings shows the window: Windows was asked to make it for automatic
    /// backups, which the defaults would end without a word.</summary>
    public static Launch LaunchFor(bool background, AppPreferences preferences) =>
        !background || preferences.LoadFailed ? Launch.Window
        : preferences.AutomaticBackups ? Launch.Hidden : Launch.Exit;

    public static bool IsBackground(IReadOnlyList<string> arguments) =>
        arguments.Contains(BackgroundSwitch, StringComparer.OrdinalIgnoreCase);
}
