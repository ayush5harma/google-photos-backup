namespace GooglePhotosBackup.Core;

public enum AutomaticTrigger { SwitchedOn, Timer, FolderChange, Wake, ConditionsCleared, SignedIn, Resumed, Scheduled }

/// <summary>What the app does for the scheduler. Every member is used from the scheduler's thread.</summary>
public interface IAutomaticHost
{
    /// <summary>Something an automatic run must not join: a backup, an import, a sign-in or check, Replicate, an update
    /// being installed.</summary>
    bool Busy { get; }

    /// <summary>What a run needs that can take a while, such as looking for folders on a network share. The scheduler
    /// asks again afterwards whether it may still start.</summary>
    Task PrepareAsync(CancellationToken ct);

    /// <summary>A backup by the same path as a manual one, leaving out the accounts in
    /// <paramref name="skippedAccounts"/> (<see cref="AccountStore.Reference"/>). Null when there was nothing to run.
    /// </summary>
    Task<IReadOnlyList<AccountResult>?> RunAsync(AutomaticTrigger trigger, IReadOnlyCollection<string> skippedAccounts,
        CancellationToken ct);

    /// <summary>Holds the run at its next batch, or lets it go on.</summary>
    void HoldRun();
    void ReleaseRun();

    /// <summary>Whether there is anyone to back up to. Asked of a timed run, whose time is kept until there is.
    /// </summary>
    bool HasAccount(IReadOnlyCollection<string> skippedAccounts);
}

public sealed record AutomaticStatus(bool Enabled, bool Running, bool UserPaused, WaitReason? Waiting,
    DateTimeOffset? RetryAt, bool NeedsSignIn, bool Timed = false, DateTimeOffset? NextRun = null);

/// <summary>
/// Decides when an automatic backup runs: the Mac's triggers (launch or switching them on, every half hour, a change in what is backed up,
/// after waking, when a condition clears, after sign-in), one run at a time, never while the app is busy with anything
/// else, not while conditions hold, and with a growing wait after failures. With a timed <see cref="BackupSchedule"/>
/// every trigger starts a run only when one is due.
/// <para>One thread owns it: call it there. Timers come back to it through <c>post</c>; only
/// <see cref="FolderChanged"/> may be called from anywhere.</para>
/// </summary>
public sealed class AutomaticScheduler(IAutomaticHost host, TimeProvider time, Action<Action> post) : IDisposable
{
    public static readonly TimeSpan Interval = TimeSpan.FromMinutes(30);
    public static readonly TimeSpan FolderSettle = TimeSpan.FromSeconds(20);
    public static readonly TimeSpan WakeDelay = TimeSpan.FromSeconds(30);
    /// <summary>How long conditions have to stay clear before they are a reason to start.</summary>
    public static readonly TimeSpan ConditionsSettle = TimeSpan.FromSeconds(10);

    /// <summary>The wait after the first failure, the second, and so on; the last repeats.</summary>
    public static readonly IReadOnlyList<TimeSpan> Backoff =
    [
        TimeSpan.FromMinutes(1), TimeSpan.FromMinutes(5), TimeSpan.FromMinutes(15), TimeSpan.FromMinutes(30),
        TimeSpan.FromHours(1), TimeSpan.FromHours(2)
    ];

    /// <summary>How often a timed run that fails is tried before it waits for its next time; the Android app's number
    /// (AutomaticPolicy.retryFailure, read 2026-12-28).</summary>
    public const int TimedAttempts = 3;

    private readonly HashSet<string> _signInStops = new(StringComparer.Ordinal);
    private NetworkConditions _network = new();
    private PowerConditions _power = new();
    private ConditionFlags _flags = new(true, false, true);
    private ITimer? _interval;
    private ITimer? _folder;
    private ITimer? _wake;
    private ITimer? _retry;
    private ITimer? _clear;
    private ITimer? _due;
    private BackupSchedule _schedule = new();
    private DateTimeOffset? _lastStart;
    private DateTimeOffset? _nextRun;
    private DateTimeOffset? _startedAt;
    private int _attempt;
    private bool _retrying;
    private AutomaticTrigger? _wanted;
    private CancellationTokenSource? _run;
    private TaskCompletionSource? _ended;
    private bool _enabled;
    private bool _userPaused;
    private bool _held;
    private bool _overridden;
    private int _failures;
    private DateTimeOffset _notBefore = DateTimeOffset.MinValue;

    /// <summary><see cref="Status"/> changed.</summary>
    public event Action? Changed;
    /// <summary>The accounts to persist as needing sign-in.</summary>
    public event Action<IReadOnlyCollection<string>>? SignInStopsChanged;
    /// <summary>An automatic run ended, with its results.</summary>
    public event Action<IReadOnlyList<AccountResult>>? RunFinished;

