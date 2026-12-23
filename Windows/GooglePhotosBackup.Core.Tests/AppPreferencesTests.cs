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
}
