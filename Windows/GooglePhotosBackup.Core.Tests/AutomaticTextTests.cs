using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>What the Settings page, the tray and the notifications say, in the Mac's words.</summary>
public sealed class AutomaticTextTests
{
    [Theory]
    [InlineData(true, false, "two % signs")]
    [InlineData(false, true, "could not be read")]
    public void WhyNoScheduledTaskIsSaidPlainly(bool percentInPath, bool unsaved, string said)
    {
        var note = AutomaticText.WhenNote(new BackupSchedule(BackupEvery.SixHours), pickingTime: false,
            taskFailed: false, percentInPath, unsaved);

        Assert.Contains(said, note);
        Assert.Contains("only while this app is running", note);
    }

    private static AutomaticStatus Timed(DateTimeOffset? next) =>
        new(true, false, false, null, null, false, Timed: true, NextRun: next);

    [Fact]
    public void ATimedScheduleSaysWhenTheNextRunIsAndNotThatFoldersAreWatched()
    {
        var next = new DateTimeOffset(2026, 12, 28, 22, 0, 0, TimeSpan.Zero);

        Assert.Equal($"The next scheduled backup is at {next.ToLocalTime():t}.", AutomaticText.Detail(Timed(next)));
        Assert.Equal("A scheduled backup is due and starts as soon as the app is free.",
            AutomaticText.Detail(Timed(null)));
    }

    [Fact]
    public void TheLineUnderWhenFitsTheChoiceAndWhetherWindowsTookTheTask()
    {
        var timed = new BackupSchedule(BackupEvery.SixHours);

        Assert.Contains("every 30 minutes", AutomaticText.WhenNote(new BackupSchedule(), false, false));
        Assert.Contains("starts the app", AutomaticText.WhenNote(timed, false, false));
        Assert.Contains("would not create the scheduled task", AutomaticText.WhenNote(timed, false, true));
        Assert.Equal("Pick a time. Nothing changes until you confirm it.",
            AutomaticText.WhenNote(timed, pickingTime: true, taskFailed: false));
    }

    private const string Secret = "someone@example.com";

    private readonly FakeTime _time = new();
    private readonly AutomaticNotices _notices;

    public AutomaticTextTests() => _notices = new AutomaticNotices(_time);

    private static AccountResult Done(int uploaded = 0, int failed = 0, bool canceled = false) =>
        new(Secret, new BackupSummary(uploaded, 0, failed, canceled), null);

    private static AccountResult Stopped(string error) => new(Secret, null, error);

    private IReadOnlyList<Notice> After(params AccountResult[] results) =>
        _notices.After(results, whenFinished: true, aboutProblems: true);

    [Fact]
    public void ARunThatChangedNothingIsNotNews() => Assert.Empty(After(Done()));

    /// <summary>Every account gets the same folders, so two accounts taking one photo is one photo.</summary>
    [Fact]
    public void AFinishedRunCountsPhotosNotUploads()
    {
        var notice = Assert.Single(After(Done(uploaded: 1), Done(uploaded: 1)));

        Assert.Equal(new Notice("1 photo backed up", "Everything you selected is in Google Photos."), notice);
    }

    [Fact]
    public void AFinishedRunSaysWhatIsLeft()
    {
        Assert.Equal(new Notice("3 photos backed up", "2 couldn't be backed up. Open Activity to try again."),
            Assert.Single(After(Done(uploaded: 3, failed: 2))));
        Assert.Equal(new Notice("3 photos backed up", "The rest continues with the next backup."),
            Assert.Single(After(Done(uploaded: 3, canceled: true))));
    }

    /// <summary>A file Google keeps refusing comes back every run; it is said once.</summary>
    [Fact]
    public void TheSameFailuresAreSaidOnce()
    {
        Assert.Equal(new Notice("2 items couldn't be backed up", "Open Activity to see why and try again."),
            Assert.Single(After(Done(failed: 2))));
        Assert.Empty(After(Done(failed: 2)));
        Assert.Equal("3 items couldn't be backed up", Assert.Single(After(Done(failed: 3))).Title);
        Assert.Empty(After(Done()));
        Assert.Single(After(Done(failed: 3)));
    }

