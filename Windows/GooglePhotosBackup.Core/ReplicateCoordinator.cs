using System.Collections.Immutable;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace GooglePhotosBackup.Core;

/// <summary>What Replicate needs from the app. Read on the caller's thread only.</summary>
public interface IReplicateHost
{
    /// <summary>Signed in, in the order they were first added.</summary>
    IReadOnlyList<BackupAccount> Accounts { get; }
    bool HasCredential(string account);
    string? Credential(string account);
    bool IsIncluded(string account);
    string? ReferenceChoice { get; set; }
    /// <summary>Accounts whose "Replicate to this account" switch is off.</summary>
    IReadOnlySet<string> SwitchedOff { get; }
    void SetSwitchedOff(string account, bool off);
    /// <summary>Downloads and uploads at once in <c>replicate-apply</c>.</summary>
    int Threads { get; }
    /// <summary>What holds the accounts, as a noun phrase ("A backup"); null when nothing does.</summary>
    string? BusyWith { get; }
    /// <summary>A line with no address, album title or file name in it. <paramref name="record"/>: keep it in the
    /// activity history (a run that changes accounts, or a problem).</summary>
    void Log(string message, bool problem, bool record);
}

/// <summary>
/// Replicate (docs/REPLICATE.md): brings every other signed-in account in line with one reference account, the Mac's
/// ReplicateController. Preview reads and plans; Replicate applies one target at a time, then reads the target again
/// to say what is left and what the copied items cost in storage.
///
/// Call it from one thread (the window's). Its awaits keep that context on purpose, since the host reads settings the
/// window owns; the bridge's events arrive on other threads, so state changes under a lock and <see cref="Changed"/>
/// may be raised on any thread.
/// </summary>
public sealed class ReplicateCoordinator
{
    public const int RateLimitRetries = 3;
    private const int RequestTimeoutSeconds = 60;
    /// <summary>How long a Stop may take before the bridge is killed. Longer than a request's own timeout, so a hung
    /// album create still returns and reaches the ledger.</summary>
    public static readonly TimeSpan StopGrace = TimeSpan.FromSeconds(90);
    private const int FailureListLimit = 200;
    private const int FailedAlbumListLimit = 100;
    private const string NoResult =
        "The uploader ended without a result, so what it did is not known. Preview again to see what is left.";
    private const string RateLimitNotice = "Google kept asking the app to slow down, so Replicate stopped. Preview again "
        + "later; it continues where it left off.";
    private const string Unexpected = "Replicate stopped because of an unexpected problem. Preview again.";

    private readonly IReplicateHost _host;
    private readonly ReplicateStore _store;
    private readonly IBridgeClient _bridge;
    private readonly Func<DateTimeOffset> _now;
    private readonly Func<TimeSpan, CancellationToken, Task> _delay;
    private readonly object _gate = new();
    private readonly ReplicateRunState _state = new();
    private readonly ReplicateRateMeter _meter = new();
    private ImmutableDictionary<string, SnapshotReport> _reads = ImmutableDictionary<string, SnapshotReport>.Empty;
    private ImmutableDictionary<string, ReplicateTargetPlan> _plans = ImmutableDictionary<string, ReplicateTargetPlan>.Empty;
    private ImmutableDictionary<string, ReplicateTargetResult> _results = ImmutableDictionary<string, ReplicateTargetResult>.Empty;
    private ReplicateReadProgress? _reading;
    private ReplicateApplyProgress? _applying;
    private string? _notice;
    /// <summary>The reference the plan on screen was made against.</summary>
    private string? _plannedReference;
    private CancellationTokenSource? _stop;

    public ReplicateCoordinator(IReplicateHost host, ReplicateStore store, IBridgeClient bridge,
        Func<DateTimeOffset>? now = null, Func<TimeSpan, CancellationToken, Task>? delay = null)
    {
        _host = host;
        _store = store;
        _bridge = bridge;
        _now = now ?? (() => DateTimeOffset.Now);
        _delay = delay ?? Task.Delay;
    }

    public event Action? Changed;

    public bool IsRunning { get { lock (_gate) return _state.IsRunning; } }

    public ReplicateScreen Screen
    {
        get
        {
            var eligibility = Eligibility();
            var busy = _host.BusyWith;
            var accounts = _host.Accounts.ToList();
            var off = _host.SwitchedOff.ToImmutableHashSet();
            lock (_gate)
            {
                return new ReplicateScreen
                {
                    Accounts = accounts,
                    Eligibility = eligibility,
                    SwitchedOff = off,
                    Phase = _state.Phase,
                    Reads = _reads,
                    Plans = _plans,
                    Results = _results,
                    Reading = _reading,
                    Applying = _applying,
                    Notice = _notice,
                    BusyNotice = busy is null ? null : ReplicateText.Busy(busy),
                    IsRunning = _state.IsRunning,
                    CanPreview = !_state.IsRunning && busy is null && eligibility.Blocked is null,
                    CanReplicate = _state.Phase == ReplicatePhase.Planned && busy is null && HasWork(eligibility),
                    ConfirmedRemovals = _plans.Keys.Where(_state.ConfirmsRemovals).ToImmutableHashSet(),
                    ConfirmedTitleFills = _plans.Keys.Where(_state.ConfirmsTitleFills).ToImmutableHashSet()
                };
            }
        }
    }

