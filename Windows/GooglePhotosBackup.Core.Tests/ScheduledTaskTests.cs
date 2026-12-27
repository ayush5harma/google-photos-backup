using System.Xml.Linq;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

public sealed class ScheduledTaskTests
{
    private static readonly XNamespace Ns = "http://schemas.microsoft.com/windows/2004/02/mit/task";
    private static readonly TimeZoneInfo Utc = TimeZoneInfo.Utc;
    private static readonly DateTimeOffset Noon = new(2026, 12, 28, 12, 0, 0, TimeSpan.Zero);
    private const string Executable = @"C:\Users\Sample User\AppData\Local\Programs\Google Photos Backup\GooglePhotosBackup.exe";
    private const string Sid = "S-1-5-21-1-2-3-1001";
    private static readonly BackupSchedule Nightly = new(BackupEvery.Daily, 22 * 60 + 30);
    private static readonly BackupSchedule SixHours = new(BackupEvery.SixHours);

    private static XElement Task(BackupSchedule schedule, DateTimeOffset? slot = null, TimeZoneInfo? zone = null,
        string executable = Executable) =>
        XDocument.Parse(ScheduledTask.Xml(schedule, slot, Noon, zone ?? Utc, executable, Sid)!).Root!;

    private static string Value(XElement task, string name) => Assert.Single(task.Descendants(Ns + name)).Value;

    [Theory]
    [InlineData(true, BackupEvery.Daily, false, ScheduledTaskAction.Register)]
    [InlineData(true, BackupEvery.ThreeHours, false, ScheduledTaskAction.Register)]
    [InlineData(true, BackupEvery.ThroughTheDay, false, ScheduledTaskAction.Remove)]
    [InlineData(false, BackupEvery.Daily, false, ScheduledTaskAction.Remove)]
    // What was chosen could not be read, so a task made for it is not taken away.
    [InlineData(false, BackupEvery.ThroughTheDay, true, ScheduledTaskAction.LeaveAlone)]
    public void ATaskExistsOnlyForATimedChoiceWithAutomaticBackupsOn(bool automatic, BackupEvery every,
        bool unreadable, ScheduledTaskAction action) =>
        Assert.Equal(action, ScheduledTask.ActionFor(
            new AppPreferences { AutomaticBackups = automatic, BackupEvery = every, LoadFailed = unreadable }));

    /// <summary>A switch pressed in a session whose settings could not be read changes nothing outside the app: what
    /// Windows was asked before stands, through Quit too.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void WithUnreadableSettingsTheTaskAndTheSignInEntryAreLeftAsTheyAre(bool automatic)
    {
        var root = Path.Combine(Path.GetTempPath(), "ScheduledTaskTests-" + Guid.NewGuid().ToString("N"));
        try
        {
            Directory.CreateDirectory(root);
            var path = Path.Combine(root, "settings.json");
            File.WriteAllText(path, "{ not json");
            var file = new PreferencesFile(path);
            var preferences = file.Load();
            Assert.Null(StartupCommand.Wanted(preferences));

            preferences.AutomaticBackups = automatic;
            preferences.StartAtSignIn = automatic;
            preferences.BackupEvery = BackupEvery.SixHours;
            file.Save(preferences);

            Assert.Equal(ScheduledTaskAction.LeaveAlone, ScheduledTask.ActionFor(preferences));
            Assert.Null(StartupCommand.Wanted(preferences));
        }
        finally { Directory.Delete(root, recursive: true); }
    }

    [Theory]
    [InlineData(false, false, false)]
    [InlineData(true, false, false)]
    // Opening at sign-in is for automatic backups.
    [InlineData(false, true, false)]
    [InlineData(true, true, true)]
    public void OtherwiseTheSignInEntryFollowsBothSwitches(bool automatic, bool atSignIn, bool wanted)
    {
        Assert.Equal(wanted, StartupCommand.Wanted(new AppPreferences
        {
            AutomaticBackups = automatic, StartAtSignIn = atSignIn
        }));
    }

    /// <summary>Task Scheduler replaces %NAME% in the command and documents no way to write a % that it leaves alone.
    /// </summary>
    [Theory]
    [InlineData(@"C:\Tools\%USERNAME%\GooglePhotosBackup.exe", false)]
    [InlineData(@"C:\100%\50%\GooglePhotosBackup.exe", false)]
    [InlineData(@"C:\100% photos\GooglePhotosBackup.exe", true)]
    public void APathTaskSchedulerWouldRewriteGetsNoTask(string executable, bool registers)
    {
        var xml = ScheduledTask.Xml(new BackupSchedule(BackupEvery.Daily), null, DateTimeOffset.UnixEpoch,
            TimeZoneInfo.Utc, executable, "S-1-5-21-1");

        Assert.Equal(registers, xml is not null);
        Assert.Equal(registers, ScheduledTask.CanStart(executable));
    }

    /// <summary>Said to run only while open, so no task may start it: not this copy, and not one another copy made.
    /// </summary>
    [Fact]
    public void ACopyThatCannotBeScheduledLeavesNoTask()
    {
        var preferences = new AppPreferences { AutomaticBackups = true, BackupEvery = BackupEvery.Daily };

        Assert.Equal(ScheduledTaskAction.Remove,
            ScheduledTask.ActionFor(preferences, @"C:\%USERNAME%\GooglePhotosBackup.exe"));
        Assert.Equal(ScheduledTaskAction.Register,
            ScheduledTask.ActionFor(preferences, @"C:\Apps\GooglePhotosBackup.exe"));
    }

