using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

public sealed class AutomaticSchedulerTests : IDisposable
{
    private static readonly string Account = AccountStore.Reference("one@example.com");

    private readonly FakeTime _time = new();
    private readonly Host _host = new();
    private readonly AutomaticScheduler _scheduler;
    private readonly SynchronizationContext? _context = SynchronizationContext.Current;

    public AutomaticSchedulerTests()
    {
        // As on the window's thread, but at once: what follows a run happens as soon as the host ends it.
        SynchronizationContext.SetSynchronizationContext(null);
        _scheduler = new AutomaticScheduler(_host, _time, work => work());
    }

    public void Dispose()
    {
        // The thread is the test runner's and goes on to other tests.
        if (SynchronizationContext.Current is null) SynchronizationContext.SetSynchronizationContext(_context);
    }

    private void TurnOn()
    {
        _scheduler.Configure(enabled: true, new AppPreferences().ConditionFlags);
        _host.Complete();
    }

    private void Advance(TimeSpan span) => _time.Advance(span);

    [Fact]
    public void NothingRunsWhileAutomaticBackupsAreOff()
    {
        _scheduler.Configure(enabled: false, new AppPreferences().ConditionFlags);

        _scheduler.Request(AutomaticTrigger.Timer);
        _scheduler.FolderChanged();
        _scheduler.Woke();
        Advance(TimeSpan.FromHours(2));

        Assert.Empty(_host.Runs);
        Assert.Equal(0, _time.ActiveTimers);
    }

    [Fact]
    public void TurningItOnRunsAtOnceAndThenEveryHalfHour()
    {
        TurnOn();
        Assert.Equal([AutomaticTrigger.SwitchedOn], _host.Runs);

        Advance(TimeSpan.FromMinutes(29));
        Assert.Single(_host.Runs);
        Advance(TimeSpan.FromMinutes(1));

        Assert.Equal([AutomaticTrigger.SwitchedOn, AutomaticTrigger.Timer], _host.Runs);
    }

    [Fact]
    public void TurningItOnWithOtherConditionsStartsOneRun()
    {
        _scheduler.ConditionsChanged(new NetworkConditions(), new PowerConditions(BatterySaver: true));

        _scheduler.Configure(true, new ConditionFlags(true, false, PauseOnBatterySaver: false));
        _host.Complete();

        Assert.Equal([AutomaticTrigger.SwitchedOn], _host.Runs);
    }

    [Fact]
    public void TurningItOffStopsTheTimer()
    {
        TurnOn();

        _scheduler.Configure(enabled: false, new AppPreferences().ConditionFlags);
        Advance(TimeSpan.FromHours(3));

        Assert.Single(_host.Runs);
        Assert.Equal(0, _time.ActiveTimers);
    }

    /// <summary>With the tray gone there would be nothing left to resume it with.</summary>
    [Fact]
    public void TurningItOffStopsAPausedRun()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.Pause();

        _scheduler.Configure(false, new AppPreferences().ConditionFlags);