    private ReplicateEligibility Eligibility() => ReplicateEligibility.Evaluate(_host.Accounts, _host.HasCredential,
        _host.IsIncluded, _host.ReferenceChoice, _host.SwitchedOff);

    private bool HasWork(ReplicateEligibility eligibility) =>
        eligibility.Targets.Any(target => _plans.TryGetValue(target.Id, out var plan) && plan.HasWork);

    private void Change(Action change)
    {
        lock (_gate) change();
        Changed?.Invoke();
    }

    // Choosing

    /// <summary>Not while running: a run holds the targets it began with.</summary>
    public void SetTarget(string account, bool on)
    {
        if (IsRunning) return;
        _host.SetSwitchedOff(account, !on);
        Changed?.Invoke();
    }

    /// <summary>The account the others follow. A plan made for another reference is dropped.</summary>
    public void ChooseReference(string account)
    {
        if (IsRunning || _host.Accounts.All(known => known.Id != account) || Eligibility().Reference?.Id == account) return;
        _host.ReferenceChoice = account;
        ResetPage();
    }

    /// <summary>Accounts changed outside a run: a plan made against another reference describes nothing.</summary>
    public void AccountsChanged()
    {
        if (!IsRunning && _plannedReference is { } reference && Eligibility().Reference?.Id != reference) ResetPage();
        else Changed?.Invoke();
    }

    /// <summary>Something else is about to write to the accounts, so the plan on screen no longer describes them: the
    /// bridge only compares it with the snapshots it was made from, and would create again an album a backup has
    /// since made. A finished run's result stays.</summary>
    public void DiscardPlan(string notice)
    {
        lock (_gate) if (_state.Phase != ReplicatePhase.Planned) return;
        ResetPage();
        Change(() => _notice = notice);
    }

    /// <summary>An account was removed: its ledgers lose their titles (<see cref="ReplicateStore.StripLedgers"/>),
    /// and any plan on screen may name it, so the page starts over, which deletes its snapshots and plans.</summary>
    public ReplicateLedgerFate ForgetAccount(string account)
    {
        if (IsRunning) return ReplicateLedgerFate.None;
        var fate = _store.StripLedgers(account, _host.Accounts.Select(known => known.Id));
        ResetPage();
        return fate;
    }

    /// <summary>The sheet's confirming action. <paramref name="seen"/> is the plan the sheet listed: a confirmation
    /// never reaches another one.</summary>
    public void ConfirmRemovals(string target, ReplicateTargetPlan seen) => Change(() =>
    {
        if (IsShown(target, seen) && !seen.RemovalsUnlisted) _state.ConfirmRemovals(target);
    });

    public void WithdrawRemovals(string target) => Change(() => _state.WithdrawRemovals(target));

    /// <summary>This target's albums matched by title are filled in this run. Never when the albums could not be
    /// listed, since then no title was shown.</summary>
    public void ConfirmTitleFills(string target, ReplicateTargetPlan seen) => Change(() =>
    {
        if (IsShown(target, seen) && !seen.AlbumsUnlisted) _state.ConfirmTitleFills(target);
    });

    public void WithdrawTitleFills(string target) => Change(() => _state.WithdrawTitleFills(target));

    private bool IsShown(string target, ReplicateTargetPlan plan) =>
        _plans.TryGetValue(target, out var current) && ReferenceEquals(current, plan);

    private void ResetPage() => Change(() =>
    {
        ClearRun();
        _notice = null;
        _state.Reset();
        _plannedReference = null;
        _store.FinishRun();
    });

    private void ClearRun()
    {
        _reads = _reads.Clear();
        _plans = _plans.Clear();
        _results = _results.Clear();
        _reading = null;
        _applying = null;
    }

    // Stop and leftovers

    /// <summary>The bridge finishes what Google confirmed and ends. A stopped run is started again with Preview,
    /// which plans against the ledger the bridge kept.</summary>
    public void Stop()
    {
        if (IsRunning) _stop?.Cancel();
    }

    /// <summary>Files a run left behind (a quit or crash between Preview and Replicate). A plan on screen is kept,
    /// unless the app is closing, which ends it.</summary>
    public void DiscardLeftovers(bool atQuit = false)
    {
        lock (_gate)
        {
            if (!atQuit && (_state.IsRunning || _state.Phase == ReplicatePhase.Planned)) return;
        }
        if (_store.HasRunFiles) _store.FinishRun();
    }

    // Preview

    /// <summary>An account in this run. A class, not a record: a record's generated text would print the credential.
    /// </summary>
    private sealed class Party(BackupAccount account, string credential)
    {
        public string Id { get; } = account.Id;
        public string Title { get; } = account.Email;
        /// <summary>The address as a log line may carry it.</summary>
        public string Mask { get; } = ReplicateText.MaskEmail(account.Email);
        public string Credential { get; } = credential;
    }

