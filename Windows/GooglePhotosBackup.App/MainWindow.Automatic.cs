using System.Security.Principal;
using GooglePhotosBackup.Core;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using static GooglePhotosBackup.App.NativeMethods;

namespace GooglePhotosBackup.App;

/// <summary>What the window showed of the automatic-backup parts, for the CI window check.</summary>
public sealed record AutomaticSmoke(bool SettingsRendered, bool TaskbarPresent, bool TrayIconAdded, string TrayDetail,
    bool PowerAndWindowHooked, bool StartupRoundTrip, bool ScheduledTaskRoundTrip, string Conditions);

// Automatic backups. The scheduler in Core decides when; this is what the window does for it: the same run a manual
// backup uses, the notification area, what Windows says about power and network, and the settings.
public sealed partial class MainWindow : IAutomaticHost
{
    private readonly FingerprintCache _fingerprints = new();
    private readonly AutomaticNotices _notices = new(TimeProvider.System);
    private AutomaticScheduler? _scheduler;
    private FileSystemFolderWatcher? _watcher;
    private SystemConditions? _conditions;
    private SubclassProc? _windowProcedure;
    private TrayIcon? _tray;
    private bool _automaticRun;
    private IReadOnlyCollection<string> _missingFolders = [];
    private readonly UnattendedFiles _unattendedFiles = new(TimeProvider.System);
    /// <summary>The run in progress could not take a folder or an account.</summary>
    private bool _leftSomethingOut;
    private bool _quitting;
    /// <summary>One schtasks at a time, in the order asked.</summary>
    private readonly SemaphoreSlim _scheduledTaskTurn = new(1, 1);
    private bool _scheduledTaskFailed;

    /// <summary>Windows allows about five seconds from the end-of-session message before ending the process itself.
    /// </summary>
    private static readonly TimeSpan SessionEndWait = TimeSpan.FromSeconds(3);

    private nint WindowHandle => WinRT.Interop.WindowNative.GetWindowHandle(this);

    private static string IconPath => Path.Combine(AppContext.BaseDirectory, "Assets", "app-icon.ico");

    private void InitializeAutomatic()
    {
        _scheduler = new AutomaticScheduler(this, TimeProvider.System, work => DispatcherQueue.TryEnqueue(() => work()));
        _scheduler.RestoreSignInStops(_preferences.AccountsNeedingSignIn);
        foreach (var (id, status) in MultiAccountBackup.StatusAtStart(_accounts!.Accounts,
                     _preferences.AccountsNeedingSignIn))
            _accountStatus[id] = status;
        _scheduler.SignInStopsChanged += stops =>
        {
            _preferences.AccountsNeedingSignIn = [.. stops];
            SavePreferences();
        };
        _scheduler.RestoreSchedule(_preferences.Schedule, _preferences.LastAutomaticStart,
            _preferences.NextScheduledRun);
        _scheduler.ScheduleMarksChanged += (lastStart, nextRun) =>
        {
            _preferences.LastAutomaticStart = lastStart;
            _preferences.NextScheduledRun = nextRun;
            // Not the person's change, so never over settings that could not be read.
            SaveUpdateState();
            ShowAutomatic();
        };
        _scheduler.RunFinished += results =>
        {
            if (_notices.HistoryNote(results) is { } note) AddHistoryNote(note);
            Notify(_notices.After(results, _preferences.NotifyWhenFinished, _preferences.NotifyAboutProblems,
                _leftSomethingOut));
        };
        _scheduler.Changed += ShowAutomatic;
        // A watched folder keeps its drive from being ejected, so only drives that stay are watched.
        _watcher = new FileSystemFolderWatcher(OnFixedDrive);
        _watcher.Changed += _scheduler.FolderChanged;

        _windowProcedure = WindowProcedure;
        SetWindowSubclass(WindowHandle, _windowProcedure, 1, 0);
        _conditions = new SystemConditions(WindowHandle, () => DispatcherQueue.TryEnqueue(ReadConditions));
        AppWindow.Closing += Window_Closing;

        ShowAutomaticSettings();

        // Before the scheduler is switched on, so its first run already respects them.
        ReadConditions();
        // Once the window is built: a run must not start from inside its constructor.
        DispatcherQueue.TryEnqueue(ApplyAutomatic);
    }

