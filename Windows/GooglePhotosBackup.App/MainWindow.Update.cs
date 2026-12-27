using System.Diagnostics;
using System.Reflection;
using GooglePhotosBackup.Core;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;

namespace GooglePhotosBackup.App;

// 2026-12-27: besides Check for Updates, opening the window asks GitHub at most once a day (unless that is switched
// off) and offers a newer version in a banner. Nothing is downloaded or installed until the person presses Update.
public sealed partial class MainWindow
{
    private const string UpdateBlockedMessage = "Wait for the backup to finish, or stop it, then update.";
    private const string NoInstallerMessage =
        "Its release has no installer this app can verify. Open the release page from What's new to download it yourself.";
    private AppVersion? _currentVersion;
    private readonly UpdateBannerState _updates = new();
    private bool _checkingForUpdate;
    private bool _checkingAutomatically;
    private int _manualChecks;
    private bool _installingUpdate;
    private bool _stagingDeviceMedia;
    private bool _restoreUpdateOffer;
    private string _updateBannerStatus = "";
    private ContentDialog? _whatsNewDialog;

    /// <summary>What Settings shows; the CI window check compares it with the VERSION file.</summary>
    public string ShownVersionText => VersionText.Text;

    private void InitializeUpdates()
    {
        _currentVersion = ReadRunningVersion();
        VersionText.Text = _currentVersion is { } version ? $"Version {version}" : "Version unknown";
        ShowUpdateSwitch();
    }

    /// <summary>Once the settings are loaded; never in the CI window check, which must not reach GitHub.</summary>
    private void InitializeUpdateChecks()
    {
        ShowUpdateSwitch();
        _restoreUpdateOffer = _currentVersion is { } current && UpdateOffer.ShouldRestore(
            _preferences.FoundUpdateVersion, _preferences.SkippedUpdateVersion, current);
        // A start into the notification area is never activated, so nothing is asked until the window is opened.
        Activated += (_, args) =>
        {
            if (OpenedByPerson(args)) CheckForUpdatesAutomatically();
        };
    }

    /// <summary>A right click on the notification icon makes even the hidden window the foreground one; only a
    /// window that can be seen has been opened.</summary>
    private bool OpenedByPerson(WindowActivatedEventArgs args) =>
        args.WindowActivationState != WindowActivationState.Deactivated && AppWindow.IsVisible;

