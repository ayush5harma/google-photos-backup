using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>The same cases as the Android app's BackupScheduleTest.</summary>
public sealed class BackupScheduleTests
{
    private static readonly TimeZoneInfo Utc = TimeZoneInfo.Utc;
    private static readonly TimeZoneInfo Berlin = TimeZoneInfo.FindSystemTimeZoneById("Europe/Berlin");
    private static readonly TimeSpan Winter = TimeSpan.FromHours(1);
    private static readonly TimeSpan Summer = TimeSpan.FromHours(2);

    private static DateTimeOffset At(int year, int month, int day, int hour, int minute = 0, TimeSpan offset = default) =>
        new(year, month, day, hour, minute, 0, offset);

    private static DateTimeOffset Dec(int day, int hour, int minute = 0) => At(2026, 12, day, hour, minute);

    private static BackupSchedule Daily(int hour, int minute = 0) => new(BackupEvery.Daily, hour * 60 + minute);

    [Fact]
    public void ThroughTheDayNothingIsHeldBack()
    {
        var schedule = new BackupSchedule();
        var now = Dec(27, 10);

        Assert.False(schedule.Timed);
        Assert.True(schedule.IsDue(now, now, null, Utc));
        Assert.Equal(now, schedule.NextRun(now, now, null, Utc));
        Assert.Null(schedule.After(now, Utc));
    }

    [Theory]
    [InlineData(BackupEvery.ThreeHours, 3)]
    [InlineData(BackupEvery.SixHours, 6)]
    [InlineData(BackupEvery.TwelveHours, 12)]
    public void AnIntervalCountsFromTheLastRunsStart(BackupEvery every, int hours)
    {
        var schedule = new BackupSchedule(every);
        var last = Dec(27, 10);
        var next = last.AddHours(hours);

        Assert.True(schedule.Timed);
        Assert.Equal(next, schedule.After(last, Utc));
        Assert.False(schedule.IsDue(next.AddMilliseconds(-1), last, next, Utc));
        Assert.True(schedule.IsDue(next, last, next, Utc));
        Assert.Equal(next, schedule.NextRun(last.AddHours(1), last, next, Utc));
        Assert.Equal(next.AddMilliseconds(1), schedule.NextRun(next.AddMilliseconds(1), last, next, Utc));
    }

    [Fact]
    public void AnIntervalRunsOnAcrossMidnight()
    {
        var schedule = new BackupSchedule(BackupEvery.SixHours);
        var last = Dec(27, 21);

        Assert.False(schedule.IsDue(Dec(28, 2, 59), last, null, Utc));
        Assert.Equal(Dec(28, 3), schedule.NextRun(Dec(28, 0, 30), last, null, Utc));
        Assert.True(schedule.IsDue(Dec(28, 3), last, null, Utc));
    }

    [Fact]
    public void OnceADayATimeThatPassedIsOwedAlsoAfterMidnight()
    {
        var schedule = Daily(23, 30);
        var last = Dec(26, 23, 30);
        var aimed = Dec(27, 23, 30);

        Assert.False(schedule.IsDue(aimed.AddMilliseconds(-1), last, aimed, Utc));
        Assert.True(schedule.IsDue(aimed, last, aimed, Utc));
        Assert.True(schedule.IsDue(Dec(28, 0, 20), last, aimed, Utc));
    }

    [Fact]
    public void MissedDaysAreOneRunNotOneEach()
    {
        var schedule = Daily(23, 30);
        var aimed = Dec(27, 23, 30);
        var back = Dec(31, 9);

        Assert.True(schedule.IsDue(back, Dec(26, 23, 30), aimed, Utc));
        Assert.Equal(back, schedule.NextRun(back, Dec(26, 23, 30), aimed, Utc));
        // One run starts, and the next is the next time it is that time of day.
        var next = schedule.After(back, Utc);
        Assert.Equal(Dec(31, 23, 30), next);
        Assert.False(schedule.IsDue(back.AddMilliseconds(1), back, next, Utc));
    }

