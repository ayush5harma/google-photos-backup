namespace GooglePhotosBackup.Core;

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

    public static bool IsBackground(IReadOnlyList<string> arguments) =>
        arguments.Contains(BackgroundSwitch, StringComparer.OrdinalIgnoreCase);
}