    private void ShowAutomaticSettings()
    {
        var loading = _loadingSettings;
        _loadingSettings = true;
        AutomaticToggle.IsOn = _preferences.AutomaticBackups;
        StartAtSignInToggle.IsOn = _preferences.StartAtSignIn;
        PauseMeteredToggle.IsOn = _preferences.PauseOnMeteredNetwork;
        PauseBatteryToggle.IsOn = _preferences.PauseOnBattery;
        PauseSaverToggle.IsOn = _preferences.PauseOnBatterySaver;
        NotifyFinishedToggle.IsOn = _preferences.NotifyWhenFinished;
        NotifyProblemsToggle.IsOn = _preferences.NotifyAboutProblems;
        ShowSavedSchedule();
        _loadingSettings = loading;
    }

    private void CloseAutomatic()
    {
        _scheduler?.Dispose();
        if (_windowProcedure is not null) RemoveWindowSubclass(WindowHandle, _windowProcedure, 1);
        _watcher?.Dispose();
        _conditions?.Dispose();
        _tray?.Dispose();
        _tray = null;
    }

    /// <summary>Brings everything in line with the settings.</summary>
    private void ApplyAutomatic()
    {
        var on = _preferences.AutomaticBackups;
        ShowTrayIcon(on);
        WatchFolders();
        _scheduler?.Configure(on, _preferences.ConditionFlags, _preferences.Schedule);
        _ = ApplyScheduledTaskAsync();
        if (StartupCommand.Wanted(_preferences) is { } atSignIn && !StartupRegistration.Apply(atSignIn) && atSignIn)
            ShowNotice("Opening at sign-in could not be set up for this copy of the app.", InfoBarSeverity.Warning,
                navigate: false);
        RefreshControls();
    }

    private BackupEvery ShownEvery =>
        Enum.TryParse<BackupEvery>((ScheduleBox.SelectedItem as ComboBoxItem)?.Tag?.ToString(), out var every)
            ? every : BackupEvery.ThroughTheDay;

    private void ShowSavedSchedule()
    {
        var loading = _loadingSettings;
        _loadingSettings = true;
        ScheduleBox.SelectedIndex = (int)_preferences.BackupEvery;
        ScheduleTimePicker.SelectedTime = TimeSpan.FromMinutes(_preferences.BackupMinuteOfDay);
        _loadingSettings = loading;
        ShowScheduleDetail();
    }

    /// <summary>The time and the line under "When", for what is selected there.</summary>
    private void ShowScheduleDetail()
    {
        var every = ShownEvery;
        ScheduleTimePicker.Visibility = every == BackupEvery.Daily ? Visibility.Visible : Visibility.Collapsed;
        ScheduleNote.Text = AutomaticText.WhenNote(new BackupSchedule(every),
            pickingTime: every == BackupEvery.Daily && _preferences.BackupEvery != BackupEvery.Daily,
            _scheduledTaskFailed,
            percentInPath: Environment.ProcessPath is { } executable && !ScheduledTask.CanStart(executable),
            unsaved: _preferences.LoadFailed);
    }

    private void Schedule_SelectionChanged(object sender, SelectionChangedEventArgs args)
    {
        if (_loadingSettings || _scheduler is null) return;
        var every = ShownEvery;
        // Once a day is saved only when a time is confirmed. The picker is emptied, because it says nothing when the
        // time confirmed is the one it already shows.
        if (every == BackupEvery.Daily && _preferences.BackupEvery != BackupEvery.Daily)
        {
            var loading = _loadingSettings;
            _loadingSettings = true;
            ScheduleTimePicker.SelectedTime = null;
            _loadingSettings = loading;
            ShowScheduleDetail();
            return;
        }
        if (every == _preferences.BackupEvery)
        {
            ShowSavedSchedule();
            return;
        }
        _preferences.BackupEvery = every;
        SaveSchedule();
    }

    private void ScheduleTime_Changed(TimePicker sender, TimePickerSelectedValueChangedEventArgs args)
    {
        if (_loadingSettings || _scheduler is null || args.NewTime is not { } time
            || ShownEvery != BackupEvery.Daily) return;
        _preferences.BackupEvery = BackupEvery.Daily;
        _preferences.BackupMinuteOfDay = (int)time.TotalMinutes;
        SaveSchedule();
    }

    private void SaveSchedule()
    {
        SavePreferences();
        // A backup that is running goes on.
        _scheduler?.Configure(_preferences.AutomaticBackups, _preferences.ConditionFlags, _preferences.Schedule);
        ShowScheduleDetail();
        _ = ApplyScheduledTaskAsync();
        RefreshControls();
    }