    private sealed record Job(Party Reference, IReadOnlyList<Party> Targets);

    /// <summary>Ends a run; thrown only after the state has been settled.</summary>
    private sealed class Ended : Exception;

    /// <summary>Reads every account and plans each target. Changes nothing anywhere.</summary>
    public async Task PreviewAsync()
    {
        if (IsRunning) return;
        if (_host.BusyWith is { } busy)
        {
            Change(() => _notice = ReplicateText.Busy(busy));
            return;
        }
        var eligibility = Eligibility();
        if (eligibility.Blocked is { } blocked || eligibility.Reference is not { } reference
            || _host.Credential(reference.Id) is not { } referenceCredential)
        {
            Change(() => _notice = ReplicateText.Blocked(eligibility.Blocked ?? ReplicateBlock.ReferenceSignedOut));
            return;
        }
        var targets = eligibility.Targets
            .Select(account => _host.Credential(account.Id) is { } credential ? new Party(account, credential) : null)
            .OfType<Party>().ToList();
        if (targets.Count == 0)
        {
            Change(() => _notice = ReplicateText.Blocked(ReplicateBlock.NoTarget));
            return;
        }
        var job = new Job(new Party(reference, referenceCredential), targets);
        var started = false;
        Change(() =>
        {
            if (!(started = _state.BeginReading())) return;
            ClearRun();
            _notice = null;
            _plannedReference = reference.Id;
        });
        if (started) await RunAsync(stop => PreviewStepsAsync(job, stop));
    }

    private async Task RunAsync(Func<CancellationToken, Task> steps)
    {
        using var stop = new CancellationTokenSource();
        _stop = stop;
        try
        {
            await steps(stop.Token);
        }
        catch (Ended) { }
        catch (Exception error) when (error is not OutOfMemoryException)
        {
            // Never leave a run that looks as if it were still going. The exception's own text is not logged: it
            // could quote what was being read.
            if (IsRunning) Finish(Unexpected, stopped: false);
        }
        finally
        {
            _stop = null;
        }
    }

    private async Task PreviewStepsAsync(Job job, CancellationToken stop)
    {
        _store.FinishRun();
        try
        {
            _store.Prepare();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Fail("Replicate could not prepare its folder. Check the disk and try again.", stop);
        }
        _host.Log($"Replicate preview started: reference {job.Reference.Mask}, {Targets(job.Targets.Count)}", false, false);

        var parties = new[] { job.Reference }.Concat(job.Targets).ToList();
        for (var offset = 0; offset < parties.Count; offset++)
        {
            ThrowIfStopped(stop);
            var party = parties[offset];
            Change(() => _reading = new ReplicateReadProgress(false, party.Title, offset == 0, offset + 1, parties.Count));
            var report = await ReadAccountAsync(party, stop);
            Change(() => _reads = _reads.SetItem(party.Id, report));
            if (!report.Complete)
                _host.Log($"Replicate read of {party.Mask} was incomplete; its removal list is marked for a close look", false, false);
        }

        for (var offset = 0; offset < job.Targets.Count; offset++)
        {
            ThrowIfStopped(stop);
            var party = job.Targets[offset];
            Change(() => _reading = new ReplicateReadProgress(true, party.Title, false, offset + 1, job.Targets.Count));
            var plan = await PlanTargetAsync(job, party, stop);
            ThrowIfStopped(stop);
            Change(() => _plans = _plans.SetItem(party.Id, plan));
            _host.Log(PlannedLine(party, plan), false, false);
        }
        Change(() =>
        {
            _reading = null;
            _state.Planned(_plans.ToDictionary(entry => entry.Key, entry => entry.Value.RemovalCount),
                _plans.ToDictionary(entry => entry.Key, entry => entry.Value.TitleMatchedIds));
        });
        _host.Log("Replicate preview finished", false, false);
    }

    private static string Targets(int count) => $"{count} target{(count == 1 ? "" : "s")}";

    /// <summary>Counts only: the titles are the person's own text and stay on the page.</summary>
    private static string PlannedLine(Party party, ReplicateTargetPlan plan)
    {
        static string Albums(int count) => $"{count} album{(count == 1 ? "" : "s")}";
        var line = $"Replicate planned {party.Mask}: {plan.Summary.Copy} to copy, "
            + $"{plan.Summary.Trash} removal{(plan.Summary.Trash == 1 ? "" : "s")}";
        if (plan.Alarm) line += ", alarm raised";
        if (plan.Held.Removals is not null) line += ", removals held back";
        if (plan.Held.AlbumCreate is not null) line += ", album creation held back";
        // The plan's own numbers stand in for a list that could not be read.
        if (Math.Max(plan.AlbumsHeldShared.Count, plan.Summary.AlbumsHeldShared) is var shared and > 0)
            line += $", {shared} shared album{(shared == 1 ? "" : "s")} left alone";
        if (Math.Max(plan.AlbumsHeldUntitled.Count, plan.Summary.AlbumsHeldUntitled) is var untitled and > 0)
            line += $", {Albums(untitled)} not created because an untitled album may be the same one";
        if (plan.AlbumsHeldUnknown.Count is var unknown and > 0)
            line += $", {Albums(unknown)} held for a reason this version does not know";
        if (plan.TitleMatchedIds.Count is var titles and > 0) line += $", {titles} matched by title awaiting confirmation";
        return line;
    }

