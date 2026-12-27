using System.Text;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

public sealed class PreferencesFileTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "PreferencesFileTests-" + Guid.NewGuid().ToString("N"));
    private string Settings => Path.Combine(_root, "settings.json");

    public void Dispose()
    {
        if (Directory.Exists(_root)) Directory.Delete(_root, recursive: true);
    }

    private static void RecordACheck(AppPreferences preferences) => UpdateOffer.Record(preferences,
        new UpdateCheckFailed("offline"), new DateTimeOffset(2026, 12, 27, 12, 0, 0, TimeSpan.Zero), automatic: true);

    /// <summary>A load that fails answers with defaults; nothing the app does unasked may write those back.</summary>
    [Theory]
    [InlineData("{ not json")]
    [InlineData("")]
    [InlineData("""{"Folders":["a"],"Threads":"many"}""")]
    public void AnUnreadableSettingsFileIsLeftAloneByAnAutomaticCheck(string contents)
    {
        Directory.CreateDirectory(_root);
        File.WriteAllText(Settings, contents);
        var before = File.ReadAllBytes(Settings);
        var file = new PreferencesFile(Settings);

        var preferences = file.Load();
        RecordACheck(preferences);
        file.SaveUpdateState(preferences);

        Assert.Equal(before, File.ReadAllBytes(Settings));
    }

    private static bool CheckIsDue(AppPreferences preferences) => UpdateSchedule.IsDue(preferences.ChecksAutomatically,
        preferences.LastUpdateCheck, preferences.LastUpdateCheckFailed, false,
        new DateTimeOffset(2026, 12, 27, 12, 0, 0, TimeSpan.Zero));

    /// <summary>The file may say the switch is off, so the default of on is not acted on.</summary>
    [Fact]
    public void WithAnUnreadableSettingsFileNoAutomaticCheckIsMade()
    {
        Directory.CreateDirectory(_root);
        File.WriteAllText(Settings, "{ not json");
        var file = new PreferencesFile(Settings);

        var preferences = file.Load();

        Assert.False(CheckIsDue(preferences));
        // Nor later in the same run, after another setting has been changed and written.
        file.Save(preferences);
        Assert.False(CheckIsDue(preferences));
    }

    [Theory]
    [InlineData(null, true)]
    [InlineData("""{"Folders":["a"]}""", true)]
    [InlineData("""{"CheckForUpdatesAutomatically":false}""", false)]
    public void OtherwiseTheSwitchDecides(string? contents, bool due)
    {
        if (contents is not null)
        {
            Directory.CreateDirectory(_root);
            File.WriteAllText(Settings, contents);
        }

        Assert.Equal(due, CheckIsDue(new PreferencesFile(Settings).Load()));
    }

    [Fact]
    public void WithNoSettingsFileYetTheCheckIsRecorded()
    {
        var file = new PreferencesFile(Settings);

        var preferences = file.Load();
        RecordACheck(preferences);
        file.SaveUpdateState(preferences);

        Assert.True(new PreferencesFile(Settings).Load().LastUpdateCheckFailed);
    }

    [Fact]
    public void AReadableSettingsFileKeepsWhatItHeldAndGainsTheCheck()
    {
        Directory.CreateDirectory(_root);
        File.WriteAllText(Settings, """{"Folders":["a"]}""", Encoding.UTF8);
        var file = new PreferencesFile(Settings);

        var preferences = file.Load();
        RecordACheck(preferences);
        file.SaveUpdateState(preferences);

        var saved = new PreferencesFile(Settings).Load();
        Assert.Equal(["a"], saved.Folders);
        Assert.NotNull(saved.LastUpdateCheck);
    }

    /// <summary>What was chosen may still be in it, so not even the person's own change goes over it.</summary>
    [Theory]
    [InlineData("{ not json")]
    [InlineData("")]
    [InlineData("null")]
    [InlineData("""{"Folders":["a"],"Threads":"many"}""")]
    public void NothingIsWrittenOverAnUnreadableSettingsFile(string contents)
    {
        Directory.CreateDirectory(_root);
        File.WriteAllText(Settings, contents);
        var before = File.ReadAllBytes(Settings);
        var file = new PreferencesFile(Settings);
        var preferences = file.Load();

        preferences.Folders = ["b"];
        preferences.AutomaticBackups = true;

        Assert.True(preferences.LoadFailed);
        Assert.False(file.Save(preferences));
        file.SaveUpdateState(preferences);
        Assert.Equal(before, File.ReadAllBytes(Settings));
        Assert.Equal([Settings], Directory.GetFiles(_root));
    }

    /// <summary>What is in memory is still the defaults, which would replace what the person has just put right.
    /// </summary>
    [Fact]
    public void AFileRepairedWhileTheAppRunsIsNotWrittenOverEither()
    {
        Directory.CreateDirectory(_root);
        File.WriteAllText(Settings, "{ not json");
        var file = new PreferencesFile(Settings);
        var preferences = file.Load();

        File.WriteAllText(Settings, """{"Folders":["a"]}""");

        Assert.False(file.Save(preferences));
        Assert.Equal("""{"Folders":["a"]}""", File.ReadAllText(Settings));
    }

    [Fact]
    public void ReadAgainAfterTheFileIsRemovedSettingsAreSaved()
    {
        Directory.CreateDirectory(_root);
        File.WriteAllText(Settings, "{ not json");
        var file = new PreferencesFile(Settings);
        file.Load();

        File.Delete(Settings);

        Assert.True(file.Save(file.Load()));
        Assert.True(File.Exists(Settings));
    }

    [Theory]
    [InlineData("""{"Folders":["a"],"AutomaticBackups":true}""")]
    [InlineData("""{"BackupEvery":99,"BackupMinuteOfDay":5000}""")]
    public void SettingsWithoutAUsableScheduleLoadAsThroughTheDay(string contents)
    {
        Directory.CreateDirectory(_root);
        File.WriteAllText(Settings, contents);

        var preferences = new PreferencesFile(Settings).Load();

        Assert.False(preferences.LoadFailed);
        Assert.Equal(new BackupSchedule(), preferences.Schedule);
        Assert.Null(preferences.NextScheduledRun);
        Assert.Null(preferences.LastAutomaticStart);
    }

    [Fact]
    public void TheScheduleAndItsTimesSurviveARestart()
    {
        var next = new DateTimeOffset(2026, 12, 28, 22, 30, 0, TimeSpan.Zero);
        var file = new PreferencesFile(Settings);
        var preferences = file.Load();
        preferences.BackupEvery = BackupEvery.Daily;
        preferences.BackupMinuteOfDay = 22 * 60 + 30;
        preferences.LastAutomaticStart = next.AddDays(-1);
        preferences.NextScheduledRun = next;

        file.SaveUpdateState(preferences);

        var saved = new PreferencesFile(Settings).Load();
        Assert.Equal(new BackupSchedule(BackupEvery.Daily, 22 * 60 + 30), saved.Schedule);
        Assert.Equal((next.AddDays(-1), next), (saved.LastAutomaticStart!.Value, saved.NextScheduledRun!.Value));
        Assert.Contains("\"Daily\"", File.ReadAllText(Settings));
    }
}