    [Fact]
    public void ARunStartedSinceTheTimeAimedAtLeavesNothingOwed()
    {
        var schedule = Daily(9);
        var aimed = Dec(27, 9);
        var now = Dec(27, 10);

        Assert.False(schedule.IsDue(now, aimed.AddMilliseconds(1), aimed, Utc));
        Assert.Equal(Dec(28, 9), schedule.NextRun(now, aimed.AddMilliseconds(1), aimed, Utc));
    }

    [Fact]
    public void ADayChosenAfterItsTimeWaitsForTheNextOne()
    {
        var now = Dec(27, 10);

        Assert.True(new BackupSchedule(BackupEvery.TwelveHours).IsDue(now, null, null, Utc));
        Assert.False(Daily(9).IsDue(now, null, null, Utc));
        Assert.Equal(Dec(28, 9), Daily(9).NextRun(now, null, null, Utc));
        Assert.False(Daily(11).IsDue(now, null, null, Utc));
        Assert.Equal(Dec(27, 11), Daily(11).NextRun(now, null, null, Utc));
    }

    [Fact]
    public void ATimeStillToComeIsWorkedOutAfresh()
    {
        var now = At(2026, 12, 27, 10, offset: Winter);
        // Aimed in UTC before the PC moved to Berlin: 22:00 there is 23:00 here.
        var aimed = Dec(27, 22);

        Assert.Equal(At(2026, 12, 27, 22, offset: Winter), Daily(22).NextRun(now, null, aimed, Berlin));
    }

    [Fact]
    public void AClockSetBackHoldsNoLongerThanTheNextTime()
    {
        var now = Dec(27, 10);
        var later = Dec(29, 10);

        Assert.True(new BackupSchedule(BackupEvery.ThreeHours).IsDue(now, later, later.AddHours(3), Utc));
        Assert.Equal(Dec(27, 11), Daily(11).NextRun(now, later, Dec(29, 11), Utc));
    }

    [Fact]
    public void ATimeTheClocksSkipComesWhenTheyLand()
    {
        // Berlin goes from 02:00 to 03:00 on 2027-03-28.
        var schedule = Daily(2, 30);
        var last = At(2027, 3, 27, 2, 30, Winter);
        var landed = At(2027, 3, 28, 3, 30, Summer);

        Assert.Equal(landed, schedule.NextRun(At(2027, 3, 28, 1, 0, Winter), last, null, Berlin));
        Assert.False(schedule.IsDue(landed.AddMilliseconds(-1), last, landed, Berlin));
        Assert.True(schedule.IsDue(landed, last, landed, Berlin));
        Assert.Equal(At(2027, 3, 29, 2, 30, Summer), schedule.After(landed, Berlin));
    }

    [Fact]
    public void ATimeTheClocksRepeatRunsOnce()
    {
        // Berlin goes from 03:00 back to 02:00 on 2026-10-25.
        var schedule = Daily(2, 30);
        var first = At(2026, 10, 25, 2, 30, Summer);
        Assert.Equal(first, schedule.NextRun(At(2026, 10, 25, 1, 0, Summer), null, null, Berlin));
        var next = schedule.After(first, Berlin);

        Assert.Equal(At(2026, 10, 26, 2, 30, Winter), next);
        Assert.False(schedule.IsDue(first.AddHours(1), first, next, Berlin));
    }

    [Fact]
    public void AnIntervalIsElapsedTimeWhateverTheClocksDo()
    {
        var schedule = new BackupSchedule(BackupEvery.ThreeHours);
        var last = At(2027, 3, 28, 0, 30, Winter);

        Assert.Equal(last.AddHours(3), schedule.After(last, Berlin));
        Assert.False(schedule.IsDue(last.AddHours(3).AddMilliseconds(-1), last, last.AddHours(3), Berlin));
    }
}