    // Replicate

    /// <summary>What a run was told about one target when it began, so a later change to the page cannot reach it.
    /// </summary>
    private sealed record Confirmed(bool Removals, bool Titles);

    /// <summary>Applies the plan on screen.</summary>
    public async Task ReplicateAsync()
    {
        ReplicatePhase phase;
        string? planned;
        lock (_gate) (phase, planned) = (_state.Phase, _plannedReference);
        if (phase != ReplicatePhase.Planned) return;
        if (_host.BusyWith is { } busy)
        {
            Change(() => _notice = ReplicateText.Busy(busy));
            return;
        }
        var eligibility = Eligibility();
        if (eligibility.Reference is not { } reference || _host.Credential(reference.Id) is not { } referenceCredential)
        {
            Change(() => _notice = ReplicateText.Blocked(ReplicateBlock.ReferenceSignedOut));
            return;
        }
        if (reference.Id != planned)
        {
            ResetPage();
            Change(() => _notice = "The reference account changed since the preview, so nothing was changed. Preview again.");
            return;
        }
        var targets = new List<Party>();
        foreach (var account in eligibility.Targets)
        {
            if (!_plans.TryGetValue(account.Id, out var plan) || !plan.HasWork) continue;
            if (_host.Credential(account.Id) is not { } credential)
            {
                Change(() => _notice = $"{account.Email} has no sign-in any more. Preview again after signing in.");
                return;
            }
            targets.Add(new Party(account, credential));
        }
        if (targets.Count == 0) return;
        var job = new Job(new Party(reference, referenceCredential), targets);
        var threads = _host.Threads;
        var confirmed = new Dictionary<string, Confirmed>();
        var started = false;
        Change(() =>
        {
            foreach (var target in targets)
                confirmed[target.Id] = new Confirmed(_state.ConfirmsRemovals(target.Id), _state.ConfirmsTitleFills(target.Id));
            if (!(started = _state.BeginApplying())) return;
            _notice = null;
            _results = _results.Clear();
        });
        if (started) await RunAsync(stop => ApplyStepsAsync(job, confirmed, threads, stop));
    }

    private async Task ApplyStepsAsync(Job job, Dictionary<string, Confirmed> confirmed, int threads, CancellationToken stop)
    {
        _host.Log($"Replicate started: reference {job.Reference.Mask}, {Targets(job.Targets.Count)}, {threads} at a time", false, true);
        var copied = new Dictionary<string, HashSet<string>>();
        for (var offset = 0; offset < job.Targets.Count; offset++)
        {
            ThrowIfStopped(stop);
            var party = job.Targets[offset];
            // Accounts can change while a run goes: a target that is no longer one is not filled.
            if (!StillATarget(party.Id))
            {
                Change(() => _results = _results.SetItem(party.Id, new ReplicateTargetResult { LeftOutDuringRun = true }));
                _host.Log($"Replicate to {party.Mask}: left out during the run, so it was not changed", false, true);
                continue;
            }
            copied[party.Id] = [];
            await ApplyTargetAsync(job, party, offset, confirmed[party.Id], threads, copied[party.Id], stop);
        }

        // Read each target again and plan once more: what is left, and the storage the copied items are charged.
        Change(_state.BeginVerifying);
        for (var offset = 0; offset < job.Targets.Count; offset++)
        {
            var party = job.Targets[offset];
            if (_results.TryGetValue(party.Id, out var done) && done.LeftOutDuringRun) continue;
            ThrowIfStopped(stop);
            Change(() => _applying = new ReplicateApplyProgress(party.Title, offset + 1, job.Targets.Count, Verifying: true));
            var (read, plan) = await ReadAndPlanAsync(job, party, stop);
            var uploaded = copied.GetValueOrDefault(party.Id) ?? [];
            var path = _store.SnapshotPath(party.Id);
            var charge = await Task.Run(() => ReadCharge(path, uploaded, read.Complete));
            ThrowIfStopped(stop);
            Change(() => _results = _results.SetItem(party.Id, _results[party.Id] with { Left = plan.Summary, Charge = charge }));
            if (charge is not null)
                _host.Log($"Replicate to {party.Mask}: {charge.Found} of {charge.Copied} copied items found again, "
                    + $"{charge.Items} charged to storage" + (charge.Known ? "" : ", the rest not known"), !charge.Known, true);
        }
        Change(() =>
        {
            _applying = null;
            _state.Finish();
            _plannedReference = null;
        });
        _store.FinishRun();
        _host.Log("Replicate finished", false, true);
    }

