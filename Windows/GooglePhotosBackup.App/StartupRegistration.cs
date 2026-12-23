using GooglePhotosBackup.Core;
using Microsoft.Win32;

namespace GooglePhotosBackup.App;

/// <summary>Opening at sign-in, as a value under the user's Run key: the app is unpackaged and installed per user, so
/// a packaged app's startup task is not open to it. The installer's uninstaller removes the value.</summary>
internal static class StartupRegistration
{
    /// <summary>Named again in scripts/windows-installer.iss.</summary>
    public const string ValueName = "GooglePhotosBackup";
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";

    public static bool IsRegistered(string name = ValueName)
    {
        using var key = Registry.CurrentUser.OpenSubKey(RunKey);
        return key?.GetValue(name) is string;
    }

    /// <summary>False when Windows would not take it.</summary>
    public static bool Apply(bool enabled, string name = ValueName)
    {
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(RunKey);
            if (!enabled)
            {
                key.DeleteValue(name, throwOnMissingValue: false);
                return true;
            }
            if (Environment.ProcessPath is not { } executable || StartupCommand.For(executable) is not { } command)
                return false;
            key.SetValue(name, command, RegistryValueKind.String);
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        { return false; }
    }
}
