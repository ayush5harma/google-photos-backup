using System.Collections.ObjectModel;
using GooglePhotosBackup.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Foundation;
using Windows.Graphics;
using Windows.Graphics.Imaging;
using Windows.Storage;
using Windows.Storage.Pickers;
using Windows.Storage.Streams;

namespace GooglePhotosBackup.App;

public sealed partial class MainWindow : Window
{
    private readonly ObservableCollection<string> _folders = [];
    private readonly ObservableCollection<string> _activity = [];
    private readonly ObservableCollection<DeviceDescriptor> _devices = [];
    private readonly ObservableCollection<DeviceMediaItem> _deviceMedia = [];
    private readonly AndroidAdbMediaSource _adbMedia = new();
    private readonly WindowsPortableMediaSource _portableMedia = new();
    private readonly LocalStore? _store;
    private readonly List<RunRecord> _history = [];
    private AppPreferences _preferences = new();
    private SignInWindow? _signInWindow;
    private CancellationTokenSource? _runCancellation;
    private bool _connecting;
    private bool _paused;
    private bool _loadingSettings;
    private bool _hasRunAttempt;
    private int _runGeneration;

    public MainWindow(bool smokeTest = false, bool deviceSmokeTest = false)
    {
        InitializeComponent();
        AppWindow.Resize(new SizeInt32(1080, 760));
        Navigation.ActualThemeChanged += (_, _) => UpdateWindowIcon();
        Navigation.Loaded += (_, _) => UpdateWindowIcon();
        UpdateWindowIcon();
        FoldersList.ItemsSource = _folders;
        ActivityList.ItemsSource = _activity;
        DevicesList.ItemsSource = _devices;
        DeviceMediaList.ItemsSource = _deviceMedia;
        Navigation.SelectedItem = Navigation.MenuItems[0];
        ThreadsBox.Minimum = 1;
        ThreadsBox.Maximum = UploadParallelism.MaximumThreads;
        BatchSizeBox.Minimum = BackupOptions.MinimumChosenBatchSize;
        BatchSizeBox.Maximum = BackupOptions.MaximumBatchSize;
        ParallelUploadsNote.Text = $"Automatically, a backup starts with {UploadParallelism.Initial} uploads at once and adds more "
            + $"while that is faster, up to {UploadParallelism.MaximumThreads}; when Google asks it to slow down, it uses fewer "
            + "for the rest of the backup. Otherwise every batch uses exactly the number you choose. Larger batches keep more "
            + "uploads busy; each batch is one request to the uploader.";
        ShowUploadSettings(_preferences);
        InitializeUpdates();

        if (smokeTest)
        {
            // 2026-12-27: asks nothing; only records whether activation would have started a check.
            Activated += (_, args) => ActivationCountedAsOpening |= OpenedByPerson(args);
            // 2026-10-15: CI fixtures construct the actual window without touching user state or network.
            // 2026-10-15: RenderTargetBitmap omits Mica; an opaque fixture brush preserves readable navigation in CI PNGs.
            Navigation.Background = new SolidColorBrush(Navigation.ActualTheme == ElementTheme.Dark
                ? Microsoft.UI.Colors.Black : Microsoft.UI.Colors.White);
            _folders.Add(@"C:\Sample Photos\Family");
            _folders.Add(@"C:\Sample Photos\Travel");
            ShowAccounts(
            [
                new AccountView("sample@example.invalid", "sample@example.invalid", "Connected to Google Photos", true, true),
                new AccountView("second@example.invalid", "second@example.invalid", "Signed in", true, false)
            ], AccountsChoice.All, showsChoice: true, enabled: true);
            AccountText.Text = "sample@example.invalid" + Environment.NewLine + "second@example.invalid";
            OverviewSignInButton.Visibility = Visibility.Collapsed;
            StatusText.Text = "Backing up to 2 accounts";
            RunProgress.Value = 42;
            ProgressText.Text = "84 of 200 uploads across accounts · 0 failed";
            ShowAccountLines(
            [
                "sample@example.invalid · Uploading · 52 of 100 files · 0 failed · 12.3 MB/s, about 14 min left · 8 at a time, finding the fastest",
                "second@example.invalid · Uploading · 32 of 100 files · 0 failed · 6.1 MB/s, about 31 min left · 4 at a time"
            ]);
            SelectionSummary.Text = "2 folders selected";
            _activity.Add("Today · sample@example.invalid · 48 uploaded · 2 already in Google Photos · 0 failed");
            StartButton.IsEnabled = false;
            PauseButton.IsEnabled = true;
            CancelButton.IsEnabled = true;
            if (deviceSmokeTest) SeedDeviceSmokeFixture();
            return;
        }

        _store = new LocalStore();
        _preferences = _store.LoadPreferences();
        _accounts = _store.OpenAccounts();
        foreach (var folder in _preferences.Folders.Distinct(StringComparer.OrdinalIgnoreCase)) _folders.Add(folder);
        // Left by a version that cleared the copies and kept the folder chosen.
        ForgetClearedImports();
        _history.AddRange(_store.LoadHistory());
        RefreshHistory();
        ShowBackupSettings();
        Closed += (_, _) => { CloseReplicate(); _runGeneration++; _runCancellation?.Cancel(); _icloudRunCancellation?.Cancel(); ClearICloudPendingSignIn(); _signInWindow?.Close(); CloseAutomatic(); };
        InitializeICloud();
        InitializeReplicate();
        InitializeAutomatic();
        InitializeUpdateChecks();
        RefreshControls();
        if (_preferences.LoadFailed)
        {
            SettingsBar.Message = "Settings could not be read, so nothing you change is kept, and opening at sign-in and "
                + "the scheduled task stay as they were. Quit Photos Backup and open it again. If this returns, repair "
                + $"{_store.SettingsFile}, or start with new settings; the old file is kept.";
            SettingsBar.IsOpen = true;
        }
        if (_accounts.LoadNotice is { } notice) ShowNotice(notice, InfoBarSeverity.Warning);
    }