    public AutomaticStatus Status => new(_enabled, _run is not null, _userPaused,
        Holding(),
        // A timed run that has had its tries waits for its next time, not for the back-off.
        _notBefore > time.GetUtcNow() && (!_schedule.Timed || _wanted is not null) ? _notBefore : null,
        _signInStops.Count > 0,
        _schedule.Timed,
        _nextRun > time.GetUtcNow() ? _nextRun : null);

    private WaitReason? Blocking() => ConditionsEvaluator.Blocking(_network, _power, _flags);

    /// <summary>What holds the run in progress. "Run anyway" lifts every reason but having no network.</summary>
    private WaitReason? Holding() =>
        Blocking() is { } reason && (!_overridden || reason == WaitReason.Offline) ? reason : null;

    public void RestoreSignInStops(IEnumerable<string> accounts) => _signInStops.UnionWith(accounts);

    /// <summary>The last automatic start and the time kept, to persist.</summary>
    public event Action<DateTimeOffset?, DateTimeOffset?>? ScheduleMarksChanged;

    /// <summary>What was saved before a restart. Before <see cref="Configure"/>.</summary>
    public void RestoreSchedule(BackupSchedule schedule, DateTimeOffset? lastStart, DateTimeOffset? nextRun) =>
        (_schedule, _lastStart, _nextRun) = (schedule, lastStart, nextRun);

    /// <summary>The clock or the time zone was changed: a time still to come is worked out again.</summary>
    public void ClockChanged()
    {
        if (!_enabled || !_schedule.Timed) return;
        Arm();
        Request(AutomaticTrigger.Scheduled);
        Changed?.Invoke();
    }