    /// <summary>Makes, renews or removes the Windows task that starts the app for a timed backup.</summary>
    private async Task ApplyScheduledTaskAsync()
    {
        await _scheduledTaskTurn.WaitAsync();
        try
        {
            var action = ScheduledTask.ActionFor(_preferences, Environment.ProcessPath);
            var failed = false;
            var name = ScheduledTask.NameFor(Environment.UserName);
            if (action == ScheduledTaskAction.Remove) await ScheduledTaskRegistration.RemoveAsync(name);
            else if (action == ScheduledTaskAction.Register)
            {
                using var user = WindowsIdentity.GetCurrent();
                var xml = Environment.ProcessPath is { } executable && user.User?.Value is { } sid
                    ? ScheduledTask.Xml(_preferences.Schedule, _preferences.NextScheduledRun, DateTimeOffset.UtcNow,
                        TimeZoneInfo.Local, executable, sid)
                    : null;
                failed = xml is null || !await ScheduledTaskRegistration.RegisterAsync(name, xml);
            }
            _scheduledTaskFailed = failed;
            ShowScheduleDetail();
        }
        finally { _scheduledTaskTurn.Release(); }
    }

    private void WatchFolders() => _ = _watcher?.WatchAsync(_preferences.AutomaticBackups ? [.. _folders] : []);

    private static bool OnFixedDrive(string folder)
    {
        try { return new DriveInfo(Path.GetPathRoot(Path.GetFullPath(folder))!).DriveType != DriveType.Removable; }
        // A network share has no drive letter to ask about.
        catch (Exception error) when (error is ArgumentException or IOException or UnauthorizedAccessException)
        { return true; }
    }

    private void ShowTrayIcon(bool shown)
    {
        if (shown && _tray is null)
        {
            _tray = new TrayIcon(WindowHandle, IconPath) { Menu = TrayMenu };
            _tray.Opened += () => DispatcherQueue.TryEnqueue(ShowFromBackground);
            _tray.NotificationClicked += () => DispatcherQueue.TryEnqueue(() =>
            {
                ShowFromBackground();
                Navigation.SelectedItem = Navigation.MenuItems.OfType<NavigationViewItem>()
                    .First(item => string.Equals(item.Tag?.ToString(), "activity", StringComparison.Ordinal));
            });
        }
        else if (!shown && _tray is not null)
        {
            _tray.Dispose();
            _tray = null;
        }
    }

    private IReadOnlyList<TrayMenuItem> TrayMenu()
    {
        if (_scheduler is null) return [];
        var waiting = _automaticRun && (_paused || _scheduler.Status.Waiting is not null);
        var paused = _scheduler.Status.UserPaused || (!_automaticRun && _paused);
        // Each action leaves the menu's message loop before it does anything.
        Action Later(Action action) => () => DispatcherQueue.TryEnqueue(() => action());
        return new TrayMenuItem[]
        {
            new(TrayHeadline()),
            TrayMenuItem.Separator,
            new("Back up now", waiting || StartButton.IsEnabled ? Later(BackUpNowFromTray) : null),
            paused ? new("Resume", Later(ResumeFromTray)) : new("Pause", Later(PauseFromTray)),
            TrayMenuItem.Separator,
            new("Open", Later(ShowFromBackground)),
            new("Quit", Later(Quit))
        };
    }

    private string TrayHeadline() => _runCancellation is not null && !_automaticRun
        ? _paused ? "Paused" : "Backing up"
        : AutomaticText.Headline(_scheduler!.Status);

    private void BackUpNowFromTray()
    {
        NoticeBar.IsOpen = false;
        Start_Click(this, new RoutedEventArgs());
        // It could not start and says why in the window.
        if (_runCancellation is null && NoticeBar.IsOpen) ShowFromBackground();
    }

    private void PauseFromTray()
    {
        _scheduler?.Pause();
        if (!_automaticRun) HoldBackup();
        RefreshControls();
    }

    private void ResumeFromTray()
    {
        _scheduler?.Resume();
        if (!_automaticRun && _paused) ResumeBackup();
        RefreshControls();
    }

