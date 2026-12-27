using System.ComponentModel;
using System.Diagnostics;
using System.Text;
using GooglePhotosBackup.Core;

namespace GooglePhotosBackup.App;

/// <summary>Hands <see cref="ScheduledTask"/>'s definitions to Windows through schtasks.exe. Its output is not read:
/// it is in Windows' language, and only the exit code is needed.</summary>
internal static class ScheduledTaskRegistration
{
    private static readonly TimeSpan Patience = TimeSpan.FromSeconds(8);

    /// <summary>False when Windows would not take it.</summary>
    public static async Task<bool> RegisterAsync(string name, string xml)
    {
        var file = Path.Combine(Path.GetTempPath(), "GooglePhotosBackupTask-" + Guid.NewGuid().ToString("N") + ".xml");
        try
        {
            await File.WriteAllTextAsync(file, xml, Encoding.Unicode);
            return await RunAsync(ScheduledTask.CreateArguments(name, file));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
        finally
        {
            try { File.Delete(file); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
    }

    /// <summary>Also the answer when there was none to remove, so it is not looked at.</summary>
    public static Task RemoveAsync(string name) => RunAsync(ScheduledTask.DeleteArguments(name));

    public static Task<bool> ExistsAsync(string name) => RunAsync(["/query", "/tn", name]);

    private static async Task<bool> RunAsync(IReadOnlyList<string> arguments)
    {
        // By its full path, so that no other program of the name is run.
        var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "schtasks.exe"))
        {
            UseShellExecute = false,
            CreateNoWindow = true
        };
        foreach (var argument in arguments) start.ArgumentList.Add(argument);
        try
        {
            using var process = Process.Start(start);
            if (process is null) return false;
            using var patience = new CancellationTokenSource(Patience);
            try { await process.WaitForExitAsync(patience.Token); }
            catch (OperationCanceledException)
            {
                process.Kill();
                return false;
            }
            return process.ExitCode == 0;
        }
        catch (Exception error) when (error is Win32Exception or InvalidOperationException) { return false; }
    }
}