    /// <summary>The settings as they now stand. A null <paramref name="schedule"/> leaves it as it is.</summary>
    public void Configure(bool enabled, ConditionFlags flags, BackupSchedule? schedule = null)
    {
        var turnedOn = enabled && !_enabled;
        var turnedOff = !enabled && _enabled;
        var rescheduled = schedule is not null && schedule != _schedule;
        _enabled = enabled;
        if (rescheduled) (_schedule, _retrying) = (schedule!, false);
        // The time kept belongs to the schedule it was worked out under, and to automatic backups being on. A run in
        // progress is the last start the new one counts from.
        if (rescheduled || !enabled) Keep(rescheduled ? _startedAt ?? _lastStart : _lastStart, null);
        // Switching on asks for its own run below; a condition cleared by the same change would ask for a second.
        if (turnedOn) _flags = flags;
        else Reconsider(() => _flags = flags, settle: false);
        if (turnedOn)
        {
            _wanted = null;
            _retrying = false;
            ClearBackOff();
            _interval = time.CreateTimer(_ => post(() => Request(AutomaticTrigger.Timer)), null, Interval, Interval);
            _folder = time.CreateTimer(_ => post(() => Request(AutomaticTrigger.FolderChange)), null,
                Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
            _wake = time.CreateTimer(_ => post(() => Request(AutomaticTrigger.Wake)), null,
                Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
            _retry = time.CreateTimer(_ => post(TryStart), null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
            _clear = time.CreateTimer(_ => post(() => Request(AutomaticTrigger.ConditionsCleared)), null,
                Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
            _due = time.CreateTimer(_ => post(() => Request(AutomaticTrigger.Scheduled)), null,
                Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
            Request(AutomaticTrigger.SwitchedOn);
        }
        else if (rescheduled && enabled) Request(AutomaticTrigger.SwitchedOn);
        if (turnedOff)
        {
            DisposeTimers();
            _wanted = null;
            // A run that is moving finishes; one that is waiting would wait with nothing left to release it.
            if (_held || _userPaused) Cancel();
            _userPaused = false;
        }
        Arm();
        Changed?.Invoke();
    }

    public void Request(AutomaticTrigger trigger)
    {
        if (!_enabled) return;
        // A half hour that passes during a run is not a reason for another one.
        if (_run is not null && trigger == AutomaticTrigger.Timer) return;
        _wanted ??= trigger;
        TryStart();
    }

    /// <summary>Any thread, as often as the watcher likes: the run follows <see cref="FolderSettle"/> after the last.
    /// </summary>
    public void FolderChanged() => _folder?.Change(FolderSettle, Timeout.InfiniteTimeSpan);

    public void Woke() => _wake?.Change(WakeDelay, Timeout.InfiniteTimeSpan);

    /// <summary>The app finished something else: a run that was wanted may start now.</summary>
    public void Idle()
    {
        if (_wanted is not null && _run is null) post(TryStart);
    }

    public void ConditionsChanged(NetworkConditions network, PowerConditions power)
    {
        var before = Status;
        Reconsider(() => (_network, _power) = (network, power), settle: true);
        if (Status != before) Changed?.Invoke();
    }

    /// <param name="settle">What Windows reports can flap; a setting someone changes does not.</param>
    private void Reconsider(Action change, bool settle)
    {
        var was = Blocking();
        change();
        var now = Blocking();
        if (now is not null) _clear?.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        if (_run is not null)
        {
            SetHeld(Holding() is not null);
            return;
        }
        if (was is null || now is not null) return;
        if (settle) _clear?.Change(ConditionsSettle, Timeout.InfiniteTimeSpan);
        else Request(AutomaticTrigger.ConditionsCleared);
    }

    private void SetHeld(bool held)
    {
        if (held == _held) return;
        _held = held;
        if (held) host.HoldRun();
        else if (!_userPaused) host.ReleaseRun();
    }

    /// <summary>Holds the run in progress and starts no other until <see cref="Resume"/>. Not remembered across a
    /// restart.</summary>
    public void Pause()
    {
        if (_userPaused) return;
        _userPaused = true;
        if (_run is not null) host.HoldRun();
        Changed?.Invoke();
    }

    public void Resume()
    {
        if (!_userPaused) return;
        _userPaused = false;
        if (_run is null) Request(AutomaticTrigger.Resumed);
        else if (!_held) host.ReleaseRun();
        Changed?.Invoke();
    }

    /// <summary>"Back up now" while an automatic run is waiting: it goes on, whatever the conditions, until it ends.
    /// Without a network it still waits.</summary>
    public void BackUpNow()
    {
        if (_run is null) return;
        _overridden = true;
        _userPaused = false;
        _held = Holding() is not null;
        if (_held) host.HoldRun();
        else host.ReleaseRun();
        Changed?.Invoke();
    }

    /// <summary>The window's Resume button. It lifts the pause; only where a condition would still hold the run is it
    /// also "run anyway", so that pausing and resuming leaves the conditions in force.</summary>
    public void ResumeFromWindow()
    {
        if (_run is not null && Blocking() is not null) BackUpNow();
        else Resume();
    }

    /// <summary>Stops the run in progress; what it confirmed is kept.</summary>
    public void Cancel()
    {
        _wanted = null;
        _userPaused = false;
        _run?.Cancel();
        Changed?.Invoke();
    }

    /// <summary>Cancels the run in progress and completes when it has ended, for an update or quitting.</summary>
    /// <param name="stillDue">For an update, after which the app opens again: a timed run it stops is owed, or it
    /// would wait up to a day for its next time.</param>
    public Task StopAsync(bool stillDue = false)
    {
        var ended = _ended?.Task ?? Task.CompletedTask;
        _wanted = null;
        if (stillDue && _schedule.Timed && _startedAt is not null) Keep(_lastStart, time.GetUtcNow());
        _run?.Cancel();
        return ended;
    }

    /// <summary>What a run someone started found out.</summary>
    public void ManualRunFinished(IReadOnlyList<AccountResult> results)
    {
        NoteSignIns(results);
        if (Succeeded(results)) ClearBackOff();
        Changed?.Invoke();
    }

    public void AccountSignIn(string account, bool needed)
    {
        if (needed ? !_signInStops.Add(account) : !_signInStops.Remove(account)) return;
        SignInStopsChanged?.Invoke(_signInStops);
        if (!needed)
        {
            ClearBackOff();
            Request(AutomaticTrigger.SignedIn);
        }
        Changed?.Invoke();
    }

    private void Keep(DateTimeOffset? lastStart, DateTimeOffset? nextRun)
    {
        if (lastStart == _lastStart && nextRun == _nextRun) return;
        (_lastStart, _nextRun) = (lastStart, nextRun);
        ScheduleMarksChanged?.Invoke(_lastStart, _nextRun);
    }

    /// <summary>Settles the time kept and aims a timer at it. Kept before anything asks whether a run is due: a time
    /// that has passed still counts only because it was kept.</summary>
    private void Arm()
    {
        var wait = Timeout.InfiniteTimeSpan;
        if (_enabled && _schedule.Timed)
        {
            var now = time.GetUtcNow();
            Keep(_lastStart, _schedule.Slot(now, _lastStart, _nextRun, time.LocalTimeZone));
            if (_nextRun > now) wait = _nextRun.Value - now;
        }
        _due?.Change(wait, Timeout.InfiniteTimeSpan);
    }

    private void TryStart()
    {
        if (!_enabled || _wanted is not { } trigger || _run is not null) return;
        Arm();
        // Before its time a timed schedule starts nothing, whatever asked.
        if (_schedule.Timed && _nextRun > time.GetUtcNow())
        {
            _wanted = null;
            return;
        }
        if (_userPaused || host.Busy || Blocking() is not null) return;
        var wait = _notBefore - time.GetUtcNow();
        if (wait > TimeSpan.Zero)
        {
            _retry?.Change(wait, Timeout.InfiniteTimeSpan);
            return;
        }
        _wanted = null;
        _ = RunAsync(trigger);
    }

    // No ConfigureAwait(false): what follows the run belongs on the owner's thread.
    private async Task RunAsync(AutomaticTrigger trigger)
    {
        using var cancellation = new CancellationTokenSource();
        var ended = new TaskCompletionSource();
        _run = cancellation;
        _ended = ended;
        _held = false;
        _overridden = false;
        Changed?.Invoke();
        IReadOnlyList<AccountResult>? results = null;
        var broke = false;
        var putOff = false;
        DateTimeOffset? started = null;
        try
        {
            await host.PrepareAsync(cancellation.Token);
            cancellation.Token.ThrowIfCancellationRequested();
            // What may have changed meanwhile has nothing running to act on, so the run does not start.
            putOff = host.Busy || _userPaused || Holding() is not null
                || (_schedule.Timed && _nextRun > time.GetUtcNow());
            if (!putOff && (!_schedule.Timed || host.HasAccount(_signInStops.ToList())))
            {
                _attempt = _retrying ? _attempt + 1 : 0;
                _retrying = false;
                _startedAt = started = time.GetUtcNow();
                // A timed run that finds nothing was this time's run all the same.
                if (_schedule.Timed)
                {
                    Keep(started, _schedule.After(started.Value, time.LocalTimeZone));
                    Arm();
                }
                results = await host.RunAsync(trigger, _signInStops.ToList(), cancellation.Token);
            }
        }
        catch (OperationCanceledException) { }
        // Whatever it was, the next try waits: an error that repeats at once must not spin.
        catch (Exception) { broke = true; }
        finally
        {
            _run = null;
            _ended = null;
            _held = false;
            _overridden = false;
            _startedAt = null;
        }
        if (putOff) _wanted ??= trigger;
        try
        {
            // Through the day a look that found nothing to run is not counted, as on Android.
            if (!_schedule.Timed && results is not null) Keep(started, null);
            if (results is not null) NoteSignIns(results);
            if (!cancellation.IsCancellationRequested)
            {
                if (broke || (results is not null && !Succeeded(results))) BackOff(started is not null);
                else if (results is not null) ClearBackOff();
            }
            if (results is not null) RunFinished?.Invoke(results);
            Changed?.Invoke();
        }
        finally { ended.SetResult(); }
        if (_wanted is not null) post(TryStart);
    }

    /// <summary>A refused sign-in is not a failure to wait out: that account is left out instead. A run that only
    /// failed items is one, or files Google keeps refusing would be sent again and again.</summary>
    private static bool Succeeded(IReadOnlyList<AccountResult> results) =>
        results.All(result => result.Error is null || result.Error == BackupCoordinator.SignInNeedsAttention)
        && (results.Sum(result => result.Summary?.Failed ?? 0) == 0
            || results.Sum(result => result.Summary?.Uploaded ?? 0) > 0);

    private void NoteSignIns(IReadOnlyList<AccountResult> results)
    {
        var changed = false;
        foreach (var result in results)
        {
            var account = AccountStore.Reference(result.AccountId);
            if (result.Error == BackupCoordinator.SignInNeedsAttention) changed |= _signInStops.Add(account);
            else if (result.Summary is { Canceled: false }) changed |= _signInStops.Remove(account);
        }
        if (changed) SignInStopsChanged?.Invoke(_signInStops);
    }

    private void BackOff(bool started)
    {
        _notBefore = time.GetUtcNow() + Backoff[Math.Min(_failures, Backoff.Count - 1)];
        _failures++;
        // The start moved the time on, so the same run is owed again, a few times only. One that never started left
        // its time where it was.
        if (_enabled && _schedule.Timed && started)
        {
            if (_attempt >= TimedAttempts - 1) return;
            _retrying = true;
            Keep(_lastStart, time.GetUtcNow());
        }
        // Kept wanted, so it is tried again when the wait is over rather than at the next half hour.
        _wanted ??= AutomaticTrigger.Timer;
    }

    private void ClearBackOff()
    {
        _failures = 0;
        _notBefore = DateTimeOffset.MinValue;
    }

    private void DisposeTimers()
    {
        _interval?.Dispose();
        _folder?.Dispose();
        _wake?.Dispose();
        _retry?.Dispose();
        _clear?.Dispose();
        _due?.Dispose();
        _interval = _folder = _wake = _retry = _clear = _due = null;
    }

    public void Dispose()
    {
        _enabled = false;
        DisposeTimers();
        _run?.Cancel();
    }
}