    [Fact]
    public void ProblemsThatNeedSomeoneAreSaidAtMostOnceAnHour()
    {
        var signIn = Stopped(BackupCoordinator.SignInNeedsAttention);

        Assert.Equal("Sign in to keep backing up", Assert.Single(After(signIn, Done())).Title);
        Assert.Empty(After(signIn));
        Assert.Equal("Can't reach Google Photos", Assert.Single(After(Stopped(BackupCoordinator.GoogleUnreachable))).Title);
        _time.Advance(TimeSpan.FromHours(1));

        Assert.Equal("Sign in to keep backing up", Assert.Single(After(signIn)).Title);
    }

    [Fact]
    public void EachSettingSilencesItsOwnKind()
    {
        AccountResult[] results = [Done(uploaded: 1), Stopped("Backup history could not be saved.")];

        Assert.Equal(["Photos backup stopped"],
            _notices.After(results, whenFinished: false, aboutProblems: true).Select(notice => notice.Title));
        Assert.Equal(["1 photo backed up"],
            new AutomaticNotices(_time).After(results, true, false).Select(notice => notice.Title));
    }

    /// <summary>A drive left unplugged for a week is one thing to say, not one an hour.</summary>
    [Fact]
    public void AnUnavailableFolderIsSaidOnceUntilItIsBack()
    {
        Assert.Equal(new Notice("A folder was left out", AutomaticNotices.FolderLeftOutMessage),
            _notices.FolderUnavailable(aboutProblems: true));
        _time.Advance(TimeSpan.FromDays(1));
        Assert.Null(_notices.FolderUnavailable(true));

        _notices.FoldersAvailable();

        Assert.NotNull(_notices.FolderUnavailable(true));
        _notices.FoldersAvailable();
        Assert.Null(_notices.FolderUnavailable(aboutProblems: false));
    }

    /// <summary>"Everything you selected" is only said when it is true.</summary>
    [Fact]
    public void AFinishedRunThatLeftSomethingOutDoesNotClaimEverything()
    {
        var rest = new Notice("1 photo backed up", "The rest continues with the next backup.");
        var waiting = new AccountResult(Secret, new BackupSummary(1, 0, 0, false) { Waiting = 1 }, null);

        Assert.Equal(rest, Assert.Single(After(waiting)));
        Assert.Equal(rest, Assert.Single(_notices.After([Done(uploaded: 1)], true, true, somethingLeftOut: true)));
    }

    [Theory]
    [InlineData(2, 0)]
    [InlineData(0, 2)]
    public void FilesNotSentAreCountedAmongThoseThatCouldNotBeBackedUp(int stuck, int deferred)
    {
        var result = new AccountResult(Secret,
            new BackupSummary(0, 0, 0, false) { Stuck = stuck, Deferred = deferred }, null);

        Assert.Equal("2 items couldn't be backed up", Assert.Single(After(result)).Title);
        Assert.Empty(After(result));
    }

    /// <summary>Activity is where the notification sends people, so it says why, once.</summary>
    [Fact]
    public void ActivitySaysWhyFilesAreNotBeingSent()
    {
        var result = new AccountResult(Secret, new BackupSummary(0, 0, 0, false) { Stuck = 1, Deferred = 2 }, null);

        Assert.Equal("1 file could not be read for over an hour: another program has it open, or access is denied. "
            + "2 files that failed before are waiting to be sent again.", _notices.HistoryNote([result]));
        Assert.Null(_notices.HistoryNote([result]));
        Assert.Null(_notices.HistoryNote([Done()]));
        Assert.NotNull(_notices.HistoryNote([result]));
    }