    private async Task ApplyTargetAsync(Job job, Party party, int offset, Confirmed confirmed, int threads,
        HashSet<string> uploaded, CancellationToken stop)
    {
        ReplicateTargetPlan reviewed = _plans[party.Id];
        var confirm = confirmed.Removals;
        var removalsAttempted = false;
        // What the person saw and confirmed, by content key; a plan made again may only trash a subset of it.
        var confirmedTrash = reviewed.Removals.Trash.Select(entry => entry.Dedup).ToHashSet(StringComparer.Ordinal);
        var lapsed = false;
        var allowTitleFills = confirmed.Titles;
        var titlesLapsed = false;
        var width = threads;
        var retries = 0;
        // Everything the tries that ended in a hold did, so a retry adds to the counts instead of replacing them.
        var carried = new ReplicateTotals();
        var attempt = new ReplicateTotals();
        ReplicateTotals? done = null;
        var lowerBound = false;
        var nothingLeft = false;
        var leftOut = false;
        var failures = new List<ReplicateFailedItem>();
        var failedAlbums = new List<ReplicateFailedAlbum>();

        // What this target did so far, kept for the page whichever way it ends.
        void Record() => Change(() => _results = _results.SetItem(party.Id, new ReplicateTargetResult
        {
            Totals = nothingLeft ? carried : carried.Add(done ?? attempt),
            Failures = failures.ToList(),
            FailedAlbums = failedAlbums.ToList(),
            RemovalsConfirmed = confirm,
            RemovalsAttempted = removalsAttempted,
            ConfirmationLapsed = lapsed,
            TitleFillsLapsed = titlesLapsed,
            CountsAreLowerBound = lowerBound,
            LeftOutDuringRun = leftOut
        }));

        Change(() =>
        {
            _applying = new ReplicateApplyProgress(party.Title, offset + 1, job.Targets.Count, threads);
            _meter.Reset();
        });
        try
        {
            while (true)
            {
                // Failures belong to the try that reported them: the next plan lists them again.
                failures.Clear();
                failedAlbums.Clear();
                done = null;
                attempt = new ReplicateTotals();
                var request = new JsonObject
                {
                    ["command"] = "replicate-apply",
                    ["auth_data"] = party.Credential,
                    ["source_auth_data"] = job.Reference.Credential,
                    ["plan"] = _store.PlanPath(party.Id),
                    ["source"] = _store.SnapshotPath(job.Reference.Id),
                    ["target"] = _store.SnapshotPath(party.Id),
                    ["ledger"] = _store.LedgerPath(job.Reference.Id, party.Id),
                    ["work_dir"] = _store.WorkDirectory,
                    ["threads"] = width,
                    ["confirm_removals"] = confirm,
                    ["allow_title_fills"] = allowTitleFills,
                    ["max_temp_bytes"] = 2_147_483_648,
                    ["timeout"] = RequestTimeoutSeconds
                };
                removalsAttempted |= confirm;
                var outcome = await ExecuteAsync(request, message =>
                {
                    switch (Text(message, "type"))
                    {
                        case "replicate_progress":
                            Progress(message);
                            break;
                        case "replicate_item" when Text(message, "dedup") is { } dedup:
                            if (Text(message, "status") == "existing") attempt = attempt with { Existing = attempt.Existing + 1 };
                            else
                            {
                                attempt = attempt with { Copied = attempt.Copied + 1 };
                                uploaded.Add(dedup);
                            }
                            break;
                        case "replicate_album":
                            var created = ReplicateJson.Flag(message, "created");
                            var added = ReplicateJson.Count(message, "added");
                            attempt = attempt with
                            {
                                AlbumsCreated = attempt.AlbumsCreated + (created ? 1 : 0),
                                AlbumsFilled = attempt.AlbumsFilled + (!created && added > 0 ? 1 : 0),
                                AlbumAdds = attempt.AlbumAdds + added,
                                AlbumsAdopted = attempt.AlbumsAdopted + (ReplicateJson.Flag(message, "adopted") ? 1 : 0)
                            };
                            break;
                        case "replicate_flag_failed":
                            attempt = attempt with { FlagsFailed = attempt.FlagsFailed + Math.Max(1, ReplicateJson.Count(message, "count")) };
                            break;
                        case "replicate_item_failed":
                            attempt = attempt with { Failed = attempt.Failed + 1 };
                            if (failures.Count < FailureListLimit)
                                failures.Add(new(Text(message, "name") ?? "A file", Text(message, "message") ?? "copy failed"));
                            break;
                        case "replicate_album_failed":
                            attempt = attempt with { AlbumsFailed = attempt.AlbumsFailed + 1 };
                            if (failedAlbums.Count < FailedAlbumListLimit)
                                failedAlbums.Add(new(Text(message, "title") ?? "An album",
                                    Text(message, "message") ?? "adding to the album failed"));
                            break;
                        case "replicate_done":
                            done = ReplicateTotals.From(message);
                            break;
                    }
                }, stop);
                // A try that ended without its totals is counted from what it reported as it went.
                if (done is null) lowerBound = true;

                if (outcome.Kind != OutcomeKind.RateLimited || retries >= RateLimitRetries)
                {
                    // An apply that exits 0 without its result is not a success: what it did is not known.
                    Require(outcome, done is not null, stop);
                    break;
                }
                retries++;
                carried = carried.Add(done ?? attempt);
                attempt = new ReplicateTotals();
                done = null;
                width = Math.Max(1, width / 2);
                var seconds = HoldSeconds(retries);
                _host.Log($"Replicate to {party.Mask}: Google asked to slow down; waiting {seconds} s, then reading the account "
                    + $"again and trying with {width} at a time (retry {retries} of {RateLimitRetries})", false, true);
                var until = _now().AddSeconds(seconds);
                Change(() => _applying = _applying! with { Hold = new ReplicateHold(until, retries, RateLimitRetries, width) });
                await WaitAsync(until, stop);
                if (!StillATarget(party.Id))
                {
                    leftOut = true;
                    nothingLeft = true;
                    _host.Log($"Replicate to {party.Mask}: left out during the run, so it is not tried again", false, true);
                    break;
                }
                Change(() =>
                {
                    _applying = new ReplicateApplyProgress(party.Title, offset + 1, job.Targets.Count, width);
                    _meter.Reset();
                });
                var (_, fresh) = await ReadAndPlanAsync(job, party, stop);
                ThrowIfStopped(stop);
                Change(() => _plans = _plans.SetItem(party.Id, fresh));
                if (confirm && (fresh.RemovalsUnlisted
                    || !fresh.Removals.Trash.All(entry => confirmedTrash.Contains(entry.Dedup))))
                {
                    confirm = false;
                    lapsed = true;
                    _host.Log($"Replicate to {party.Mask}: the new plan lists removals the owner did not confirm, so this account goes on without removals", false, true);
                }
                if (allowTitleFills && !TitleFillsStillCovered(party.Id, fresh))
                {
                    allowTitleFills = false;
                    titlesLapsed = true;
                    _host.Log($"Replicate to {party.Mask}: the new plan matches albums by title that the owner did not confirm, so this account goes on without filling them", false, true);
                }
                if (!fresh.HasWork)
                {
                    nothingLeft = true;
                    break;
                }
            }
        }
        catch (Ended)
        {
            // The run has ended (stopped or failed) with the state settled; the counts still belong on the page.
            Record();
            if (removalsAttempted && lowerBound)
                _host.Log($"Replicate to {party.Mask}: ended with removals confirmed and without its totals, so how many "
                    + "were moved to the trash is not known", true, true);
            throw;
        }
        Record();
        var t = _results[party.Id].Totals;
        string Counted(int count) => lowerBound ? $"at least {count}" : $"{count}";
        // Without a confirmation nothing is removed, so only then is a nought certain.
        var trashed = !removalsAttempted ? $"{t.Trashed}"
            : lowerBound && t.Trashed == 0 ? "an unknown number" : Counted(t.Trashed);
        _host.Log($"Replicate to {party.Mask}: copied {Counted(t.Copied)}, {Counted(t.Failed)} failed, "
            + $"{Counted(t.AlbumsCreated)} albums created, {trashed} moved to the trash"
            + (t.AlbumsFailed > 0 ? $", {t.AlbumsFailed} album{(t.AlbumsFailed == 1 ? "" : "s")} failed" : "")
            + (lowerBound ? ". A try ended without its totals, so the counts may be short" : ""), false, true);
    }