    private void ShowBackupSettings()
    {
        _loadingSettings = true;
        QualityBox.SelectedIndex = _preferences.Quality switch { "saver" => 1, "quota" => 2, _ => 0 };
        MirrorFoldersToggle.IsOn = _preferences.MirrorFolders;
        _loadingSettings = false;
        ShowUploadSettings(_preferences);
    }

    /// <summary>Only ever pressed by a person: it gives up the settings that could not be read.</summary>
    private void NewSettings_Click(object sender, RoutedEventArgs args)
    {
        if (_store is null || !_preferences.LoadFailed) return;
        if (AccountsLocked || _stagingDeviceMedia)
        {
            SettingsBar.Message = "Wait for what is running to finish, then press Start With New Settings again.";
            return;
        }
        if (_store.StartOverPreferences(DateTimeOffset.Now) is not { } started)
        {
            SettingsBar.Message = "The old settings file could not be moved, so nothing was changed. Close whatever is "
                + $"using {_store.SettingsFile}, then press Start With New Settings again.";
            return;
        }
        // The iCloud session is the one connected now, whatever the old file said.
        started.Preferences.ICloudAccount = _preferences.ICloudAccount;
        _preferences = started.Preferences;
        _folders.Clear();
        ShowBackupSettings();
        ShowAutomaticSettings();
        ShowUpdateSwitch();
        _scheduler?.RestoreSchedule(_preferences.Schedule, null, null);
        DiscardReplicatePlan();
        // Written before anything outside the app is made to follow them.
        SavePreferences();
        ApplyAutomatic();
        SettingsBar.Severity = InfoBarSeverity.Informational;
        SettingsBar.Message = (started.KeptAs is { } kept ? $"New settings. The old file was kept as {kept}." : "New settings.")
            + (started.KeptCopies is { } copies ? $" Device media that was waiting is in {copies}." : "");
        NewSettingsButton.Visibility = Visibility.Collapsed;
        SettingsBar.IsClosable = true;
    }

