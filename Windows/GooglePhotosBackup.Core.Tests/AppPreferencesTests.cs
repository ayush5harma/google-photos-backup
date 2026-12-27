using System.Text.Json;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

public sealed class AppPreferencesTests
{
    /// <summary>The window reads the list while it starts, so a hand-edited null must not get that far.</summary>
    [Fact]
    public void ANullListOfAccountsSwitchedOffBecomesAnEmptyOne()
    {
        var saved = JsonSerializer.Deserialize<AppPreferences>("""{"ReplicateTargetsOff":null,"Threads":5}""")!;

        var preferences = saved.Normalized();

        Assert.Empty(preferences.ReplicateTargetsOff);
        Assert.Equal(5, preferences.Threads);
    }

    /// <summary>Settings saved before automatic backups existed: they stay off, and so does start at sign-in.</summary>
    [Fact]
    public void AutomaticBackupsAreOffUntilSomeoneTurnsThemOn()
    {
        var preferences = JsonSerializer.Deserialize<AppPreferences>("""{"Folders":["a"]}""")!.Normalized();

        Assert.False(preferences.AutomaticBackups);
        Assert.False(preferences.StartAtSignIn);
        Assert.True(preferences.NotifyWhenFinished);
        Assert.True(preferences.NotifyAboutProblems);
        Assert.Empty(preferences.AccountsNeedingSignIn);
    }

    [Fact]
    public void ANullListOfAccountsNeedingSignInBecomesAnEmptyOne()
    {
        var preferences = JsonSerializer.Deserialize<AppPreferences>("""{"AccountsNeedingSignIn":null}""")!.Normalized();

        Assert.Empty(preferences.AccountsNeedingSignIn);
    }

    /// <summary>Settings saved before the app checked by itself: the switch is on, and nothing has been checked.
    /// </summary>
    [Fact]
    public void CheckingForUpdatesAutomaticallyIsOnUntilSomeoneTurnsItOff()
    {
        var preferences = JsonSerializer.Deserialize<AppPreferences>("""{"Folders":["a"]}""")!.Normalized();

        Assert.True(preferences.CheckForUpdatesAutomatically);
        Assert.Null(preferences.LastUpdateCheck);
        Assert.False(preferences.LastUpdateCheckFailed);
        Assert.Null(preferences.SkippedUpdateVersion);
        Assert.Null(preferences.FoundUpdateVersion);
    }

    [Fact]
    public void TheUpdateChoicesSurviveASaveAndALoad()
    {
        var checkedAt = new DateTimeOffset(2026, 12, 27, 12, 0, 0, TimeSpan.Zero);
        var saved = new AppPreferences
        {
            CheckForUpdatesAutomatically = false, LastUpdateCheck = checkedAt, LastUpdateCheckFailed = true,
            SkippedUpdateVersion = "0.12.0", FoundUpdateVersion = "0.13.0"
        };

        var loaded = JsonSerializer.Deserialize<AppPreferences>(JsonSerializer.Serialize(saved))!.Normalized();

        Assert.False(loaded.CheckForUpdatesAutomatically);
        Assert.Equal(checkedAt, loaded.LastUpdateCheck);
        Assert.True(loaded.LastUpdateCheckFailed);
        Assert.Equal("0.12.0", loaded.SkippedUpdateVersion);
        Assert.Equal("0.13.0", loaded.FoundUpdateVersion);
    }
}