    private bool TitleFillsStillCovered(string target, ReplicateTargetPlan fresh)
    {
        lock (_gate) return _state.TitleFillsStillCovered(target, fresh.TitleMatchedIds, listed: !fresh.AlbumsUnlisted);
    }

    /// <summary>Called on the bridge's thread.</summary>
    private void Progress(JsonObject message) => Change(() =>
    {
        if (_applying is null) return;
        var down = ReplicateJson.Long(message, "bytes_down");
        var up = ReplicateJson.Long(message, "bytes_up");
        _meter.Record(down, up, _now());
        var rates = _meter.Rates;
        _applying = _applying with
        {
            Phase = Text(message, "phase") ?? "copy",
            Done = ReplicateJson.Long(message, "done"),
            Total = ReplicateJson.Long(message, "total"),
            BytesDown = down,
            BytesUp = up,
            RateDown = rates?.Down,
            RateUp = rates?.Up
        };
    });

    /// <summary>Read again at each target's turn and before each retry: the account is still ticked for backups, still
    /// switched on for Replicate, and still signed in.</summary>
    private bool StillATarget(string account) => Eligibility().Targets.Any(target => target.Id == account);

    private static int HoldSeconds(int retry) => Math.Min(600, 60 << (retry - 1));

    /// <summary>Waits for a rate-limit hold in slices, so Stop is heard and the page can count down.</summary>
    private async Task WaitAsync(DateTimeOffset until, CancellationToken stop)
    {
        while (!stop.IsCancellationRequested && until - _now() is var left && left > TimeSpan.Zero)
        {
            try
            {
                await _delay(left < TimeSpan.FromSeconds(1) ? left : TimeSpan.FromSeconds(1), stop);
            }
            catch (OperationCanceledException) { }
            Changed?.Invoke();
        }
        ThrowIfStopped(stop);
    }