    private void UpdateWindowIcon()
    {
        var iconName = Navigation.ActualTheme == ElementTheme.Dark ? "app-icon-dark.ico" : "app-icon.ico";
        var iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", iconName);
        if (!File.Exists(iconPath)) iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "app-icon.ico");
        if (File.Exists(iconPath)) AppWindow.SetIcon(iconPath);
    }

    private void Navigation_SelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if (args.SelectedItemContainer is not NavigationViewItem item) return;
        var tag = item.Tag?.ToString();
        if (tag != "icloud") ClearICloudPendingSignIn();
        OverviewPage.Visibility = tag == "overview" ? Visibility.Visible : Visibility.Collapsed;
        FoldersPage.Visibility = tag == "folders" ? Visibility.Visible : Visibility.Collapsed;
        DevicesPage.Visibility = tag == "devices" ? Visibility.Visible : Visibility.Collapsed;
        ICloudPage.Visibility = tag == "icloud" ? Visibility.Visible : Visibility.Collapsed;
        ReplicatePage.Visibility = tag == "replicate" ? Visibility.Visible : Visibility.Collapsed;
        if (tag == "replicate") RefreshReplicate();
        ActivityPage.Visibility = tag == "activity" ? Visibility.Visible : Visibility.Collapsed;
        SettingsPage.Visibility = tag == "settings" ? Visibility.Visible : Visibility.Collapsed;
        Navigation.Header = item.Content;
    }

    private async void RefreshDevices_Click(object sender, RoutedEventArgs args)
    {
        try
        {
            _devices.Clear(); _deviceMedia.Clear();
            foreach (var device in await _portableMedia.GetDevicesAsync(CancellationToken.None)) _devices.Add(device);
            foreach (var device in await _adbMedia.GetDevicesAsync(CancellationToken.None)) _devices.Add(device);
            if (_devices.Count == 0) ShowDeviceNotice("No paired Android device found. Install Android Platform Tools, pair with adb, unlock the phone, then refresh.", InfoBarSeverity.Informational);
        }
        catch (Exception) { ShowDeviceNotice("The connected device could not be listed. Keep it unlocked and paired, then try again.", InfoBarSeverity.Warning); }
    }

    private async void DevicesList_SelectionChanged(object sender, SelectionChangedEventArgs args)
    {
        if (DevicesList.SelectedItem is not DeviceDescriptor device) return;
        try
        {
            _deviceMedia.Clear();
            var source = device.Kind == "Android (ADB)" ? (IDeviceMediaSource)_adbMedia : _portableMedia;
            foreach (var media in await source.GetMediaAsync(device.Id, CancellationToken.None)) _deviceMedia.Add(media);
            if (source is WindowsPortableMediaSource { LastCatalogWarning: { } warning }) ShowDeviceNotice(warning, InfoBarSeverity.Warning);
            else if (_deviceMedia.Count == 0) ShowDeviceNotice("No supported photos or videos were exposed by this device.", InfoBarSeverity.Informational);
        }
        catch (Exception) { ShowDeviceNotice("Media could not be read. Unlock the device and accept its pairing prompt, then refresh.", InfoBarSeverity.Warning); }
    }

    private async void StageDeviceMedia_Click(object sender, RoutedEventArgs args)
    {
        if (_store is null) return;
        if (_runCancellation is not null) { ShowDeviceNotice("A backup is running. Add the media when it ends.", InfoBarSeverity.Informational); return; }
        // The copy would be forgotten at the next start, and later deleted as delivered.
        if (_preferences.LoadFailed) { ShowDeviceNotice("Settings could not be read, so media cannot be added until you start with new settings or Photos Backup can read them again.", InfoBarSeverity.Warning); return; }
        var selected = DeviceMediaList.SelectedItems.Cast<DeviceMediaItem>().ToArray();
        if (selected.Length == 0) { ShowDeviceNotice("Select one or more media files first.", InfoBarSeverity.Informational); return; }
        DiscardReplicatePlan();
        try
        {
            StageDeviceMediaButton.IsEnabled = false;
            _stagingDeviceMedia = true;
            var staging = new DeviceMediaStager(Path.Combine(_store.Root, "Device staging"));
            staging.CleanupIncomplete();
            var source = DevicesList.SelectedItem is DeviceDescriptor { Kind: "Android (ADB)" } ? (IDeviceMediaSource)_adbMedia : _portableMedia;
            var files = await staging.StageAsync(source, selected, CancellationToken.None);
            foreach (var folder in files.Select(file => Path.GetDirectoryName(file.Path)!).Distinct(StringComparer.OrdinalIgnoreCase))
                if (!_folders.Contains(folder, StringComparer.OrdinalIgnoreCase)) _folders.Add(folder);
            SavePreferences(); RefreshControls();
            _scheduler?.Request(AutomaticTrigger.FolderChange);
            var destination = _accounts?.Accounts.Count > 1
                ? $" They go to {_accounts.Primary!.Email}, the primary account, only." : "";
            ShowDeviceNotice($"{files.Count} file(s) added. Start backup from Overview when ready; originals stay on the device.{destination}",
                InfoBarSeverity.Success);
        }
        catch (OperationCanceledException) { ShowDeviceNotice("Device import canceled. Incomplete copies were removed.", InfoBarSeverity.Warning); }
        catch (Exception) { ShowDeviceNotice("Media was not added. Keep the device connected and unlocked, then retry.", InfoBarSeverity.Error); }
        finally { StageDeviceMediaButton.IsEnabled = true; _stagingDeviceMedia = false; _scheduler?.Idle(); }
    }

    private void ShowDeviceNotice(string message, InfoBarSeverity severity)
    {
        DeviceNotice.Message = message; DeviceNotice.Severity = severity; DeviceNotice.IsOpen = true;
    }

    private void SeedDeviceSmokeFixture()
    {
        // Fixture data only: neither RefreshDevices_Click nor a device media source is called in this mode.
        _devices.Add(new DeviceDescriptor("fixture-pixel", "Fixture Pixel", "Android (ADB)", "Synthetic device"));
        _devices.Add(new DeviceDescriptor("fixture-camera", "Fixture camera", "Windows portable device", "Synthetic device"));
        _deviceMedia.Add(new DeviceMediaItem("fixture-pixel", "DCIM/Camera/IMG_1001.jpg", "IMG_1001.jpg", 2_400_000, "Camera"));
        _deviceMedia.Add(new DeviceMediaItem("fixture-pixel", "DCIM/Camera/VID_1002.mp4", "VID_1002.mp4", 18_700_000, "Camera"));
        DevicesList.Height = 96;
        DeviceMediaList.Height = 130;
        DeviceNotice.Message = "Synthetic fixture — no connected device was queried.";
        DeviceNotice.Severity = InfoBarSeverity.Informational;
        DeviceNotice.IsOpen = true;
    }

    private async void AddFolder_Click(object sender, RoutedEventArgs args)
    {
        if (_runCancellation is not null) return;
        try
        {
            var picker = new FolderPicker();
            picker.FileTypeFilter.Add("*");
            WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
            var folder = await picker.PickSingleFolderAsync();
            if (folder is null) return;
            var path = Path.GetFullPath(folder.Path);
            if (_folders.Any(existing => string.Equals(existing, path, StringComparison.OrdinalIgnoreCase)))
            {
                ShowNotice("That folder is already selected.", InfoBarSeverity.Informational);
                return;
            }
            _folders.Add(path);
            SavePreferences();
            RefreshControls();
            _scheduler?.Request(AutomaticTrigger.FolderChange);
        }
        catch (Exception)
        {
            ShowNotice("The folder could not be added. Check its permissions and try again.", InfoBarSeverity.Error);
        }
    }

    private void RemoveFolder_Click(object sender, RoutedEventArgs args)
    {
        if (_runCancellation is not null || FoldersList.SelectedItem is not string selected) return;
        _folders.Remove(selected);
        if (_store is not null && selected.StartsWith(_store.DeviceStagingDirectory, StringComparison.OrdinalIgnoreCase))
            new DeviceMediaStager(_store.DeviceStagingDirectory).ClearCompleted(_preferences.LoadFailed);
        SavePreferences();
        RefreshControls();
    }

    private async void SignIn_Click(object sender, RoutedEventArgs args)
    {
        if (AccountsLocked) return;
        try
        {
            var window = new SignInWindow(async token =>
            {
                using var http = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false })
                { Timeout = TimeSpan.FromSeconds(45) };
                var credential = await GoogleSignIn.ExchangeAsync(token, http, CancellationToken.None);
                await CheckAndSaveCredentialAsync(credential);
            });
            _signInWindow = window;
            window.Closed += (_, _) => { _signInWindow = null; RefreshControls(); };
            window.Activate();
            RefreshControls();
        }
        catch (Exception)
        {
            ShowNotice("Google's sign-in window could not open. Use the advanced credential option in Settings.", InfoBarSeverity.Error);
        }
    }

    private async void ConnectCredential_Click(object sender, RoutedEventArgs args)
    {
        if (AccountsLocked) return;
        var candidate = CredentialBox.Password.Trim();
        CredentialBox.Password = string.Empty;
        if (candidate.Length == 0)
        {
            ShowNotice("Paste a gpmc auth_data credential first.", InfoBarSeverity.Warning);
            return;
        }
        try { await CheckAndSaveCredentialAsync(candidate); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Security.Cryptography.CryptographicException)
        { ShowNotice("The account could not be saved on this PC. Check disk space and try again.", InfoBarSeverity.Error); }
        catch (Exception) { ShowNotice("The credential could not be checked. Verify it and your connection, then try again.", InfoBarSeverity.Error); }
    }

    private void Quality_SelectionChanged(object sender, SelectionChangedEventArgs args)
    {
        if (_loadingSettings || QualityBox.SelectedItem is not ComboBoxItem selected) return;
        _preferences.Quality = selected.Tag?.ToString() ?? "original";
        SavePreferences();
    }

    private void MirrorFolders_Toggled(object sender, RoutedEventArgs args)
    {
        if (_loadingSettings) return;
        _preferences.MirrorFolders = MirrorFoldersToggle.IsOn;
        SavePreferences();
    }

    private void ShowUploadSettings(AppPreferences preferences)
    {
        var loading = _loadingSettings;
        _loadingSettings = true;
        ThreadsAutomaticToggle.IsOn = preferences.ThreadsAutomatic;
        ThreadsBox.Value = preferences.Threads;
        BatchSizeBox.Value = preferences.BatchSize;
        ThreadsBox.IsEnabled = !preferences.ThreadsAutomatic;
        _loadingSettings = loading;
    }

    private void ThreadsAutomatic_Toggled(object sender, RoutedEventArgs args)
    {
        if (_loadingSettings) return;
        _preferences.ThreadsAutomatic = ThreadsAutomaticToggle.IsOn;
        SavePreferences();
        RefreshControls();
    }

    private void Threads_ValueChanged(NumberBox sender, NumberBoxValueChangedEventArgs args)
    {
        if (_loadingSettings) return;
        // A cleared box is NaN: keep the saved number and show it again.
        if (double.IsNaN(args.NewValue)) { ShowUploadSettings(_preferences); return; }
        _preferences.Threads = (int)Math.Clamp(Math.Round(args.NewValue), 1, UploadParallelism.MaximumThreads);
        SavePreferences();
        // Typed 2.5: show the 2 that is saved and used.
        if (args.NewValue != _preferences.Threads) ShowUploadSettings(_preferences);
    }

    private void BatchSize_ValueChanged(NumberBox sender, NumberBoxValueChangedEventArgs args)
    {
        if (_loadingSettings) return;
        if (double.IsNaN(args.NewValue)) { ShowUploadSettings(_preferences); return; }
        _preferences.BatchSize = (int)Math.Clamp(Math.Round(args.NewValue), BackupOptions.MinimumChosenBatchSize, BackupOptions.MaximumBatchSize);
        SavePreferences();
        if (args.NewValue != _preferences.BatchSize) ShowUploadSettings(_preferences);
    }

    /// <summary>A delivered import's copies are deleted, so its folder stops being one of the chosen ones.</summary>
    private void ForgetClearedImports()
    {
        if (_store is null) return;
        var gone = new DeviceMediaStager(_store.DeviceStagingDirectory).Gone(_folders);
        if (gone.Count == 0) return;
        foreach (var folder in gone) _folders.Remove(folder);
        SavePreferences();
    }

    private void SavePreferences()
    {
        if (_store is null) return;
        _preferences.Folders = [.. _folders];
        WatchFolders();
        try { _store.SavePreferences(_preferences); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        { ShowNotice("Settings could not be saved. Check disk space and try again.", InfoBarSeverity.Error); }
    }

    private void RefreshHistory()
    {
        _activity.Clear();
        foreach (var record in _history.Take(LocalStore.HistoryLimit))
        {
            // Lines from before there were several accounts name none.
            var account = _accounts?.Title(record.Account) is { } email ? email + " · " : "";
            if (record.Note is { } note)
            {
                _activity.Add($"{record.Started:g} · {note}");
                continue;
            }
            var outcome = record.Error is { } error ? "could not finish: " + error
                : $"{record.Uploaded} uploaded · {record.Existing} already backed up · {record.Failed} failed{(record.Canceled ? " · canceled" : "")}";
            _activity.Add($"{record.Started:g} · {account}{outcome}");
        }
        if (_activity.Count == 0) _activity.Add("No backup runs yet.");
    }

    /// <summary>A pause from the tray with no run going holds automatic backups, and the window can lift it too.
    /// </summary>
    private bool CanResume => _runCancellation is not null ? _paused : _scheduler?.Status.UserPaused == true;

    private void RefreshControls()
    {
        var busy = _runCancellation is not null || _icloudRunCancellation is not null;
        var connected = _accounts?.Accounts.Count > 0;
        var noneIncluded = connected && _accounts!.Included.Count == 0;
        RefreshAccounts();
        // With no account included, a run still takes waiting device imports to the primary.
        StartButton.IsEnabled = (_automaticRun && _paused) || (connected && _folders.Count > 0 && !busy && !_connecting
            && _signInWindow is null && !ReplicateRunning && (!noneIncluded || _folders.Any(IsDeviceImport)));
        PauseButton.IsEnabled = _runCancellation is not null && !_paused;
        ResumeButton.IsEnabled = CanResume;
        CancelButton.IsEnabled = _runCancellation is not null;
        AddFolderButton.IsEnabled = !busy;
        RemoveFolderButton.IsEnabled = !busy;
        QualityBox.IsEnabled = !busy;
        MirrorFoldersToggle.IsEnabled = !busy;
        ThreadsAutomaticToggle.IsEnabled = !busy;
        ThreadsBox.IsEnabled = !busy && !_preferences.ThreadsAutomatic;
        BatchSizeBox.IsEnabled = !busy;
        SelectionSummary.Text = _folders.Count == 1 ? "1 folder selected" : $"{_folders.Count} folders selected";
        if (!busy && noneIncluded && !_folders.Any(IsDeviceImport))
            StatusText.Text = "No Google account is included in backups. Choose one in Settings.";
        else if (!busy && !_hasRunAttempt && _history.Count == 0)
            StatusText.Text = !connected ? "Connect a Google Photos account to get started."
                : _folders.Count == 0 ? "Choose a folder to get started." : "Ready to back up";
        RefreshICloudControls();
        RefreshReplicate();
        ShowAutomatic();
    }

    /// <summary>One request, one bridge process: a credential check needs nothing kept.</summary>
    private static IBridgeClient CreateBridge()
    {
        var (python, script) = BridgeRuntime();
        return new BridgeProcessClient(python, script);
    }

    private static BridgeSessionClient CreateSessionBridge()
    {
        var (python, script) = BridgeRuntime();
        return new BridgeSessionClient(python, script);
    }

    private static (string Python, string Script) BridgePaths() =>
        (Path.Combine(AppContext.BaseDirectory, "runtime", "python", "python.exe"),
            Path.Combine(AppContext.BaseDirectory, "runtime", "bridge", "gpmc_bridge.py"));

    private static (string Python, string Script) BridgeRuntime()
    {
        var (python, script) = BridgePaths();
        if (!File.Exists(python) || !File.Exists(script))
            throw new InvalidOperationException("The bundled uploader is missing. Reinstall Google Photos Backup.");
        return (python, script);
    }

    /// <param name="navigate">False for what an automatic run says: it must not move someone off the page they are
    /// on.</param>
    private void ShowNotice(string message, InfoBarSeverity severity, bool navigate = true)
    {
        NoticeBar.Message = message;
        NoticeBar.Severity = severity;
        NoticeBar.IsOpen = true;
        if (navigate) Navigation.SelectedItem = Navigation.MenuItems[0];
    }

    /// <param name="element">What to draw, the window's content by default; a dialog is not part of that.</param>
    public async Task SaveScreenshotAsync(string path, UIElement? element = null)
    {
        var bitmap = new RenderTargetBitmap();
        await bitmap.RenderAsync(element ?? (UIElement)Content);
        if (bitmap.PixelWidth == 0 || bitmap.PixelHeight == 0)
            throw new InvalidOperationException("The window did not render.");
        var buffer = await bitmap.GetPixelsAsync();
        var pixels = new byte[(int)buffer.Length];
        using (var reader = DataReader.FromBuffer(buffer)) reader.ReadBytes(pixels);
        var fullPath = Path.GetFullPath(path);
        Directory.CreateDirectory(Path.GetDirectoryName(fullPath)!);
        File.WriteAllBytes(fullPath, []);
        var file = await StorageFile.GetFileFromPathAsync(fullPath);
        using var stream = await file.OpenAsync(FileAccessMode.ReadWrite);
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
        encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied,
            (uint)bitmap.PixelWidth, (uint)bitmap.PixelHeight, 96, 96, pixels);
        await encoder.FlushAsync();
    }

    public async Task<(string LightIconSource, string DarkIconSource)> SaveThemeScreenshotsAsync(string lightPath)
    {
        var fullPath = Path.GetFullPath(lightPath);
        var darkPath = Path.Combine(Path.GetDirectoryName(fullPath)!,
            Path.GetFileNameWithoutExtension(fullPath) + "-dark" + Path.GetExtension(fullPath));
        var light = await CaptureThemeAsync(ElementTheme.Light, "app-icon.png", fullPath);
        var dark = await CaptureThemeAsync(ElementTheme.Dark, "app-icon-dark.png", darkPath);
        return (light, dark);
    }

    public async Task<(string LightIconSource, string DarkIconSource)> SaveDeviceThemeScreenshotsAsync(string lightPath)
    {
        var deviceItem = Navigation.MenuItems.OfType<NavigationViewItem>()
            .First(item => string.Equals(item.Tag?.ToString(), "devices", StringComparison.Ordinal));
        Navigation.SelectedItem = deviceItem;
        await Task.Delay(100);
        Navigation.UpdateLayout();
        if (DevicesPage.Visibility != Visibility.Visible || _devices.Count == 0 || _deviceMedia.Count == 0)
            throw new InvalidOperationException("The synthetic connected-device fixture did not render.");
        return await SaveThemeScreenshotsAsync(lightPath);
    }

    public async Task<(bool Collapsed, bool Reopened)> ValidateNavigationPaneAsync(string? collapsedScreenshotPath)
    {
        var items = Navigation.MenuItems.Cast<NavigationViewItem>().ToArray();
        if (items.Any(item => item.Icon is not SymbolIcon ||
            ToolTipService.GetToolTip(item)?.ToString() != item.Content?.ToString() ||
            AutomationProperties.GetName(item) != item.Content?.ToString()))
            throw new InvalidOperationException("Navigation items need icons, tooltips, and accessible names.");

        Navigation.IsPaneOpen = false;
        await Task.Delay(500);
        Navigation.UpdateLayout();
        var collapsed = !Navigation.IsPaneOpen &&
            items.All(item => item.Icon is SymbolIcon icon && icon.IsLoaded && icon.ActualWidth > 0 &&
                !IsNavigationLabelVisible(item, Navigation.CompactPaneLength));
        if (!collapsed) throw new InvalidOperationException("The compact navigation rail still shows a label or has no rendered icon.");
        if (collapsedScreenshotPath is not null) await SaveScreenshotAsync(collapsedScreenshotPath);

        Navigation.IsPaneOpen = true;
        await Task.Delay(500);
        Navigation.UpdateLayout();
        var reopened = Navigation.IsPaneOpen && items.All(item => IsNavigationLabelVisible(item, item.ActualWidth));
        if (!reopened) throw new InvalidOperationException("Navigation labels did not reappear after opening the pane.");
        return (collapsed, reopened);
    }

    private static bool IsNavigationLabelVisible(NavigationViewItem item, double visibleWidth)
    {
        var label = FindLabel(item, item.Content?.ToString());
        if (label is null || label.ActualWidth <= 0 || label.ActualHeight <= 0) return false;
        var bounds = label.TransformToVisual(item).TransformBounds(new Rect(0, 0, label.ActualWidth, label.ActualHeight));
        if (bounds.Right <= 0 || bounds.Left >= visibleWidth || bounds.Bottom <= 0 || bounds.Top >= item.ActualHeight)
            return false;
        for (DependencyObject? current = label; current is not null && current != item; current = VisualTreeHelper.GetParent(current))
        {
            if (current is UIElement { Visibility: Visibility.Collapsed } ||
                current is UIElement { Opacity: <= 0.01 } ||
                current is FrameworkElement element && (element.ActualWidth <= 0 || element.ActualHeight <= 0))
                return false;
        }
        return true;
    }

    private static TextBlock? FindLabel(DependencyObject root, string? text)
    {
        if (root is TextBlock label && label.Text == text) return label;
        for (var index = 0; index < VisualTreeHelper.GetChildrenCount(root); index++)
        {
            var found = FindLabel(VisualTreeHelper.GetChild(root, index), text);
            if (found is not null) return found;
        }
        return null;
    }

    private async Task<string> CaptureThemeAsync(ElementTheme theme, string expectedAsset, string path)
    {
        Navigation.RequestedTheme = theme;
        Navigation.Background = new SolidColorBrush(theme == ElementTheme.Dark
            ? Microsoft.UI.Colors.Black : Microsoft.UI.Colors.White);
        var expectedSource = "/Assets/" + expectedAsset;
        for (var attempt = 0; attempt < 60; attempt++)
        {
            if (Navigation.ActualTheme == theme
                && AppMarkImageView.Source is BitmapImage image
                && image.UriSource?.AbsoluteUri.EndsWith(expectedSource, StringComparison.OrdinalIgnoreCase) == true
                && image.PixelWidth > 0)
            {
                await SaveScreenshotAsync(path);
                return image.UriSource.AbsoluteUri;
            }
            await Task.Delay(50);
        }
        throw new InvalidOperationException($"The {theme} theme did not load {expectedAsset}.");
    }

    public Task WhenLoadedAsync()
    {
        if (Navigation.IsLoaded) return Task.CompletedTask;
        var ready = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        RoutedEventHandler? handler = null;
        handler = (_, _) =>
        {
            Navigation.Loaded -= handler;
            ready.TrySetResult();
        };
        Navigation.Loaded += handler;
        return ready.Task;
    }
}