        Assert.True(_host.Token.IsCancellationRequested);
    }

    /// <summary>Someone who switches it off and on again wants it to try now.</summary>
    [Fact]
    public void TurningItOnAgainForgetsTheBackOff()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _host.Fail(BackupCoordinator.GoogleUnreachable);

        _scheduler.Configure(false, new AppPreferences().ConditionFlags);
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);

        Assert.Equal([AutomaticTrigger.SwitchedOn, AutomaticTrigger.SwitchedOn], _host.Runs);
    }

    /// <summary>A large copy raises many changes; one run follows, twenty seconds after the last.</summary>
    [Fact]
    public void ChangesInAFolderSettleIntoOneRun()
    {
        TurnOn();

        _scheduler.FolderChanged();
        Advance(TimeSpan.FromSeconds(19));
        _scheduler.FolderChanged();
        Advance(TimeSpan.FromSeconds(19));
        Assert.Single(_host.Runs);
        Advance(TimeSpan.FromSeconds(1));

        Assert.Equal([AutomaticTrigger.SwitchedOn, AutomaticTrigger.FolderChange], _host.Runs);
    }

    [Fact]
    public void ARunFollowsThirtySecondsAfterWaking()
    {
        TurnOn();

        _scheduler.Woke();
        Advance(TimeSpan.FromSeconds(30));

        Assert.Equal(AutomaticTrigger.Wake, _host.Runs[^1]);
    }

    /// <summary>A manual backup, an import, a sign-in, Replicate or an update: the run waits for it to end.</summary>
    [Fact]
    public void ARunNeverStartsWhileTheAppIsBusy()
    {
        _host.Busy = true;
        TurnOn();
        Advance(TimeSpan.FromHours(1));
        Assert.Empty(_host.Runs);

        _host.Busy = false;
        _scheduler.Idle();

        Assert.Single(_host.Runs);
    }

    [Fact]
    public void AChangeDuringARunIsRunAfterIt()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.FolderChanged();
        Advance(TimeSpan.FromSeconds(20));
        Assert.Single(_host.Runs);

        _host.Complete();

        Assert.Equal([AutomaticTrigger.SwitchedOn, AutomaticTrigger.FolderChange], _host.Runs);
    }

    /// <summary>A half hour passing during a long run is not a reason for a second one.</summary>
    [Fact]
    public void TheTimerDoesNotQueueBehindARun()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        Advance(TimeSpan.FromMinutes(31));

        _host.Complete();

        Assert.Single(_host.Runs);
    }

    [Fact]
    public void ARunWaitsWhileConditionsHoldAndStartsWhenTheyClear()
    {
        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());
        TurnOn();
        Advance(TimeSpan.FromHours(2));
        Assert.Empty(_host.Runs);
        Assert.Equal(WaitReason.MeteredNetwork, _scheduler.Status.Waiting);

        _scheduler.ConditionsChanged(new NetworkConditions(), new PowerConditions());
        Assert.Null(_scheduler.Status.Waiting);
        Advance(AutomaticScheduler.ConditionsSettle);

        Assert.Single(_host.Runs);
    }

    /// <summary>A network that comes and goes must not start a run each time it comes.</summary>
    [Fact]
    public void AFlappingNetworkStartsNothingUntilItHolds()
    {
        TurnOn();

        for (var second = 0; second < 30; second++)
        {
            _scheduler.ConditionsChanged(new NetworkConditions(Online: false), new PowerConditions());
            Advance(TimeSpan.FromSeconds(1));
            _scheduler.ConditionsChanged(new NetworkConditions(), new PowerConditions());
            _host.Complete();
            Advance(TimeSpan.FromSeconds(1));
        }
        Assert.Single(_host.Runs);
        Advance(AutomaticScheduler.ConditionsSettle);

        Assert.Equal([AutomaticTrigger.SwitchedOn, AutomaticTrigger.ConditionsCleared], _host.Runs);
    }

    [Fact]
    public void ARunningBackupIsHeldAndReleasedWithTheConditions()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);

        _scheduler.ConditionsChanged(new NetworkConditions(Online: false), new PowerConditions());
        Assert.True(_host.Held);
        _scheduler.ConditionsChanged(new NetworkConditions(), new PowerConditions());

        Assert.False(_host.Held);
    }

    /// <summary>Settings changed while waiting take effect at once.</summary>
    [Fact]
    public void SwitchingAConditionOffReleasesTheRun()
    {
        _scheduler.ConditionsChanged(new NetworkConditions(), new PowerConditions(BatterySaver: true));
        TurnOn();
        Assert.Empty(_host.Runs);

        _scheduler.Configure(true, new ConditionFlags(true, false, PauseOnBatterySaver: false));

        Assert.Single(_host.Runs);
    }

    [Fact]
    public void APauseOfTheirOwnOutlastsTheConditions()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.Pause();
        Assert.True(_host.Held);

        _scheduler.ConditionsChanged(new NetworkConditions(Online: false), new PowerConditions());
        _scheduler.ConditionsChanged(new NetworkConditions(), new PowerConditions());
        Assert.True(_host.Held);

        _scheduler.Resume();
        Assert.False(_host.Held);
    }

    [Fact]
    public void PausedBackupsDoNotStartUntilResumed()
    {
        TurnOn();
        _scheduler.Pause();

        _scheduler.FolderChanged();
        Advance(TimeSpan.FromHours(2));
        Assert.Single(_host.Runs);
        Assert.True(_scheduler.Status.UserPaused);
        _scheduler.Resume();

        Assert.Equal(2, _host.Runs.Count);
    }

    /// <summary>The Mac's "Back Up Now runs anyway".</summary>
    [Fact]
    public void BackUpNowLetsAHeldRunGoOnDespiteTheConditions()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());

        _scheduler.BackUpNow();
        Assert.False(_host.Held);
        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions(OnBattery: true));

        Assert.False(_host.Held);
    }

    /// <summary>"Back Up Now runs anyway" is about sparing a network or a battery; with no network there is nothing
    /// to run on, and every batch would be counted as failed.</summary>
    [Fact]
    public void NoOverrideCarriesARunOffline()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());
        _scheduler.BackUpNow();

        _scheduler.ConditionsChanged(new NetworkConditions(Online: false), new PowerConditions());
        Assert.True(_host.Held);
        Assert.Equal(WaitReason.Offline, _scheduler.Status.Waiting);
        _scheduler.BackUpNow();
        Assert.True(_host.Held);
        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());

        Assert.False(_host.Held);
    }

    /// <summary>An override is for the run it was pressed on.</summary>
    [Fact]
    public void TheNextRunIsHeldAgain()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());
        _scheduler.BackUpNow();
        _host.Complete();
        _scheduler.ConditionsChanged(new NetworkConditions(), new PowerConditions());
        Advance(TimeSpan.FromMinutes(30));
        Assert.Equal(2, _host.Runs.Count);

        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());

        Assert.True(_host.Held);
    }

    /// <summary>Pause then Resume changes nothing about what holds a run.</summary>
    [Fact]
    public void ResumingFromTheWindowWithNothingBlockingIsNotAnOverride()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.Pause();

        _scheduler.ResumeFromWindow();
        Assert.False(_host.Held);
        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());

        Assert.True(_host.Held);
    }

    [Fact]
    public void ResumingFromTheWindowWhileAConditionHoldsGoesOnAnyway()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());
        _scheduler.Pause();

        _scheduler.ResumeFromWindow();

        Assert.False(_host.Held);
        Assert.False(_scheduler.Status.UserPaused);
    }

    [Fact]
    public void ResumingDoesNotReleaseARunAConditionStillHolds()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.Pause();
        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());

        _scheduler.Resume();

        Assert.True(_host.Held);
    }

    [Fact]
    public void TurningItOffStopsARunAConditionHolds()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());

        _scheduler.Configure(false, new AppPreferences().ConditionFlags);

        Assert.True(_host.Token.IsCancellationRequested);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void StoppingARunDropsWhatWasQueuedBehindIt(bool forAnUpdate)
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.FolderChanged();
        Advance(AutomaticScheduler.FolderSettle);

        if (forAnUpdate) _ = _scheduler.StopAsync();
        else _scheduler.Cancel();
        _host.Complete();

        Assert.Single(_host.Runs);
    }

    /// <summary>The app may have been asked to do something else while the folders were being looked for.</summary>
    [Fact]
    public void ARunThatFindsTheAppBusyOnceReadyWaitsItsTurn()
    {
        _host.SlowPrepare = true;
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);

        _host.Busy = true;
        _host.Prepared();
        Assert.Empty(_host.Runs);
        _host.SlowPrepare = false;
        _host.Busy = false;
        _scheduler.Idle();

        Assert.Equal([AutomaticTrigger.SwitchedOn], _host.Runs);
    }

    /// <summary>There is nothing to hold yet, so it does not start.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void APauseOrAConditionWhileARunGetsReadyKeepsItFromStarting(bool paused)
    {
        _host.SlowPrepare = true;
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);

        if (paused) _scheduler.Pause();
        else _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());
        _host.Prepared();
        Assert.Empty(_host.Runs);
        _host.SlowPrepare = false;
        if (paused) _scheduler.Resume();
        else
        {
            _scheduler.ConditionsChanged(new NetworkConditions(), new PowerConditions());
            Advance(AutomaticScheduler.ConditionsSettle);
        }

        Assert.Single(_host.Runs);
    }

    [Fact]
    public void CancelStopsTheRunAndLiftsThePause()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _scheduler.Pause();

        _scheduler.Cancel();

        Assert.True(_host.Token.IsCancellationRequested);
        Assert.False(_scheduler.Status.UserPaused);
    }

    /// <summary>An update must not wait for ever behind automatic runs, nor go on while one is still ending.</summary>
    [Fact]
    public async Task StoppingWaitsForTheRunToEnd()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);

        var stopping = _scheduler.StopAsync();
        Assert.True(_host.Token.IsCancellationRequested);
        Assert.False(stopping.IsCompleted);
        _host.Complete();
        await stopping;

        Assert.False(_scheduler.Status.Running);
    }

    [Fact]
    public void FailuresBackOffLongerEachTimeAndAChangeDoesNotSkipTheWait()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _host.Fail(BackupCoordinator.GoogleUnreachable);

        _scheduler.FolderChanged();
        Advance(TimeSpan.FromSeconds(20));
        Assert.Single(_host.Runs);
        Advance(TimeSpan.FromSeconds(40));
        Assert.Equal(2, _host.Runs.Count);

        _host.Fail(BackupCoordinator.GoogleUnreachable);
        _scheduler.FolderChanged();
        Advance(TimeSpan.FromMinutes(4));
        Assert.Equal(2, _host.Runs.Count);
        Advance(TimeSpan.FromMinutes(1));
        Assert.Equal(3, _host.Runs.Count);
    }

    [Fact]
    public void ARunThatGoesWellEndsTheBackOff()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _host.Fail(BackupCoordinator.GoogleUnreachable);
        Advance(TimeSpan.FromMinutes(30));
        _host.Complete();

        _scheduler.FolderChanged();
        Advance(TimeSpan.FromSeconds(20));

        Assert.Equal(3, _host.Runs.Count);
    }

    /// <summary>Files Google keeps refusing must not be sent again every few seconds.</summary>
    [Fact]
    public void ARunThatOnlyFailsBacksOffToo()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _host.Complete(new AccountResult("one@example.com", new BackupSummary(0, 0, 2, false), null));

        _scheduler.FolderChanged();
        Advance(TimeSpan.FromSeconds(20));

        Assert.Single(_host.Runs);
    }

    [Fact]
    public void ARunThatThrowsBacksOff()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _host.Throw(new IOException("disk"));

        _scheduler.FolderChanged();
        Advance(TimeSpan.FromSeconds(20));
        Assert.Single(_host.Runs);
        Advance(TimeSpan.FromSeconds(40));

        Assert.Equal(2, _host.Runs.Count);
    }

    [Fact]
    public void ARefusedSignInLeavesThatAccountOutUntilItIsSignedInAgain()
    {
        IReadOnlyCollection<string>? saved = null;
        _scheduler.SignInStopsChanged += stops => saved = stops.ToList();
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _host.Complete(new AccountResult("one@example.com", null, BackupCoordinator.SignInNeedsAttention));
        Assert.Equal([Account], saved!);

        Advance(TimeSpan.FromMinutes(30));
        Assert.Equal([Account], _host.Skipped);
        _host.Complete();
        _scheduler.AccountSignIn(Account, needed: false);

        Assert.Empty(saved!);
        Assert.Empty(_host.Skipped);
        Assert.Equal(AutomaticTrigger.SignedIn, _host.Runs[^1]);
    }

    [Fact]
    public void AStopFromBeforeARestartStillHolds()
    {
        _scheduler.RestoreSignInStops([Account]);

        TurnOn();

        Assert.Equal([Account], _host.Skipped);
        Assert.True(_scheduler.Status.NeedsSignIn);
    }

    /// <summary>A run someone started says as much about a sign-in as an automatic one.</summary>
    [Fact]
    public void AManualRunUpdatesTheStopsAndEndsTheBackOff()
    {
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);
        _host.Fail(BackupCoordinator.GoogleUnreachable);

        _scheduler.ManualRunFinished([new AccountResult("one@example.com", new BackupSummary(1, 0, 0, false), null)]);
        _scheduler.FolderChanged();
        Advance(TimeSpan.FromSeconds(20));

        Assert.Equal(2, _host.Runs.Count);
    }

    /// <summary>No folders or no included account: nothing to do, and nothing to back off from.</summary>
    [Fact]
    public void NothingToRunIsNeitherAFailureNorARun()
    {
        var finished = 0;
        _scheduler.RunFinished += _ => finished++;
        _scheduler.Configure(true, new AppPreferences().ConditionFlags);

        _host.Nothing();

        Assert.Equal(0, finished);
        Assert.Null(_scheduler.Status.RetryAt);
    }

    // The timed choices under "When". The clock starts at 2026-12-01 12:00 UTC.

    private static readonly BackupSchedule ThreeHours = new(BackupEvery.ThreeHours);
    private static DateTimeOffset Today(int hour, int minute = 0) => new(2026, 12, 1, hour, minute, 0, TimeSpan.Zero);
    private static BackupSchedule DailyAt(int hour) => new(BackupEvery.Daily, hour * 60);

    private void Configure(BackupSchedule? schedule, bool enabled = true) =>
        _scheduler.Configure(enabled, new AppPreferences().ConditionFlags, schedule);

    /// <summary>Switched on with that schedule and no earlier run: an interval runs at once.</summary>
    private void TurnOnTimed(BackupSchedule schedule)
    {
        Configure(schedule);
        _host.Complete();
    }

    [Fact]
    public void ANewIntervalRunsAtOnceAndThenOnlyWhenItsTimeComes()
    {
        TurnOnTimed(ThreeHours);
        Assert.Equal([AutomaticTrigger.SwitchedOn], _host.Runs);
        Assert.Equal(Today(15), _scheduler.Status.NextRun);

        Advance(TimeSpan.FromHours(3) - TimeSpan.FromSeconds(1));
        Assert.Single(_host.Runs);
        Advance(TimeSpan.FromSeconds(1));

        Assert.Equal(2, _host.Runs.Count);
    }

    /// <summary>A time between two half hours: a timer aimed at it starts the run, not the half-hour look.</summary>
    [Fact]
    public void ATimedRunStartsAtItsTimeAndNotAtTheNextHalfHour()
    {
        Configure(new BackupSchedule(BackupEvery.Daily, 12 * 60 + 45));

        Advance(TimeSpan.FromMinutes(45) - TimeSpan.FromSeconds(1));
        Assert.Empty(_host.Runs);
        Advance(TimeSpan.FromSeconds(1));

        Assert.Equal([AutomaticTrigger.Scheduled], _host.Runs);
    }

    [Fact]
    public void ATimeOfDayAlreadyPassedTodayWaitsForTomorrow()
    {
        Configure(DailyAt(9));
        Advance(TimeSpan.FromHours(20));
        Assert.Empty(_host.Runs);
        Advance(TimeSpan.FromHours(1));

        Assert.Single(_host.Runs);
    }

    [Fact]
    public void AChangeInAFolderAWakeASignInOrAConditionClearingStartsNothingEarly()
    {
        Configure(DailyAt(18));

        _scheduler.FolderChanged();
        _scheduler.Woke();
        _scheduler.ConditionsChanged(new NetworkConditions(Online: false), new PowerConditions());
        _scheduler.ConditionsChanged(new NetworkConditions(), new PowerConditions());
        _scheduler.Request(AutomaticTrigger.SignedIn);
        _scheduler.Pause();
        _scheduler.Resume();
        Advance(TimeSpan.FromHours(5));

        Assert.Empty(_host.Runs);
    }

    [Fact]
    public void ADueRunHeldOffByAConditionStartsWhenItClears()
    {
        Configure(DailyAt(13));
        _scheduler.ConditionsChanged(new NetworkConditions(Metered: true), new PowerConditions());
        Advance(TimeSpan.FromHours(14));
        Assert.Empty(_host.Runs);

        _scheduler.ConditionsChanged(new NetworkConditions(), new PowerConditions());
        Advance(AutomaticScheduler.ConditionsSettle);

        Assert.Single(_host.Runs);
    }

    /// <summary>A timer does not count the time a PC was asleep.</summary>
    [Fact]
    public void ATimeSleptThroughIsOwedOnWaking()
    {
        Configure(DailyAt(13));
        _time.Jump(TimeSpan.FromHours(20));

        _scheduler.Woke();
        Advance(AutomaticScheduler.WakeDelay);

        Assert.Equal([AutomaticTrigger.Wake], _host.Runs);
    }

    [Fact]
    public void ATimeThatComesDuringARunIsRunAfterIt()
    {
        Configure(ThreeHours);
        Advance(TimeSpan.FromHours(4));
        Assert.Single(_host.Runs);

        _host.Complete();

        Assert.Equal([AutomaticTrigger.SwitchedOn, AutomaticTrigger.Scheduled], _host.Runs);
    }

    [Fact]
    public void ARunThatFindsNothingStillMovesTheTime()
    {
        Configure(ThreeHours);

        _host.Nothing();

        Assert.Equal(Today(15), _scheduler.Status.NextRun);
    }

    [Fact]
    public void ARunSomeoneStartedMovesNothing()
    {
        TurnOnTimed(ThreeHours);
        Advance(TimeSpan.FromHours(1));

        _scheduler.ManualRunFinished([new AccountResult("one@example.com", new BackupSummary(1, 0, 0, false), null)]);

        Assert.Equal(Today(15), _scheduler.Status.NextRun);
    }

    [Fact]
    public void ChangingWhenForgetsTheKeptTimeAndLetsTheRunningBackupFinish()
    {
        (DateTimeOffset? Last, DateTimeOffset? Next) kept = default;
        _scheduler.ScheduleMarksChanged += (last, next) => kept = (last, next);
        Configure(ThreeHours);

        Configure(DailyAt(18));

        Assert.False(_host.Token.IsCancellationRequested);
        Assert.Equal((Today(12), Today(18)), kept);
        _host.Complete();
        Assert.Single(_host.Runs);
    }

    [Fact]
    public void BackToThroughTheDayRunsAtOnceAndEveryHalfHourAgain()
    {
        Configure(DailyAt(18));

        Configure(new BackupSchedule());
        _host.Complete();
        Advance(TimeSpan.FromMinutes(30));

        Assert.Equal([AutomaticTrigger.SwitchedOn, AutomaticTrigger.Timer], _host.Runs);
        Assert.Null(_scheduler.Status.NextRun);
    }

    [Fact]
    public void TurningItOffForgetsTheKeptTimeAndStopsItsTimer()
    {
        (DateTimeOffset? Last, DateTimeOffset? Next) kept = default;
        _scheduler.ScheduleMarksChanged += (last, next) => kept = (last, next);
        TurnOnTimed(ThreeHours);

        Configure(ThreeHours, enabled: false);

        Assert.Equal((Today(12), null), kept);
        Assert.Equal(0, _time.ActiveTimers);
    }

    [Theory]
    [InlineData(9, true)]
    [InlineData(18, false)]
    public void TheKeptTimeSurvivesARestart(int slotHour, bool runsAtOnce)
    {
        // As saved before the restart: once a day, last run yesterday, the slot today.
        _scheduler.RestoreSchedule(DailyAt(slotHour), Today(slotHour).AddDays(-1), Today(slotHour));

        Configure(DailyAt(slotHour));

        Assert.Equal(runsAtOnce ? 1 : 0, _host.Runs.Count);
        _host.Complete();
        Advance(TimeSpan.FromHours(6));
        Assert.Single(_host.Runs);
    }

    [Fact]
    public void AFailedTimedRunIsTriedTwiceMoreAndThenWaitsForItsNextTime()
    {
        Configure(ThreeHours);
        _host.Fail(BackupCoordinator.GoogleUnreachable);
        Assert.NotNull(_scheduler.Status.RetryAt);
        Advance(TimeSpan.FromMinutes(1));
        _host.Fail(BackupCoordinator.GoogleUnreachable);
        Advance(TimeSpan.FromMinutes(5));
        Assert.Equal(3, _host.Runs.Count);

        _host.Fail(BackupCoordinator.GoogleUnreachable);
        Assert.Null(_scheduler.Status.RetryAt);
        Advance(TimeSpan.FromHours(2));
        Assert.Equal(3, _host.Runs.Count);
        Advance(TimeSpan.FromHours(1));

        Assert.Equal(4, _host.Runs.Count);
        // The next time has its own tries.
        _host.Fail(BackupCoordinator.GoogleUnreachable);
        Assert.NotNull(_scheduler.Status.RetryAt);
    }

    [Fact]
    public void AClockSetBackDoesNotHoldRunsLonger()
    {
        TurnOnTimed(ThreeHours);
        _time.Jump(TimeSpan.FromDays(-2));

        _scheduler.ClockChanged();

        // The last start is now in the future, so it counts as none.
        Assert.Equal(2, _host.Runs.Count);
    }

    /// <summary>As on Android: with nobody to back up to, the time is not used up.</summary>
    [Fact]
    public void ADueTimeStandsWhileNoAccountCanTakeARun()
    {
        _host.NoAccount = true;
        Configure(ThreeHours);
        Assert.Empty(_host.Runs);

        _host.NoAccount = false;
        _scheduler.Request(AutomaticTrigger.SignedIn);

        Assert.Equal([AutomaticTrigger.SignedIn], _host.Runs);
    }

    [Fact]
    public void ARunThatIsNoLongerDueOnceReadyDoesNotStart()
    {
        _host.SlowPrepare = true;
        Configure(new BackupSchedule());

        Configure(DailyAt(18));
        _host.Prepared();

        Assert.Empty(_host.Runs);
    }

    [Theory]
    [InlineData(true, 12)]
    [InlineData(false, 15)]
    public void OnlyAnUpdateLeavesTheTimedRunItStopsStillDue(bool forAnUpdate, int nextHour)
    {
        (DateTimeOffset? Last, DateTimeOffset? Next) kept = default;
        _scheduler.ScheduleMarksChanged += (last, next) => kept = (last, next);
        Configure(ThreeHours);

        _ = _scheduler.StopAsync(stillDue: forAnUpdate);
        _host.Complete();

        Assert.Equal(Today(nextHour), kept.Next);
    }

    /// <summary>Wired to the file as the window wires it: a manual run, an automatic one, an update stopping it and
    /// the schedule's own times all have something to save.</summary>
    [Fact]
    public void NothingTheSchedulerRemembersIsWrittenOverUnreadableSettings()
    {
        var root = Directory.CreateTempSubdirectory("marks-").FullName;
        try
        {
            var path = Path.Combine(root, "settings.json");
            File.WriteAllText(path, "{ not json");
            var file = new PreferencesFile(path);
            var preferences = file.Load();
            var told = 0;
            _scheduler.SignInStopsChanged += stops =>
            {
                told++;
                preferences.AccountsNeedingSignIn = [.. stops];
                file.Save(preferences);
            };
            _scheduler.ScheduleMarksChanged += (lastStart, nextRun) =>
            {
                told++;
                preferences.LastAutomaticStart = lastStart;
                preferences.NextScheduledRun = nextRun;
                file.SaveUpdateState(preferences);
            };

            _scheduler.ManualRunFinished([new("one@example.com", null, BackupCoordinator.SignInNeedsAttention)]);
            Configure(ThreeHours);
            _host.Complete(new AccountResult("two@example.com", null, BackupCoordinator.SignInNeedsAttention));
            _time.Advance(TimeSpan.FromHours(3));
            _ = _scheduler.StopAsync(stillDue: true);
            _host.Complete();

            Assert.True(told >= 4, $"Only {told} things were there to save.");
            Assert.Equal("{ not json", File.ReadAllText(path));
        }
        finally { Directory.Delete(root, recursive: true); }
    }

    private sealed class Host : IAutomaticHost
    {
        private TaskCompletionSource<IReadOnlyList<AccountResult>?>? _run;
        private TaskCompletionSource? _preparing;

        public bool Busy { get; set; }
        public bool Held { get; private set; }
        public bool EndWhenCanceled { get; set; }
        public List<AutomaticTrigger> Runs { get; } = [];
        public IReadOnlyCollection<string> Skipped { get; private set; } = [];
        public CancellationToken Token { get; private set; }

        public bool SlowPrepare { get; set; }
        public bool NoAccount { get; set; }

        public bool HasAccount(IReadOnlyCollection<string> skippedAccounts) => !NoAccount;

        public Task PrepareAsync(CancellationToken ct)
        {
            if (!SlowPrepare) return Task.CompletedTask;
            _preparing = new TaskCompletionSource();
            return _preparing.Task;
        }

        public void Prepared() => _preparing?.SetResult();

        public Task<IReadOnlyList<AccountResult>?> RunAsync(AutomaticTrigger trigger,
            IReadOnlyCollection<string> skippedAccounts, CancellationToken ct)
        {
            Assert.True(_run is null, "A second run started while one was going.");
            Runs.Add(trigger);
            Skipped = skippedAccounts.ToList();
            Token = ct;
            Held = false;
            _run = new TaskCompletionSource<IReadOnlyList<AccountResult>?>();
            if (EndWhenCanceled) ct.Register(() => End()?.SetCanceled(ct));
            return _run.Task;
        }

        public void HoldRun() => Held = true;
        public void ReleaseRun() => Held = false;

        private TaskCompletionSource<IReadOnlyList<AccountResult>?>? End()
        {
            var run = _run;
            _run = null;
            return run;
        }

        public void Complete(params AccountResult[] results)
        {
            if (results.Length == 0) results = [new AccountResult("two@example.com", new BackupSummary(0, 0, 0, false), null)];
            End()?.SetResult(results);
        }

        public void Fail(string error) => Complete(new AccountResult("two@example.com", null, error));
        public void Throw(Exception error) => End()?.SetException(error);
        public void Nothing() => End()?.SetResult(null);
    }
}