    // Steps

    /// <summary>A read that meets Google's 429 is held and asked again under the same rule as the apply, not turned
    /// into the end of the whole run.</summary>
    private async Task<Outcome> ExecuteHoldingAsync(Func<JsonObject> request, string mask, Action<JsonObject> onEvent,
        CancellationToken stop)
    {
        var holds = 0;
        while (true)
        {
            var outcome = await ExecuteAsync(request(), onEvent, stop);
            if (outcome.Kind != OutcomeKind.RateLimited || holds >= RateLimitRetries) return outcome;
            holds++;
            var seconds = HoldSeconds(holds);
            _host.Log($"Replicate read of {mask}: Google asked to slow down; waiting {seconds} s, then reading again (retry {holds} of {RateLimitRetries})", false, false);
            var until = _now().AddSeconds(seconds);
            var hold = new ReplicateHold(until, holds, RateLimitRetries, 0);
            SetHold(hold);
            await WaitAsync(until, stop);
            SetHold(null);
        }
    }

    private void SetHold(ReplicateHold? hold) => Change(() =>
    {
        if (_applying is not null) _applying = _applying with { Hold = hold };
        if (_reading is not null) _reading = _reading with { Hold = hold };
    });

    private async Task<SnapshotReport> ReadAccountAsync(Party party, CancellationToken stop)
    {
        SnapshotReport? report = null;
        var outcome = await ExecuteHoldingAsync(() => new JsonObject
        {
            ["command"] = "snapshot",
            ["auth_data"] = party.Credential,
            ["out"] = _store.SnapshotPath(party.Id),
            ["timeout"] = RequestTimeoutSeconds
        }, party.Mask, message =>
        {
            if (Text(message, "type") == "snapshot_progress")
                Change(() =>
                {
                    if (_reading is not null)
                        _reading = _reading with
                        {
                            Pages = ReplicateJson.Count(message, "pages"),
                            Items = ReplicateJson.Count(message, "items")
                        };
                });
            else if (Text(message, "type") == "snapshot") report = SnapshotReport.From(message);
        }, stop);
        Require(outcome, report is not null, stop);
        return report!;
    }

    private async Task<(SnapshotReport Read, ReplicateTargetPlan Plan)> ReadAndPlanAsync(Job job, Party party,
        CancellationToken stop)
    {
        var read = await ReadAccountAsync(party, stop);
        return (read, await PlanTargetAsync(job, party, stop));
    }

    /// <summary>Plans one target against the reference's snapshot and reads the plan file for what the page lists by
    /// name.</summary>
    private async Task<ReplicateTargetPlan> PlanTargetAsync(Job job, Party party, CancellationToken stop)
    {
        JsonObject? found = null;
        var path = _store.PlanPath(party.Id);
        // No credential: planning is two files and a ledger in, a plan out.
        var outcome = await ExecuteAsync(new JsonObject
        {
            ["command"] = "replicate-plan",
            ["source"] = _store.SnapshotPath(job.Reference.Id),
            ["target"] = _store.SnapshotPath(party.Id),
            ["ledger"] = _store.LedgerPath(job.Reference.Id, party.Id),
            ["out"] = path,
            ["scopes"] = new JsonObject
            {
                ["photos"] = true, ["albums"] = true, ["archive"] = true, ["favourites"] = true, ["removals"] = true
            }
        }, message =>
        {
            if (Text(message, "type") == "plan") found = (JsonObject)message.DeepClone();
        }, stop);
        Require(outcome, found is not null, stop);

        var file = await Task.Run(() => ReadPlan(path));
        var summary = ReplicatePlanSummary.From(found!["summary"] as JsonObject);
        var removals = file?.Removals ?? ReplicateRemovals.None;
        var plan = new ReplicateTargetPlan
        {
            Summary = summary,
            Skipped = ReplicatePlanSkipped.From(found["skipped"] as JsonObject),
            Alarm = ReplicateJson.Flag(found, "alarm") || removals.Alarm,
            Held = ReplicatePlanHeld.From(found["held"] as JsonObject),
            Removals = removals,
            Albums = file?.Albums ?? [],
            RemovalsUnlisted = file is null,
            AlbumsUnlisted = file is not { AlbumsRead: true }
        };
        // A list that does not match its count is shorter than what would be applied, so it is treated as
        // unreadable and is never confirmable.
        if (summary.Trash != plan.Removals.Trash.Count) plan = plan with { RemovalsUnlisted = true };
        if (summary.TitleFills != plan.AlbumsTitleMatched.Count || summary.AlbumsCreate != plan.AlbumsToCreate.Count
            || summary.AlbumsFill != plan.Albums.Count(album => !album.Creates && album.Held is null && album.Adds > 0)
            || summary.AlbumsHeldShared != plan.AlbumsHeldShared.Count(album => album.WouldAdd > 0)
            || summary.AlbumsHeldUntitled != plan.AlbumsHeldUntitled.Count)
            plan = plan with { AlbumsUnlisted = true };
        return plan;
    }

