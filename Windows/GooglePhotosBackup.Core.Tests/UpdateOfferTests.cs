using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

public sealed class UpdateOfferTests
{
    private static readonly DateTimeOffset Now = new(2026, 12, 27, 12, 0, 0, TimeSpan.Zero);
    private static readonly AppVersion Running = new(0, 11, 1);
    private static readonly AppVersion Newer = new(0, 12, 0);

    private static DateTimeOffset Ago(double hours) => Now - TimeSpan.FromHours(hours);

    private static UpdateAvailable Available(AppVersion version) =>
        new(version, UpdateChecker.ReleasePageUrl(version), null, new WhatsNew([], false));

    [Fact]
    public void ACheckIsDueWhenNoneWasEverMade() =>
        Assert.True(UpdateSchedule.IsDue(true, null, false, false, Now));

    [Theory]
    [InlineData(0, false)]
    [InlineData(23.9, false)]
    [InlineData(24, false)]
    [InlineData(24.1, true)]
    [InlineData(72, true)]
    public void AfterACheckTheNextIsDueOnlyPastADay(double hours, bool due) =>
        Assert.Equal(due, UpdateSchedule.IsDue(true, Ago(hours), false, false, Now));

    [Theory]
    [InlineData(0, false)]
    [InlineData(0.9, false)]
    [InlineData(1, true)]
    [InlineData(2, true)]
    public void AfterAFailedCheckTheNextIsNotSoonerThanAnHour(double hours, bool due) =>
        Assert.Equal(due, UpdateSchedule.IsDue(true, Ago(hours), true, false, Now));

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    public void NothingIsDueWhileTheSwitchIsOff(bool failed, bool restore)
    {
        Assert.False(UpdateSchedule.IsDue(false, null, failed, restore, Now));
        Assert.False(UpdateSchedule.IsDue(false, Ago(1000), failed, restore, Now));
    }

    [Fact]
    public void ALastCheckInTheFutureMeansTheClockMovedSoACheckIsDue() =>
        Assert.True(UpdateSchedule.IsDue(true, Now + TimeSpan.FromDays(400), false, false, Now));

    /// <summary>"Later" hides the offer until the app is next opened, so the next open has to find it again.</summary>
    [Fact]
    public void AnOfferFoundEarlierIsLookedUpAgainWithoutWaitingADay()
    {
        Assert.True(UpdateSchedule.IsDue(true, Ago(0.1), false, true, Now));
        Assert.False(UpdateSchedule.IsDue(true, Ago(0.1), true, true, Now));
    }

    [Theory]
    [InlineData("0.12.0", null, true)]
    [InlineData("0.12.0", "0.12.0", false)]
    [InlineData("0.12.0", "0.11.9", true)]
    [InlineData(null, null, false)]
    [InlineData("0.11.1", null, false)]
    [InlineData("0.11.0", null, false)]
    [InlineData("nonsense", null, false)]
    public void OnlyANewerUnskippedVersionIsLookedUpAgain(string? found, string? skipped, bool expected) =>
        Assert.Equal(expected, UpdateOffer.ShouldRestore(found, skipped, Running));

    [Theory]
    [InlineData(null, false)]
    [InlineData("", false)]
    [InlineData("nonsense", false)]
    [InlineData("0.11.9", false)]
    [InlineData("0.12.0", true)]
    [InlineData("0.13.0", true)]
    public void ASkippedVersionStaysSkippedUntilANewerOneExists(string? skipped, bool expected) =>
        Assert.Equal(expected, UpdateOffer.IsSkipped(Newer, skipped));

    [Fact]
    public void AnAutomaticCheckRecordsItsTimeAndWhatItFound()
    {
        var preferences = new AppPreferences { LastUpdateCheckFailed = true };

        UpdateOffer.Record(preferences, Available(Newer), Now, automatic: true);

        Assert.Equal(Now, preferences.LastUpdateCheck);
        Assert.False(preferences.LastUpdateCheckFailed);
        Assert.Equal("0.12.0", preferences.FoundUpdateVersion);
    }

    [Fact]
    public void AFailedAutomaticCheckIsRememberedAsFailedAndForgetsNothingElse()
    {
        var preferences = new AppPreferences { FoundUpdateVersion = "0.12.0", SkippedUpdateVersion = "0.11.9" };

        UpdateOffer.Record(preferences, new UpdateCheckFailed("offline"), Now, automatic: true);

        Assert.Equal(Now, preferences.LastUpdateCheck);
        Assert.True(preferences.LastUpdateCheckFailed);
        Assert.Equal("0.12.0", preferences.FoundUpdateVersion);
        Assert.Equal("0.11.9", preferences.SkippedUpdateVersion);
    }

