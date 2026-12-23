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
}