    /// <summary>A hidden start is what Windows runs for backups that were asked for. With the settings unread it cannot
    /// tell, and leaving unseen would end them with nothing said.</summary>
    [Theory]
    [InlineData(false, false, false, Launch.Window)]
    [InlineData(true, false, false, Launch.Exit)]
    [InlineData(true, true, false, Launch.Hidden)]
    [InlineData(true, false, true, Launch.Window)]
    public void WhatAStartDoes(bool background, bool automatic, bool loadFailed, Launch expected)
    {
        Assert.Equal(expected, StartupCommand.LaunchFor(background,
            new AppPreferences { AutomaticBackups = automatic, LoadFailed = loadFailed }));
    }

    /// <summary>Task names are one list for the whole PC, so two Windows accounts need two names.</summary>
    [Fact]
    public void EachWindowsUserHasTheirOwnTaskUnderOneFolder() =>
        Assert.Equal(@"Photos Backup\Scheduled backup for Sample User", ScheduledTask.NameFor("Sample User"));

    [Fact]
    public void ItRunsAsTheSignedInUserWithNoRightsOrPasswordOfItsOwn()
    {
        var task = Task(Nightly);

        Assert.Equal(Sid, Value(task, "UserId"));
        Assert.Equal("InteractiveToken", Value(task, "LogonType"));
        Assert.Equal("LeastPrivilege", Value(task, "RunLevel"));
        Assert.DoesNotContain("Password", task.ToString());
    }

    /// <summary>The defaults would stop the app after 72 hours or when the PC is unplugged, and would not start it on
    /// battery or after a time the PC was off for.</summary>
    [Fact]
    public void WindowsDoesNotStopTheAppOrSkipAMissedTime()
    {
        var task = Task(Nightly);

        Assert.Equal("PT0S", Value(task, "ExecutionTimeLimit"));
        Assert.Equal("false", Value(task, "DisallowStartIfOnBatteries"));
        Assert.Equal("false", Value(task, "StopIfGoingOnBatteries"));
        Assert.Equal("true", Value(task, "StartWhenAvailable"));
        Assert.Equal("IgnoreNew", Value(task, "MultipleInstancesPolicy"));
        Assert.Equal("5", Value(task, "Priority"));
    }

    [Theory]
    [InlineData(@"C:\Program Files\Google Photos Backup\GooglePhotosBackup.exe")]
    [InlineData(@"C:\Users\O'Neil & Sons (a) %\app <1>\GooglePhotosBackup.exe")]
    public void ThePathIsGivenWholeAndTheSwitchApart(string executable)
    {
        var task = Task(Nightly, executable: executable);

        Assert.Equal(executable, Value(task, "Command"));
        Assert.Equal("--background", Value(task, "Arguments"));
    }

    [Theory]
    [InlineData("")]
    [InlineData("C:\\a\"b\\GooglePhotosBackup.exe")]
    public void APathThatCannotBeAFileNameMakesNoTask(string executable) =>
        Assert.Null(ScheduledTask.Xml(Nightly, null, Noon, Utc, executable, Sid));

    [Fact]
    public void ThroughTheDayMakesNoTask() =>
        Assert.Null(ScheduledTask.Xml(new BackupSchedule(), null, Noon, Utc, Executable, Sid));

    [Theory]
    [InlineData(22 * 60 + 30, "2026-12-28T22:30:00")]
    [InlineData(9 * 60, "2026-12-29T09:00:00")]
    public void OnceADayIsADailyTriggerAtThatLocalTime(int minute, string start)
    {
        var task = Task(new BackupSchedule(BackupEvery.Daily, minute));

        Assert.Equal(start, Value(task, "StartBoundary"));
        Assert.Equal("1", Value(task, "DaysInterval"));
        Assert.Empty(task.Descendants(Ns + "Repetition"));
    }

    [Theory]
    [InlineData(BackupEvery.ThreeHours, "PT3H")]
    [InlineData(BackupEvery.SixHours, "PT6H")]
    [InlineData(BackupEvery.TwelveHours, "PT12H")]
    public void AnIntervalRepeatsWithNoEndFromTheTimeKept(BackupEvery every, string interval)
    {
        var task = Task(new BackupSchedule(every), Noon.AddHours(2));

        Assert.Equal("2026-12-28T14:00:00", Value(task, "StartBoundary"));
        Assert.Equal(interval, Value(task, "Interval"));
        Assert.Empty(task.Descendants(Ns + "Duration"));
    }

    /// <summary>A start in the past could count as a missed one and start the app again just after Quit.</summary>
    [Fact]
    public void AnIntervalNeverBeginsInThePast()
    {
        Assert.Equal("2026-12-28T13:00:00", Value(Task(SixHours, Noon.AddHours(-11)), "StartBoundary"));
        Assert.Equal("2026-12-28T18:00:00", Value(Task(SixHours), "StartBoundary"));
    }

    [Fact]
    public void TimesAreTheLocalClocks() =>
        Assert.Equal("2026-12-28T15:00:00",
            Value(Task(SixHours, Noon.AddHours(2), TimeZoneInfo.FindSystemTimeZoneById("Europe/Berlin")),
                "StartBoundary"));

    [Fact]
    public void SchtasksGetsEachArgumentApart()
    {
        var name = ScheduledTask.NameFor("Sample User");

        Assert.Equal(["/create", "/tn", name, "/xml", @"C:\a b\task.xml", "/f"],
            ScheduledTask.CreateArguments(name, @"C:\a b\task.xml"));
        Assert.Equal(["/delete", "/tn", name, "/f"], ScheduledTask.DeleteArguments(name));
    }
}