    [Fact]
    public void ACheckThatFindsNothingNewerForgetsTheEarlierOffer()
    {
        var preferences = new AppPreferences { FoundUpdateVersion = "0.12.0" };

        UpdateOffer.Record(preferences, new UpToDate(Running), Now, automatic: true);

        Assert.Null(preferences.FoundUpdateVersion);
    }

    /// <summary>The 24 hours run from the last automatic check, not from a press of the button.</summary>
    [Fact]
    public void AManualCheckDoesNotMoveTheAutomaticSchedule()
    {
        var preferences = new AppPreferences { LastUpdateCheck = Ago(30), LastUpdateCheckFailed = false };

        UpdateOffer.Record(preferences, new UpdateCheckFailed("offline"), Now, automatic: false);
        UpdateOffer.Record(preferences, Available(Newer), Now, automatic: false);

        Assert.Equal(Ago(30), preferences.LastUpdateCheck);
        Assert.False(preferences.LastUpdateCheckFailed);
        Assert.Equal("0.12.0", preferences.FoundUpdateVersion);
    }

    // The banner

    private static readonly AppVersion Newest = new(0, 13, 0);

    [Fact]
    public void ADailyCheckThatFindsTheUpdateAgainEndsLater()
    {
        var banner = new UpdateBannerState();
        Assert.True(banner.AutomaticCheckEnded(Available(Newer), null));
        banner.Later();
        Assert.False(banner.Shows(null));

        Assert.True(banner.AutomaticCheckEnded(Available(Newer), null));

        Assert.True(banner.Shows(null));
    }

    [Fact]
    public void LaterStaysThroughChecksThatFindNothingToSay()
    {
        var banner = new UpdateBannerState();
        banner.AutomaticCheckEnded(Available(Newer), null);
        banner.Later();

        Assert.False(banner.AutomaticCheckEnded(new UpdateCheckFailed("offline"), null));
        banner.ManualCheckEnded(new UpdateCheckFailed("offline"));

        Assert.False(banner.Shows(null));
    }

    [Fact]
    public void SkipWinsOverTheDailyCheckUntilANewerVersionExists()
    {
        var banner = new UpdateBannerState();
        banner.AutomaticCheckEnded(Available(Newer), null);
        banner.Skip();
        Assert.False(banner.Shows("0.12.0"));

        Assert.False(banner.AutomaticCheckEnded(Available(Newer), "0.12.0"));
        Assert.False(banner.Shows("0.12.0"));

        Assert.True(banner.AutomaticCheckEnded(Available(Newest), "0.12.0"));
        Assert.True(banner.Shows("0.12.0"));
    }

    [Fact]
    public void AManualCheckShowsASkippedVersionOnlyUntilLater()
    {
        var banner = new UpdateBannerState();
        banner.ManualCheckEnded(Available(Newer));
        Assert.True(banner.Shows("0.12.0"));

        banner.Later();
        Assert.False(banner.Shows("0.12.0"));
        banner.AutomaticCheckEnded(Available(Newer), "0.12.0");

        Assert.False(banner.Shows("0.12.0"));
    }

    [Fact]
    public void AFailedManualCheckKeepsTheOfferOnScreen()
    {
        var banner = new UpdateBannerState();
        banner.AutomaticCheckEnded(Available(Newer), null);

        banner.ManualCheckEnded(new UpdateCheckFailed("offline"));

        Assert.Equal(Newer, banner.Offer?.Latest);
        Assert.True(banner.Shows(null));
    }

    [Fact]
    public void AFailedManualCheckDoesNotBringBackASkippedVersion()
    {
        var banner = new UpdateBannerState();
        banner.ManualCheckEnded(Available(Newer));
        banner.Skip();

        banner.ManualCheckEnded(new UpdateCheckFailed("offline"));

        Assert.False(banner.Shows("0.12.0"));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ACheckThatFindsNothingNewerTakesTheOfferDown(bool automatic)
    {
        var banner = new UpdateBannerState();
        banner.ManualCheckEnded(Available(Newer));

        if (automatic) banner.AutomaticCheckEnded(new UpToDate(Running), null);
        else banner.ManualCheckEnded(new UpToDate(Running));

        Assert.Null(banner.Offer);
        Assert.False(banner.Shows(null));
    }
}
