using System.Text;
using System.Text.Json;
using GooglePhotosBackup.Core;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace GooglePhotosBackup.App;

public partial class App : Application
{
    private Window? _window;
    private SingleInstance? _instance;

    public App()
    {
        InitializeComponent();
    }

    protected override async void OnLaunched(LaunchActivatedEventArgs args)
    {
        var arguments = Environment.GetCommandLineArgs();
        var smokeIndex = Array.IndexOf(arguments, "--smoke-test");
        if (smokeIndex >= 0)
        {
            var deviceSmokeTest = Array.IndexOf(arguments, "--device-smoke") >= 0;
            var reportPath = smokeIndex + 1 < arguments.Length && !arguments[smokeIndex + 1].StartsWith("--", StringComparison.Ordinal)
                ? arguments[smokeIndex + 1] : null;
            var stage = "construct-window";
            try
            {
                // 2026-10-15: The CI launch check constructs real XAML without reading credentials or reaching Google.
                var window = new MainWindow(smokeTest: true, deviceSmokeTest: deviceSmokeTest);
                _window = window;
                window.Activate();
                stage = "load-window";
                await window.WhenLoadedAsync();
                await Task.Delay(100);
                stage = "icloud-page";
                var icloudPageRendered = window.ValidateICloudSmokePage();
                if (!icloudPageRendered) throw new InvalidOperationException("The iCloud page did not render its sign-in controls.");
                stage = "dpapi-roundtrip";
                var encryptedCredentialRoundTrip = CheckCredentialMigration();
                if (!encryptedCredentialRoundTrip) throw new InvalidOperationException("DPAPI fixture roundtrip failed.");
                var screenshotIndex = Array.IndexOf(arguments, "--screenshot");
                string? lightIconSource = null;
                string? darkIconSource = null;
                var devicePageRendered = false;
                if (screenshotIndex >= 0 && screenshotIndex + 1 < arguments.Length)
                {
                    stage = "capture-theme-screenshots";
                    (lightIconSource, darkIconSource) = deviceSmokeTest
                        ? await window.SaveDeviceThemeScreenshotsAsync(arguments[screenshotIndex + 1])
                        : await window.SaveThemeScreenshotsAsync(arguments[screenshotIndex + 1]);
                    devicePageRendered = deviceSmokeTest;
                }
                stage = "navigation-collapse-reopen";
                var collapsedScreenshot = screenshotIndex >= 0 && screenshotIndex + 1 < arguments.Length
                    ? Path.Combine(Path.GetDirectoryName(Path.GetFullPath(arguments[screenshotIndex + 1]))!, "ui-smoke-collapsed.png")
                    : null;
                var (navigationCollapsed, navigationReopened) = await window.ValidateNavigationPaneAsync(collapsedScreenshot);
                stage = "accounts-page";
                var accountsPageRendered = await window.ValidateAccountsSmokePageAsync(screenshotIndex >= 0
                    && screenshotIndex + 1 < arguments.Length
                    ? Path.GetDirectoryName(Path.GetFullPath(arguments[screenshotIndex + 1])) : null);
                stage = "replicate-page";
                var replicatePageRendered = await window.ValidateReplicateSmokePageAsync(screenshotIndex >= 0
                    && screenshotIndex + 1 < arguments.Length
                    ? Path.GetDirectoryName(Path.GetFullPath(arguments[screenshotIndex + 1])) : null);
                stage = "update-offer";
                var updateOfferRendered = await window.ValidateUpdateSmokeAsync(screenshotIndex >= 0
                    && screenshotIndex + 1 < arguments.Length
                    ? Path.GetDirectoryName(Path.GetFullPath(arguments[screenshotIndex + 1])) : null);
                stage = "automatic-backups";
                var automatic = await window.ValidateAutomaticSmokeAsync(screenshotIndex >= 0
                    && screenshotIndex + 1 < arguments.Length
                    ? Path.GetDirectoryName(Path.GetFullPath(arguments[screenshotIndex + 1])) : null);
                stage = "replicate-stop-signal";
                var stopSignalDelivered = await MainWindow.ValidateStopSignalSmokeAsync();
                if (reportPath is not null)
                {
                    Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(reportPath))!);
                    File.WriteAllText(reportPath, JsonSerializer.Serialize(new
                    {
                        status = "ok", encryptedCredentialRoundTrip, icloudPageRendered, devicePageRendered, accountsPageRendered,
                        replicatePageRendered, stopSignalDelivered, updateOfferRendered, automatic,
                        activationCountedAsOpening = window.ActivationCountedAsOpening,
                        lightIconSource, darkIconSource,
                        navigationCollapsed, navigationReopened, collapsedScreenshot, versionText = window.ShownVersionText
                    }));
                }
                Environment.Exit(0);
            }
            catch (Exception error)
            {
                // 2026-10-15: This path uses fixture data only; CI can report XAML failure details without user credentials.
                if (reportPath is not null)
                {
                    try
                    {
                        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(reportPath))!);
                        File.WriteAllText(reportPath, JsonSerializer.Serialize(new
                        {
                            status = "failed", stage, errorType = error.GetType().Name,
                            hResult = $"0x{error.HResult:X8}", message = error.Message,
                            innerType = error.InnerException?.GetType().Name,
                            innerMessage = error.InnerException?.Message,
                            stack = error.ToString()[..Math.Min(error.ToString().Length, 8000)]
                        }));
                    }
                    catch (Exception) { }
                }
                Environment.Exit(1);
            }
            return;
        }

        // What the uninstaller runs, so that an app sitting in the notification area lets its files go.
        var quit = arguments.Contains("--quit", StringComparer.OrdinalIgnoreCase);
        var background = StartupCommand.IsBackground(arguments);
        // Neither the sign-in entry nor the scheduled task may open the app in the middle of an update.
        if (background && Mutex.TryOpenExisting(StartupCommand.SetupMutex, out var setup))
        {
            setup.Dispose();
            Environment.Exit(0);
        }
        var launch = Launch.Window;
        try
        {
            var store = new LocalStore();
            _instance = new SingleInstance(store.Root);
            if (!_instance.TryAcquire())
            {
                // Quitting can take the 10 s an automatic run is given to stop and then Replicate's 15 s; an
                // uninstaller that went on sooner would delete files under a running app.
                if (quit) Environment.Exit(_instance.QuitOther(TimeSpan.FromSeconds(60)) ? 0 : 1);
                // A second start brings up the first; at sign-in there is nothing to bring up.
                if (!background) _instance.SignalShow();
                Environment.Exit(0);
            }
            // Nothing is running to quit. And with automatic backups off a hidden start would have nothing to do and
            // no icon to reach it by.
            launch = StartupCommand.LaunchFor(background, store.LoadPreferences());
            if (quit || launch == Launch.Exit) Environment.Exit(0);
        }
        catch (IOException) { Environment.Exit(1); return; }
        catch (UnauthorizedAccessException) { Environment.Exit(1); return; }
        var main = new MainWindow();
        _window = main;
        var dispatcher = DispatcherQueue.GetForCurrentThread();
        _instance.Listen(() => dispatcher.TryEnqueue(main.ShowFromBackground), () => dispatcher.TryEnqueue(main.Quit));
        // Started at sign-in, the window stays closed until it is asked for.
        if (launch == Launch.Window) main.Activate();
    }

    /// <summary>The upgrade from one account, with the real DPAPI and a fixture credential in a folder of its own:
    /// the old credential.bin ends up as the account's protected file and no file holds it in the clear.</summary>
    private static bool CheckCredentialMigration()
    {
        const string fixture = "Email=sample%40example.invalid&Token=fixture-only-credential";
        var root = Path.Combine(Path.GetTempPath(), "GooglePhotosBackupSmoke-" + Guid.NewGuid().ToString("N"));
        try
        {
            Directory.CreateDirectory(root);
            var legacy = Path.Combine(root, "credential.bin");
            File.WriteAllBytes(legacy, new DpapiProtector().Protect(Encoding.UTF8.GetBytes(fixture)));
            var store = new LocalStore(root);
            var migrated = store.OpenAccounts().Credential("sample@example.invalid") == fixture;
            return migrated && !File.Exists(legacy)
                && store.OpenAccounts().Credential("sample@example.invalid") == fixture
                && Directory.GetFiles(root).All(file =>
                    !Encoding.Latin1.GetString(File.ReadAllBytes(file)).Contains("fixture-only", StringComparison.Ordinal));
        }
        finally
        {
            if (Directory.Exists(root)) Directory.Delete(root, recursive: true);
        }
    }
}
