using System.Diagnostics;
using System.Reflection;
using GooglePhotosBackup.Core;
using Microsoft.UI.Xaml;

namespace GooglePhotosBackup.App;

// Manual update only: nothing here runs until the person presses Check for Updates.
public sealed partial class MainWindow
{
    private const string UpdateBlockedMessage = "Wait for the backup to finish, or stop it, then update.";
    private AppVersion? _currentVersion;
    private UpdateAvailable? _availableUpdate;
    private bool _checkingForUpdate;
    private bool _installingUpdate;
    private bool _stagingDeviceMedia;

    /// <summary>What Settings shows; the CI window check compares it with the VERSION file.</summary>
    public string ShownVersionText => VersionText.Text;

    private void InitializeUpdates()
    {
        _currentVersion = ReadRunningVersion();
        VersionText.Text = _currentVersion is { } version ? $"Version {version}" : "Version unknown";
    }

    private static AppVersion? ReadRunningVersion()
    {
        var assembly = typeof(MainWindow).Assembly;
        // The SDK appends "+<commit>" to the informational version of a published build.
        var text = assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion?.Split('+')[0];
        if (AppVersion.TryParse(text, out var version)) return version;
        return assembly.GetName().Version is { } fallback ? new AppVersion(fallback.Major, fallback.Minor, fallback.Build) : null;
    }

    /// <summary>The app's own notion of a long job: every state that RefreshControls treats as busy, plus staging and
    /// reclaim. An automatic run does not count: it is stopped for the update, or it could hold one off for ever.</summary>
    private bool UpdateBlockedByWork() =>
        (_runCancellation is not null && !_automaticRun) || _icloudRunCancellation is not null || _connecting || _icloudConnecting
        || _signInWindow is not null || _stagingDeviceMedia || _icloudReclaiming || ReplicateRunning;

    private async void CheckForUpdates_Click(object sender, RoutedEventArgs args)
    {
        if (_checkingForUpdate || _installingUpdate) return;
        _availableUpdate = null;
        if (_currentVersion is not { } current)
        {
            UpdateStatusText.Text = "This copy of Photos Backup does not know its own version, so it cannot compare. Download the latest installer from GitHub.";
            RefreshUpdateControls();
            return;
        }
        _checkingForUpdate = true;
        UpdateProgressBar.IsIndeterminate = true;
        UpdateStatusText.Text = "Checking for updates";
        RefreshUpdateControls();
        try
        {
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(30) };
            var result = await UpdateChecker.CheckAsync(http, current, UpdateChecker.CurrentArchitecture(), CancellationToken.None);
            _availableUpdate = result as UpdateAvailable;
            UpdateStatusText.Text = result.Message;
        }
        catch (Exception) { UpdateStatusText.Text = "The update check failed unexpectedly. Try again."; }
        finally { _checkingForUpdate = false; RefreshUpdateControls(); }
    }

    private async void UpdateInstall_Click(object sender, RoutedEventArgs args)
    {
        if (_checkingForUpdate || _installingUpdate
            || _availableUpdate is not { } update || update.Installer is not { } installer) return;
        if (UpdateBlockedByWork()) { UpdateStatusText.Text = UpdateBlockedMessage; return; }
        _installingUpdate = true;
        UpdateProgressBar.IsIndeterminate = true;
        UpdateStatusText.Text = $"Downloading Photos Backup {update.Latest}";
        RefreshUpdateControls();
        string? installerPath = null;
        try
        {
            // The timeout covers the wait for GitHub's first answer; a stalled transfer is stopped by the downloader.
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(60) };
            var result = await UpdateDownloader.DownloadAndVerifyAsync(http, installer,
                progress => DispatcherQueue.TryEnqueue(() => ShowDownloadProgress(update.Latest, progress)), CancellationToken.None);
            if (result is UpdateDownloadFailed failed) { UpdateStatusText.Text = failed.Message; return; }
            installerPath = ((UpdateVerified)result).InstallerPath;

            // What it had confirmed is kept; no other starts while an update is installing.
            if (_scheduler is not null) await _scheduler.StopAsync();
            // A backup may have been started while the download ran; check again at the moment of no return.
            if (UpdateBlockedByWork())
            {
                UpdateDownloader.Discard(installerPath);
                UpdateStatusText.Text = UpdateBlockedMessage;
                return;
            }
            UpdateStatusText.Text = "Installing the update. Photos Backup will close and open again.";
            var start = new ProcessStartInfo(installerPath) { UseShellExecute = false };
            foreach (var argument in UpdateInstallerCommand.Arguments) start.ArgumentList.Add(argument);
            Process.Start(start)?.Dispose();
            // The installer replaces this app's files, so the app must be gone before it gets far.
            _tray?.Dispose();
            Environment.Exit(0);
        }
        catch (Exception)
        {
            if (installerPath is not null) UpdateDownloader.Discard(installerPath);
            UpdateStatusText.Text = "The update could not be installed. Use What's New to download the installer yourself.";
        }
        finally { _installingUpdate = false; RefreshUpdateControls(); RefreshReplicate(); _scheduler?.Idle(); }
    }

    private void WhatsNew_Click(object sender, RoutedEventArgs args)
    {
        if (_availableUpdate is not { } update) return;
        try { Process.Start(new ProcessStartInfo(update.ReleaseUrl) { UseShellExecute = true })?.Dispose(); }
        catch (Exception) { UpdateStatusText.Text = $"The release page could not be opened. It is at {update.ReleaseUrl}"; }
    }

    private void ShowDownloadProgress(AppVersion version, UpdateProgress progress)
    {
        if (!_installingUpdate) return;
        if (progress.Stage == UpdateStage.Verifying)
        {
            UpdateProgressBar.IsIndeterminate = true;
            UpdateStatusText.Text = "Checking the download against GitHub's checksum";
        }
        else if (progress.Total is { } total && total > 0)
        {
            UpdateProgressBar.IsIndeterminate = false;
            UpdateProgressBar.Value = 100.0 * progress.Received / total;
            UpdateStatusText.Text = $"Downloading Photos Backup {version}: {Megabytes(progress.Received)} of {Megabytes(total)}";
        }
        else UpdateStatusText.Text = $"Downloading Photos Backup {version}: {Megabytes(progress.Received)}";
    }

    private static string Megabytes(long bytes) => $"{bytes / 1_000_000.0:0.0} MB";

    private void RefreshUpdateControls()
    {
        var working = _checkingForUpdate || _installingUpdate;
        CheckUpdatesButton.IsEnabled = !working;
        UpdateInstallButton.Visibility = _availableUpdate?.Installer is not null ? Visibility.Visible : Visibility.Collapsed;
        UpdateInstallButton.IsEnabled = !working;
        WhatsNewButton.Visibility = _availableUpdate is not null ? Visibility.Visible : Visibility.Collapsed;
        WhatsNewButton.IsEnabled = !_installingUpdate;
        UpdateProgressBar.Visibility = working ? Visibility.Visible : Visibility.Collapsed;
    }
}