    /// <summary>After a restart the row must not say an account is signed in while runs leave it out.</summary>
    [Fact]
    public void ARefusedAccountIsMarkedFromTheStartAndTheHintPointsToTheMark()
    {
        BackupAccount[] accounts = [new("one@example.com", "one@example.com"), new("two@example.com", "two@example.com")];

        var marked = MultiAccountBackup.StatusAtStart(accounts, [AccountStore.Reference("two@example.com")]);

        Assert.Equal([("two@example.com", BackupCoordinator.SignInNeedsAttention)], marked);
        Assert.Equal("Sign in to the account marked in Settings. It is left out until then.",
            AutomaticText.Detail(Status(signIn: true)));
    }

    [Fact]
    public void NoNotificationNamesAnAccount()
    {
        var all = After(Done(1, 1), Stopped(BackupCoordinator.SignInNeedsAttention));

        Assert.All(all, notice => Assert.DoesNotContain("@", notice.Title + notice.Body));
    }

    private static AutomaticStatus Status(bool running = false, bool paused = false, WaitReason? waiting = null,
        bool retry = false, bool signIn = false, bool enabled = true) =>
        new(enabled, running, paused, waiting, retry ? new DateTimeOffset(2026, 12, 1, 14, 5, 0, TimeSpan.Zero) : null, signIn);

    [Theory]
    [InlineData(WaitReason.Offline, "Waiting for a network connection", "Continues when your PC is back online.")]
    [InlineData(WaitReason.MeteredNetwork, "Paused on a metered network", "Continues on a regular network.")]
    [InlineData(WaitReason.BatterySaver, "Paused for battery saver", "Continues when battery saver is off.")]
    [InlineData(WaitReason.OnBattery, "Paused on battery power", "Continues when your PC is plugged in.")]
    public void AWaitingRunSaysWhy(WaitReason reason, string headline, string detail)
    {
        var status = Status(waiting: reason);

        Assert.Equal(headline, AutomaticText.Headline(status));
        Assert.Equal(detail, AutomaticText.Detail(status));
    }

    /// <summary>A run already going can be told to go on, except without a network.</summary>
    [Fact]
    public void AHeldRunSaysWhetherItCanGoOnAnyway()
    {
        Assert.Equal("Continues on a regular network. Resume or Back Up Now goes on anyway.",
            AutomaticText.Detail(Status(running: true, waiting: WaitReason.MeteredNetwork)));
        Assert.Equal("Continues when your PC is back online.",
            AutomaticText.Detail(Status(running: true, waiting: WaitReason.Offline)));
        Assert.Equal("Automatic backups are paused until you resume them. Resume also goes on despite the network or battery settings.",
            AutomaticText.Detail(Status(running: true, paused: true, waiting: WaitReason.OnBattery)));
    }

    [Fact]
    public void TheHeadlineSaysTheOneThingThatMattersMost()
    {
        Assert.Equal("Automatic backups are off", AutomaticText.Headline(Status(enabled: false)));
        Assert.Equal("Paused", AutomaticText.Headline(Status(paused: true, waiting: WaitReason.Offline)));
        Assert.Equal("Backing up", AutomaticText.Headline(Status(running: true, signIn: true)));
        Assert.Equal("Sign in again", AutomaticText.Headline(Status(signIn: true, retry: true)));
        Assert.Equal("Waiting to try again", AutomaticText.Headline(Status(retry: true)));
        Assert.Equal("Automatic backups are on", AutomaticText.Headline(Status()));
    }

    [Fact]
    public void TheCommandThatStartsItAtSignInStartsItHidden()
    {
        const string executable = @"C:\Users\someone\AppData\Local\Programs\Google Photos Backup\GooglePhotosBackup.exe";

        var command = StartupCommand.For(executable)!;

        Assert.Equal($"\"{executable}\" --background", command);
        Assert.True(StartupCommand.IsBackground(["GooglePhotosBackup.exe", "--background"]));
        Assert.False(StartupCommand.IsBackground(["GooglePhotosBackup.exe"]));
    }

    /// <summary>Windows ignores a longer one, so it is refused instead of being written and never run.</summary>
    [Fact]
    public void ACommandTooLongForWindowsIsNotWritten()
    {
        Assert.Null(StartupCommand.For(@"C:\" + new string('a', 250) + ".exe"));
    }
}
