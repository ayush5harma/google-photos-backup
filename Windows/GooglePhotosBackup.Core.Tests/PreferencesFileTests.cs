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

    /// <summary>A change the person makes is written, as before; the file is then readable again.</summary>
    [Fact]
    public void AfterThePersonSavesTheUpdateStateIsSavedAgain()
    {
        Directory.CreateDirectory(_root);
        File.WriteAllText(Settings, "{ not json");
        var file = new PreferencesFile(Settings);
        var preferences = file.Load();

        preferences.Folders = ["b"];
        file.Save(preferences);
        RecordACheck(preferences);
        file.SaveUpdateState(preferences);

        var saved = new PreferencesFile(Settings).Load();
        Assert.Equal(["b"], saved.Folders);
        Assert.NotNull(saved.LastUpdateCheck);
    }
}
