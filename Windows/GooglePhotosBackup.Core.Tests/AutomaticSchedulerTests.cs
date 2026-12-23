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