    public void ShowFromBackground()
    {
        AppWindow.Show();
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } presenter)
            presenter.Restore();
        Activate();
        SetForegroundWindow(WindowHandle);
    }

    /// <summary>Stops what is running, keeping what was confirmed, and ends the app.</summary>
    public async void Quit()
    {
        if (_quitting) return;
        _quitting = true;
        _runCancellation?.Cancel();
        _icloudRunCancellation?.Cancel();
        if (_scheduler is not null)
            await Task.WhenAny(_scheduler.StopAsync(), Task.Delay(TimeSpan.FromSeconds(10)));
        // An interval's task is counted from the time now waited for, which runs have moved since it was made. A task
        // being removed is waited for too.
        if (ScheduledTask.ActionFor(_preferences) != ScheduledTaskAction.LeaveAlone)
            await Task.WhenAny(ApplyScheduledTaskAsync(), Task.Delay(TimeSpan.FromSeconds(10)));
        Close();
        Application.Current.Exit();
    }

    /// <summary>With automatic backups on, closing the window leaves the app in the notification area.</summary>
    private void Window_Closing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        // Never hidden without an icon to bring it back.
        if (_quitting || !_preferences.AutomaticBackups || _tray?.Added != true) return;
        args.Cancel = true;
        ClearICloudPendingSignIn();
        sender.Hide();
    }

    private nint WindowProcedure(nint window, uint message, nint wParam, nint lParam, nuint id, nuint data)
    {
        // Nothing thrown here may reach Windows.
        try
        {
            if (_tray?.Handle(message, wParam, lParam) == true) return 0;
            if (message == WmTimeChange)
            {
                // .NET keeps the zone it first read until told otherwise.
                TimeZoneInfo.ClearCachedData();
                DispatcherQueue.TryEnqueue(() => _scheduler?.ClockChanged());
            }
            else if (message == WmPowerBroadcast)
            {
                if (wParam == PbtResumeAutomatic) _scheduler?.Woke();
                DispatcherQueue.TryEnqueue(ReadConditions);
            }
            // Signing out, shutting down, or an installer replacing the files: really end, window hidden or not.
            else if (message == WmEndSession && wParam != 0)
            {
                try
                {
                    // Every uploader goes with the app: one left behind would keep its files open and go on writing.
                    _runCancellation?.Cancel();
                    _icloudRunCancellation?.Cancel();
                    CloseReplicate(SessionEndWait);
                    _tray?.Dispose();
                }
                finally { Environment.Exit(0); }
            }
        }
        catch (Exception) { }
        return DefSubclassProc(window, message, wParam, lParam);
    }

    private void ReadConditions()
    {
        var network = SystemConditions.Network();
        var power = SystemConditions.Power();
        _scheduler?.ConditionsChanged(network, power);
        ConditionsSummaryText.Text = "Right now: " + ConditionsEvaluator.Summary(network, power);
    }

    private void ShowAutomatic()
    {
        if (_scheduler is null) return;
        var status = _scheduler.Status;
        ShowAutomaticStatus(status);
        _tray?.Show("Google Photos Backup: " + TrayHeadline());
    }

    private void ShowAutomaticStatus(AutomaticStatus status)
    {
        var headline = AutomaticText.Headline(status);
        var detail = AutomaticText.Detail(status);
        var text = detail.Length == 0 ? headline : $"{headline}. {detail}";
        AutomaticStatusText.Text = text;
        ResumeButton.IsEnabled = CanResume;
        AutomaticOverviewText.Visibility = status.Enabled ? Visibility.Visible : Visibility.Collapsed;
        AutomaticOverviewText.Text = "Automatic backups: " + text;
        StartAtSignInToggle.IsEnabled = status.Enabled;
        ScheduleBox.IsEnabled = ScheduleTimePicker.IsEnabled = status.Enabled;
    }

    private void Notify(IEnumerable<Notice> notices)
    {
        foreach (var notice in notices) _tray?.Notify(notice.Title, notice.Body);
    }

    // Without a scheduler this is the CI fixture window, which must not touch this user's tray or sign-in entry.
    private void Automatic_Toggled(object sender, RoutedEventArgs args)
    {
        if (_loadingSettings || _scheduler is null) return;
        _preferences.AutomaticBackups = AutomaticToggle.IsOn;
        // Opening at sign-in is for automatic backups: it goes off with them.
        if (!_preferences.AutomaticBackups && _preferences.StartAtSignIn)
        {
            _preferences.StartAtSignIn = false;
            _loadingSettings = true;
            StartAtSignInToggle.IsOn = false;
            _loadingSettings = false;
        }
        SavePreferences();
        // A time of day picked but not confirmed is dropped.
        ShowSavedSchedule();
        ApplyAutomatic();
    }

    private void StartAtSignIn_Toggled(object sender, RoutedEventArgs args)
    {
        if (_loadingSettings || _scheduler is null) return;
        _preferences.StartAtSignIn = StartAtSignInToggle.IsOn;
        SavePreferences();
        ApplyAutomatic();
    }

    private void Conditions_Toggled(object sender, RoutedEventArgs args)
    {
        if (_loadingSettings || _scheduler is null) return;
        _preferences.PauseOnMeteredNetwork = PauseMeteredToggle.IsOn;
        _preferences.PauseOnBattery = PauseBatteryToggle.IsOn;
        _preferences.PauseOnBatterySaver = PauseSaverToggle.IsOn;
        SavePreferences();
        _scheduler?.Configure(_preferences.AutomaticBackups, _preferences.ConditionFlags);
        RefreshControls();
    }

    private void Notifications_Toggled(object sender, RoutedEventArgs args)
    {
        if (_loadingSettings || _scheduler is null) return;
        _preferences.NotifyWhenFinished = NotifyFinishedToggle.IsOn;
        _preferences.NotifyAboutProblems = NotifyProblemsToggle.IsOn;
        SavePreferences();
    }

    bool IAutomaticHost.Busy => _quitting || _installingUpdate || UpdateBlockedByWork() || DialogOpen();

    /// <summary>A question on screen is answered first: a run starting under it would refuse the answer. What's new
    /// asks nothing, and left open in a closed window it must not hold backups off.</summary>
    private bool DialogOpen() => _whatsNewDialog is null && Content?.XamlRoot is { } root
        && VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Any(popup => popup.Child is ContentDialog);

    // Looking for a folder on a share that does not answer takes long: not on the window's thread.
    async Task IAutomaticHost.PrepareAsync(CancellationToken ct)
    {
        string[] folders = [.. _folders];
        _missingFolders = await Task.Run(() => folders.Where(folder => !Directory.Exists(folder)).ToList())
            .WaitAsync(ct);
    }

    async Task<IReadOnlyList<AccountResult>?> IAutomaticHost.RunAsync(AutomaticTrigger trigger,
        IReadOnlyCollection<string> skippedAccounts, CancellationToken ct)
    {
        if (_store is null || _accounts is null || _folders.Count == 0) return null;
        // Picks up a folder that has come back.
        WatchFolders();
        var plan = AutomaticPlan.Make(_accounts, [.. _folders], IsDeviceImport, skippedAccounts, _missingFolders);
        if (plan.FoldersLeftOut > 0)
        {
            ShowNotice(AutomaticNotices.FolderLeftOutMessage, InfoBarSeverity.Warning, navigate: false);
            if (_notices.FolderUnavailable(_preferences.NotifyAboutProblems) is { } notice) Notify([notice]);
        }
        else _notices.FoldersAvailable();
        _leftSomethingOut = plan.FoldersLeftOut + plan.AccountsLeftOut > 0;
        if (plan.Turns.Count == 0) return null;
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(ct);
        try { return await RunBackupAsync(plan.Turns, cancellation, automatic: true); }
        catch (Exception)
        {
            ShowRunFailed(navigate: false);
            throw;
        }
    }

    bool IAutomaticHost.HasAccount(IReadOnlyCollection<string> skippedAccounts) =>
        _accounts is not null && AutomaticPlan.HasAccount(_accounts, [.. _folders], IsDeviceImport, skippedAccounts);

    void IAutomaticHost.HoldRun() => HoldBackup();

    void IAutomaticHost.ReleaseRun() => ResumeBackup();

    /// <summary>The CI window check: the settings render, the icon reaches the taskbar, Windows takes the power and
    /// window registrations, and the sign-in entry and the scheduled task can be written and removed (under names of
    /// their own).</summary>
    public async Task<AutomaticSmoke> ValidateAutomaticSmokeAsync(string? screenshotDirectory)
    {
        const string fixtureName = "GooglePhotosBackupSmoke";
        var original = Navigation.SelectedItem;
        var tray = new TrayIcon(WindowHandle, IconPath);
        SubclassProc procedure = (window, message, wParam, lParam, id, data) => DefSubclassProc(window, message, wParam, lParam);
        var hooked = SetWindowSubclass(WindowHandle, procedure, 2, 0);
        try
        {
            using var conditions = new SystemConditions(WindowHandle, () => { });
            var summary = ConditionsEvaluator.Summary(SystemConditions.Network(), SystemConditions.Power());
            var roundTrip = StartupRegistration.Apply(true, fixtureName) && StartupRegistration.IsRegistered(fixtureName)
                && StartupRegistration.Apply(false, fixtureName) && !StartupRegistration.IsRegistered(fixtureName);

            var taskRoundTrip = await CheckScheduledTaskAsync();

            Navigation.RequestedTheme = ElementTheme.Light;
            Navigation.Background = new SolidColorBrush(Microsoft.UI.Colors.White);
            Navigation.SelectedItem = Navigation.MenuItems.OfType<NavigationViewItem>()
                .First(item => string.Equals(item.Tag?.ToString(), "settings", StringComparison.Ordinal));
            _loadingSettings = true;
            AutomaticToggle.IsOn = true;
            PauseMeteredToggle.IsOn = PauseSaverToggle.IsOn = true;
            NotifyFinishedToggle.IsOn = NotifyProblemsToggle.IsOn = true;
            ScheduleBox.SelectedIndex = (int)BackupEvery.Daily;
            ScheduleTimePicker.SelectedTime = TimeSpan.FromHours(22);
            _loadingSettings = false;
            ScheduleTimePicker.Visibility = Visibility.Visible;
            ScheduleNote.Text = AutomaticText.WhenNote(new BackupSchedule(BackupEvery.Daily), false, false);
            ShowAutomaticStatus(new AutomaticStatus(true, false, false, WaitReason.MeteredNetwork, null, false));
            ConditionsSummaryText.Text = "Right now: Wi-Fi (metered), on power";
            await Task.Delay(300);
            AutomaticSection.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false, VerticalAlignmentRatio = 0 });
            await Task.Delay(300);
            Navigation.UpdateLayout();
            if (screenshotDirectory is not null)
                await SaveScreenshotAsync(Path.Combine(screenshotDirectory, "ui-smoke-automatic.png"));
            // A runner's shell can still be starting.
            for (var attempt = 0; attempt < 20 && !tray.Added; attempt++)
            {
                await Task.Delay(500);
                tray.Add();
            }
            var session = System.Diagnostics.Process.GetCurrentProcess().SessionId;
            var explorer = System.Diagnostics.Process.GetProcessesByName("explorer").Count(process => process.SessionId == session);
            var rendered = AutomaticToggle.ActualHeight > 0 && StartAtSignInToggle.ActualHeight > 0
                && PauseMeteredToggle.ActualHeight > 0 && NotifyProblemsToggle.ActualHeight > 0
                && AutomaticStatusText.ActualHeight > 0 && ScheduleBox.ActualHeight > 0
                && ScheduleTimePicker.ActualHeight > 0 && ScheduleNote.ActualHeight > 0;
            return new AutomaticSmoke(rendered, FindWindow("Shell_TrayWnd", null) != 0, tray.Added,
                $"{tray.Diagnostics}, session {session}, explorer in it {explorer}", hooked && conditions.Registered, roundTrip,
                taskRoundTrip, summary);
        }
        finally
        {
            tray.Dispose();
            RemoveWindowSubclass(WindowHandle, procedure, 2);
            Navigation.SelectedItem = original;
        }
    }

    /// <summary>Windows takes both kinds of trigger, replaces one with the other, and removes the task.</summary>
    private static async Task<bool> CheckScheduledTaskAsync()
    {
        var name = ScheduledTask.NameFor("smoke " + Guid.NewGuid().ToString("N"));
        using var user = WindowsIdentity.GetCurrent();
        var now = DateTimeOffset.UtcNow;
        // Twelve hours off, so that neither fires while it exists.
        var daily = new BackupSchedule(BackupEvery.Daily,
            (int)TimeZoneInfo.ConvertTime(now.AddHours(12), TimeZoneInfo.Local).TimeOfDay.TotalMinutes);
        var passed = true;
        foreach (var schedule in new[] { daily, new BackupSchedule(BackupEvery.TwelveHours) })
        {
            var xml = ScheduledTask.Xml(schedule, now.AddHours(12), now, TimeZoneInfo.Local, Environment.ProcessPath!,
                user.User!.Value);
            passed &= await ScheduledTaskRegistration.RegisterAsync(name, xml!)
                && await ScheduledTaskRegistration.ExistsAsync(name);
        }
        await ScheduledTaskRegistration.RemoveAsync(name);
        return passed && !await ScheduledTaskRegistration.ExistsAsync(name);
    }
}