    private void ShowUpdateSwitch()
    {
        var loading = _loadingSettings;
        _loadingSettings = true;
        UpdateAutomaticToggle.IsOn = _preferences.CheckForUpdatesAutomatically;
        _loadingSettings = loading;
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

    private async Task<UpdateCheckResult> AskGitHubAsync(AppVersion current)
    {
        using var http = new HttpClient();
        var result = await UpdateChecker.CheckAsync(http, current, UpdateChecker.CurrentArchitecture(), CancellationToken.None);
        // A check begun before Update was pressed must not remove the installer about to be started.
        if (!_installingUpdate) UpdateDownloader.Prune(result);
        return result;
    }

    // 2026-12-27: each handler below is async void, where anything that gets out (at start, or after the window has
    // closed) ends the app.

    private async void CheckForUpdatesAutomatically()
    {
        try { await CheckForUpdatesAutomaticallyAsync(); }
        catch (Exception) { }
    }

    private async void CheckForUpdates_Click(object sender, RoutedEventArgs args)
    {
        try { await CheckForUpdatesAsync(); }
        catch (Exception) { }
    }

    private async void UpdateInstall_Click(object sender, RoutedEventArgs args)
    {
        try { await InstallUpdateAsync(); }
        catch (Exception) { }
    }

    private async void WhatsNew_Click(object sender, RoutedEventArgs args)
    {
        try { await ShowWhatsNewAsync(); }
        // WinUI allows one dialog at a time and throws for a second.
        catch (Exception) { }
    }

    /// <summary>Silent unless there is something newer to offer.</summary>
    private async Task CheckForUpdatesAutomaticallyAsync()
    {
        if (_checkingAutomatically || _checkingForUpdate || _installingUpdate || _quitting || _currentVersion is not { } current
            || !UpdateSchedule.IsDue(_preferences.ChecksAutomatically, _preferences.LastUpdateCheck,
                _preferences.LastUpdateCheckFailed, _restoreUpdateOffer, DateTimeOffset.UtcNow)) return;
        _checkingAutomatically = true;
        var manualChecks = _manualChecks;
        try
        {
            UpdateCheckResult result;
            try { result = await AskGitHubAsync(current); }
            // Only remembered, so that the next try waits an hour.
            catch (Exception) { result = new UpdateCheckFailed("unexpected error"); }
            // The button was pressed or the switch went off meanwhile: what the person did last stands.
            if (manualChecks != _manualChecks || _installingUpdate || _quitting
                || !_preferences.CheckForUpdatesAutomatically) return;
            UpdateOffer.Record(_preferences, result, DateTimeOffset.UtcNow, automatic: true);
            SaveUpdateState();
            if (result is UpdateCheckFailed) return;
            _restoreUpdateOffer = false;
            var offered = _updates.Offer;
            if (!_updates.AutomaticCheckEnded(result, _preferences.SkippedUpdateVersion)) return;
            if (result is UpdateAvailable found) UpdateStatusText.Text = found.Message;
            else if (offered is not null) UpdateStatusText.Text = "";
            _updateBannerStatus = "";
            RefreshUpdateControls();
        }
        finally { _checkingAutomatically = false; }
    }

    private async Task CheckForUpdatesAsync()
    {
        if (_checkingForUpdate || _installingUpdate) return;
        if (_currentVersion is not { } current)
        {
            UpdateStatusText.Text = "This copy of Photos Backup does not know its own version, so it cannot compare. Download the latest installer from GitHub.";
            return;
        }
        _checkingForUpdate = true;
        _manualChecks++;
        ShowUpdateProgress(null);
        UpdateStatusText.Text = "Checking for updates";
        RefreshUpdateControls();
        try
        {
            var result = await AskGitHubAsync(current);
            // A failed check leaves an offer already on screen where it is.
            _updates.ManualCheckEnded(result);
            UpdateStatusText.Text = result.Message;
            UpdateOffer.Record(_preferences, result, DateTimeOffset.UtcNow, automatic: false);
            if (result is not UpdateCheckFailed)
            {
                _restoreUpdateOffer = false;
                _updateBannerStatus = "";
            }
            SaveUpdateState();
        }
        catch (Exception) { UpdateStatusText.Text = "The update check failed unexpectedly. Try again."; }
        finally { _checkingForUpdate = false; RefreshUpdateControls(); }
    }

    private async Task InstallUpdateAsync()
    {
        if (_checkingForUpdate || _installingUpdate
            || _updates.Offer is not { } update || update.Installer is not { } installer) return;
        if (UpdateBlockedByWork()) { ShowInstallStatus(UpdateBlockedMessage); return; }
        _installingUpdate = true;
        ShowUpdateProgress(null);
        ShowInstallStatus($"Downloading Photos Backup {update.Latest}");
        RefreshUpdateControls();
        try
        {
            // The timeout covers the wait for GitHub's first answer; a stalled transfer is stopped by the downloader.
            using var http = new HttpClient(UpdateConnection.CreateHandler()) { Timeout = TimeSpan.FromSeconds(60) };
            var result = await UpdateDownloader.DownloadAndVerifyAsync(http, installer,
                progress => DispatcherQueue.TryEnqueue(() => ShowDownloadProgress(update.Latest, progress)), CancellationToken.None);
            if (result is UpdateDownloadFailed failed) { ShowInstallStatus(failed.Message); return; }
            var installerPath = ((UpdateVerified)result).InstallerPath;

            // What it had confirmed is kept; no other starts while an update is installing.
            if (_scheduler is not null) await _scheduler.StopAsync(stillDue: true);
            // A backup may have been started while the download ran; check again at the moment of no return.
            // The verified download stays, so the next press does not fetch it again.
            if (UpdateBlockedByWork()) { ShowInstallStatus(UpdateBlockedMessage); return; }
            ShowInstallStatus("Installing the update. Photos Backup will close and open again.");
            var start = new ProcessStartInfo(installerPath) { UseShellExecute = false };
            foreach (var argument in UpdateInstallerCommand.Arguments) start.ArgumentList.Add(argument);
            Process.Start(start)?.Dispose();
            UpdateDownloader.InstallerStarted(installerPath);
            // The installer replaces this app's files, so the app must be gone before it gets far.
            _tray?.Dispose();
            Environment.Exit(0);
        }
        catch (Exception)
        {
            ShowInstallStatus("The update could not be installed. Use What's New to download the installer yourself.");
        }
        finally { _installingUpdate = false; RefreshUpdateControls(); RefreshReplicate(); _scheduler?.Idle(); }
    }

    private void UpdateLater_Click(object sender, RoutedEventArgs args)
    {
        _updates.Later();
        RefreshUpdateBanner();
    }

    private void UpdateAutomatic_Toggled(object sender, RoutedEventArgs args)
    {
        if (_loadingSettings || _store is null) return;
        _preferences.CheckForUpdatesAutomatically = UpdateAutomaticToggle.IsOn;
        SaveUpdateState();
    }

    /// <summary>Not SavePreferences: that one raises a notice and moves to Overview, and it would write over a
    /// settings file that could not be read.</summary>
    private void SaveUpdateState() => _store?.SaveUpdateState(_preferences);

    private async Task ShowWhatsNewAsync()
    {
        if (_updates.Offer is not { } update || _whatsNewDialog is not null) return;
        try
        {
            var answer = await (_whatsNewDialog = WhatsNewDialog(update)).ShowAsync();
            if (answer == ContentDialogResult.Primary) OpenReleasePage(update);
            else if (answer == ContentDialogResult.Secondary) SkipUpdate(update);
        }
        finally { _whatsNewDialog = null; }
    }

    private void SkipUpdate(UpdateAvailable update)
    {
        _preferences.SkippedUpdateVersion = update.Latest.ToString();
        _updates.Skip();
        SaveUpdateState();
        RefreshUpdateBanner();
    }

    private void OpenReleasePage(UpdateAvailable update)
    {
        try { Process.Start(new ProcessStartInfo(update.NotesPageUrl) { UseShellExecute = true })?.Dispose(); }
        catch (Exception) { ShowInstallStatus($"The release page could not be opened. It is at {update.NotesPageUrl}"); }
    }

    private ContentDialog WhatsNewDialog(UpdateAvailable update) => new()
    {
        XamlRoot = Content.XamlRoot, Title = "What's new",
        Content = new ScrollViewer { Content = NotesPanel(update.Notes) },
        PrimaryButtonText = "Open release page", SecondaryButtonText = "Skip this version", CloseButtonText = "Close",
        DefaultButton = ContentDialogButton.Close
    };

    // The notes are remote text: they only ever become the text of a Run, so nothing in them is markup, is fetched
    // or can be clicked.
    private static StackPanel NotesPanel(WhatsNew notes)
    {
        var panel = new StackPanel { Spacing = 6 };
        foreach (var release in notes.Releases)
        {
            panel.Children.Add(Heading(release.Published is { } published
                ? $"Version {release.Version}, {published.LocalDateTime:d}" : $"Version {release.Version}"));
            if (release.Lines.Count == 0) panel.Children.Add(Wrapped("No notes were written for this release.", faint: true));
            foreach (var line in release.Lines) panel.Children.Add(NoteText(line));
        }
        if (notes.Cut) panel.Children.Add(Strong(ReleaseNotes.CutLine));
        return panel;
    }

    private static TextBlock NoteText(NoteLine line)
    {
        var block = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        if (line.Kind == NoteLineKind.Heading) block.FontWeight = FontWeights.SemiBold;
        if (line.Kind == NoteLineKind.Bullet)
        {
            block.Margin = new Thickness(12 * (line.Depth + 1), 0, 0, 0);
            block.Inlines.Add(new Run { Text = "• " });
        }
        foreach (var run in line.Runs)
        {
            var inline = new Run { Text = run.Text };
            if (run.Bold) inline.FontWeight = FontWeights.SemiBold;
            if (run.Code) inline.FontFamily = new FontFamily("Consolas");
            block.Inlines.Add(inline);
        }
        return block;
    }

    /// <summary>Settings and the banner say the same about an update being installed.</summary>
    private void ShowInstallStatus(string message)
    {
        UpdateStatusText.Text = _updateBannerStatus = message;
        RefreshUpdateBanner();
    }

    /// <param name="percent">Null when there is no amount to show.</param>
    private void ShowUpdateProgress(double? percent)
    {
        foreach (var bar in new[] { UpdateProgressBar, UpdateBannerProgress })
        {
            bar.IsIndeterminate = percent is null;
            if (percent is { } value) bar.Value = value;
        }
    }

    private void ShowDownloadProgress(AppVersion version, UpdateProgress progress)
    {
        if (!_installingUpdate) return;
        if (progress.Stage == UpdateStage.Verifying)
        {
            ShowUpdateProgress(null);
            ShowInstallStatus("Checking the download against GitHub's checksum");
        }
        else if (progress.Total is { } total && total > 0)
        {
            ShowUpdateProgress(100.0 * progress.Received / total);
            ShowInstallStatus($"Downloading Photos Backup {version}: {Megabytes(progress.Received)} of {Megabytes(total)}");
        }
        else ShowInstallStatus($"Downloading Photos Backup {version}: {Megabytes(progress.Received)}");
    }

    private static string Megabytes(long bytes) => $"{bytes / 1_000_000.0:0.0} MB";

    private void RefreshUpdateControls()
    {
        var working = _checkingForUpdate || _installingUpdate;
        CheckUpdatesButton.IsEnabled = !working;
        UpdateInstallButton.Visibility = _updates.Offer?.Installer is not null ? Visibility.Visible : Visibility.Collapsed;
        UpdateInstallButton.IsEnabled = !working;
        WhatsNewButton.Visibility = _updates.Offer is not null ? Visibility.Visible : Visibility.Collapsed;
        WhatsNewButton.IsEnabled = !_installingUpdate;
        UpdateProgressBar.Visibility = working ? Visibility.Visible : Visibility.Collapsed;
        RefreshUpdateBanner();
    }

    private void RefreshUpdateBanner()
    {
        if (_updates.Offer is not { } update)
        {
            UpdateBanner.IsOpen = false;
            return;
        }
        UpdateBanner.Title = $"Photos Backup {update.Latest} is available";
        var status = _updateBannerStatus.Length > 0 ? _updateBannerStatus : update.Installer is null ? NoInstallerMessage : "";
        UpdateBannerStatus.Text = status;
        UpdateBannerStatus.Visibility = status.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        UpdateBannerProgress.Visibility = _installingUpdate ? Visibility.Visible : Visibility.Collapsed;
        BannerUpdateButton.Visibility = update.Installer is not null ? Visibility.Visible : Visibility.Collapsed;
        BannerUpdateButton.IsEnabled = !_installingUpdate && !_checkingForUpdate;
        BannerWhatsNewButton.IsEnabled = !_installingUpdate;
        BannerLaterButton.IsEnabled = !_installingUpdate;
        UpdateBanner.IsOpen = _updates.Shows(_preferences.SkippedUpdateVersion);
    }

    // CI

    /// <summary>Whether activating the window counted as opening it: <see cref="OpenedByPerson"/> depends on the
    /// window being visible by then, which only a real window shows.</summary>
    public bool ActivationCountedAsOpening { get; private set; }

    /// <summary>The CI window check: the banner draws for a fixture release, and What's new opens with its notes.
    /// </summary>
    public async Task<bool> ValidateUpdateSmokeAsync(string? screenshotDirectory)
    {
        const string releases = """
            [{"tag_name":"v999.0.0","draft":false,"prerelease":false,"published_at":"2026-12-27T12:00:00Z","assets":[],
              "body":"## What changed\n\n- **Bold text**, `code` and a [link](https://example.invalid).\n\nA paragraph."}]
            """;
        if (_currentVersion is not { } current
            || UpdateChecker.Evaluate(releases, current, UpdateChecker.CurrentArchitecture()) is not UpdateAvailable found)
            return false;
        _updates.ManualCheckEnded(found with
        {
            Installer = new UpdateInstaller("fixture.exe", "https://github.com/fixture.exe", new string('0', 64), 0)
        });
        try
        {
            RefreshUpdateControls();
            await Task.Delay(300);
            Navigation.UpdateLayout();
            var banner = UpdateBanner.IsOpen && BannerWhatsNewButton.ActualHeight > 0 && BannerUpdateButton.ActualHeight > 0
                && BannerLaterButton.ActualHeight > 0;
            if (screenshotDirectory is not null)
                await SaveScreenshotAsync(Path.Combine(screenshotDirectory, "ui-smoke-update.png"));

            var dialog = _whatsNewDialog = WhatsNewDialog(_updates.Offer!);
            var shown = dialog.ShowAsync();
            await Task.Delay(500);
            var notes = (StackPanel)((ScrollViewer)dialog.Content).Content;
            var drawn = notes.Children.Count == 4 && notes.Children.OfType<TextBlock>().All(block => block.ActualHeight > 0);
            if (screenshotDirectory is not null)
                await SaveScreenshotAsync(Path.Combine(screenshotDirectory, "ui-smoke-whats-new.png"), dialog);
            dialog.Hide();
            await shown;
            return banner && drawn;
        }
        finally
        {
            _whatsNewDialog = null;
            _updates.ManualCheckEnded(new UpToDate(current));
            RefreshUpdateControls();
        }
    }
}