    private static ReplicatePlanFile? ReadPlan(string path)
    {
        try { return ReplicatePlanFile.Parse(File.ReadAllText(path)); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { return null; }
    }

    private static ReplicateCharge? ReadCharge(string path, IReadOnlySet<string> copied, bool complete)
    {
        try { return ReplicateCharge.Of(File.ReadAllText(path), copied, complete); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { return null; }
    }

    private enum OutcomeKind { Ok, Stopped, RateLimited, Failed }

    private readonly record struct Outcome(OutcomeKind Kind, string Text = "");

    private async Task<Outcome> ExecuteAsync(JsonObject request, Action<JsonObject> onEvent, CancellationToken stop)
    {
        // A Stop pressed between two requests finds no child to end: the next one must not start.
        if (stop.IsCancellationRequested) return new(OutcomeKind.Stopped);
        var command = Text(request, "command");
        string? fatal = null;
        var stopped = false;
        int code;
        try
        {
            code = await _bridge.ExecuteAsync(request, message =>
            {
                switch (Text(message, "type"))
                {
                    case "fatal": fatal = Text(message, "kind") ?? "internal"; break;
                    case "stopped": stopped = true; break;
                }
                onEvent(message);
            }, stop);
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested)
        {
            return new(OutcomeKind.Stopped);
        }
        catch (Exception error) when (error is not OutOfMemoryException)
        {
            // The client's own messages are fixed text; anything else is not repeated.
            return stop.IsCancellationRequested ? new(OutcomeKind.Stopped)
                : new(OutcomeKind.Failed, error is InvalidOperationException ? error.Message : "The uploader could not complete.");
        }
        finally
        {
            _store.Harden();
        }
        if (stop.IsCancellationRequested || stopped || code == 5) return new(OutcomeKind.Stopped);
        // The status names its kind when the `fatal` line never came.
        fatal ??= code switch { 1 => "internal", 2 => "auth", 3 => "network", 4 => "request", 6 => "rate_limit", _ => null };
        return fatal switch
        {
            null when code == 0 => new(OutcomeKind.Ok),
            null => new(OutcomeKind.Failed, $"The uploader ended unexpectedly (exit {code})."),
            "rate_limit" => new(OutcomeKind.RateLimited),
            "auth" => new(OutcomeKind.Failed, "Google refused an account. Sign in again in Settings > Google accounts."),
            "network" => new(OutcomeKind.Failed, "Google could not be reached. Start Replicate again to continue."),
            // The bridge refuses a plan that does not belong to the snapshots or accounts it was given.
            "request" when command == "replicate-apply" => new(OutcomeKind.Failed,
                "This plan no longer matches the accounts it was made for, so nothing was changed. Preview again."),
            "request" => new(OutcomeKind.Failed, "The app sent the uploader a bad request."),
            _ => new(OutcomeKind.Failed, "The uploader failed.")
        };
    }

    /// <summary>Ends the run unless the step went through and gave what it was asked for.</summary>
    private void Require(Outcome outcome, bool gaveResult, CancellationToken stop)
    {
        switch (outcome.Kind)
        {
            case OutcomeKind.Stopped: EndStopped(); break;
            case OutcomeKind.RateLimited: Fail(RateLimitNotice, stop); break;
            case OutcomeKind.Failed: Fail(outcome.Text, stop); break;
            case OutcomeKind.Ok when !gaveResult: Fail(NoResult, stop); break;
        }
    }

    private void ThrowIfStopped(CancellationToken stop)
    {
        if (stop.IsCancellationRequested) EndStopped();
    }

    [System.Diagnostics.CodeAnalysis.DoesNotReturn]
    private void EndStopped()
    {
        Finish(ReplicateText.Stopped, stopped: true);
        throw new Ended();
    }

    [System.Diagnostics.CodeAnalysis.DoesNotReturn]
    private void Fail(string text, CancellationToken stop)
    {
        if (stop.IsCancellationRequested) EndStopped();
        Finish(text, stopped: false);
        throw new Ended();
    }

    private void Finish(string notice, bool stopped)
    {
        Change(() =>
        {
            _reading = null;
            _applying = null;
            _state.End(stopped);
            _notice = notice;
            _plannedReference = null;
        });
        _host.Log(stopped ? "Replicate stopped" : $"Replicate failed: {notice}", !stopped, true);
        // A run that began copying leaves its ledger; nothing else of it stays.
        _store.FinishRun();
    }

    private static string? Text(JsonObject message, string name) => ReplicateJson.Text(message, name);
}
