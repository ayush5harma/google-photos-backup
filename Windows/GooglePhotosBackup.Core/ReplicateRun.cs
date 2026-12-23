namespace GooglePhotosBackup.Core;

// Who takes part and what a confirmation covers, decided without UI: the Mac's
// Sources/PhotosBackupCore/ReplicateRun.swift.

/// <summary>Why a signed-in account is not a target. There is no storage check on Windows: an added account waits for
/// its Include in backups switch instead, so it is left out until then.</summary>
public enum ReplicateExclusion { NoSignIn, LeftOutOfBackups }

public enum ReplicateBlock { NeedsTwoAccounts, ReferenceSignedOut, NoTarget, AllSwitchedOff }

public sealed record ReplicateExcluded(BackupAccount Account, ReplicateExclusion Reason);

/// <param name="Reference">The account the others follow; only read.</param>
/// <param name="Eligible">Accounts Replicate could fill: each has a switch.</param>
/// <param name="Targets">The eligible accounts whose switch is on: the only ones a preview or a run touches.</param>
public sealed record ReplicateEligibility(BackupAccount? Reference, IReadOnlyList<BackupAccount> Eligible,
    IReadOnlyList<BackupAccount> Targets, IReadOnlyList<ReplicateExcluded> Excluded, ReplicateBlock? Blocked)
{
    /// <param name="accounts">Signed in, in the order they were first added.</param>
    /// <param name="chosen">The remembered reference; one no longer signed in falls back to the first account.
    /// </param>
    /// <param name="switchedOff">Accounts whose "Replicate to this account" switch is off.</param>
    public static ReplicateEligibility Evaluate(IReadOnlyList<BackupAccount> accounts, Func<string, bool> hasCredential,
        Func<string, bool> isIncluded, string? chosen, IReadOnlySet<string> switchedOff)
    {
        if (accounts.Count < 2)
            return new(accounts.FirstOrDefault(), [], [], [], ReplicateBlock.NeedsTwoAccounts);
        var reference = accounts.FirstOrDefault(account => account.Id == chosen) ?? accounts[0];
        var eligible = new List<BackupAccount>();
        var excluded = new List<ReplicateExcluded>();
        foreach (var account in accounts.Where(account => account.Id != reference.Id))
        {
            if (!hasCredential(account.Id)) excluded.Add(new(account, ReplicateExclusion.NoSignIn));
            else if (!isIncluded(account.Id)) excluded.Add(new(account, ReplicateExclusion.LeftOutOfBackups));
            else eligible.Add(account);
        }
        var on = eligible.Where(account => !switchedOff.Contains(account.Id)).ToList();
        ReplicateBlock? blocked = !hasCredential(reference.Id) ? ReplicateBlock.ReferenceSignedOut
            : on.Count > 0 ? null
            : eligible.Count == 0 ? ReplicateBlock.NoTarget : ReplicateBlock.AllSwitchedOff;
        return new(reference, eligible, on, excluded, blocked);
    }
}

/// <summary><see cref="Reading"/> writes nothing to any account. <see cref="Verifying"/> reads each target again
/// after the copy.</summary>
public enum ReplicatePhase { Idle, Reading, Planned, Applying, Verifying, Finished, Stopped, Failed }

/// <summary>Where a run stands. The one rule that matters: <c>confirm_removals</c> and <c>allow_title_fills</c> come
/// only from <see cref="ConfirmsRemovals"/> and <see cref="ConfirmsTitleFills"/>.</summary>
public sealed class ReplicateRunState
{
    private Dictionary<string, int> _removals = [];
    private Dictionary<string, int> _confirmed = [];
    private Dictionary<string, IReadOnlySet<string>> _titles = [];
    private Dictionary<string, IReadOnlySet<string>> _confirmedTitles = [];

    public ReplicatePhase Phase { get; private set; }

    public bool IsRunning => Phase is ReplicatePhase.Reading or ReplicatePhase.Applying or ReplicatePhase.Verifying;

    /// <summary>A new preview clears every confirmation, so none carries over to a different plan.</summary>
    public bool BeginReading()
    {
        if (IsRunning) return false;
        Clear();
        Phase = ReplicatePhase.Reading;
        return true;
    }

    /// <param name="removals">The trash count each target's plan holds.</param>
    /// <param name="titleFills">The ids of the albums each plan would fill by title alone.</param>
    public void Planned(IReadOnlyDictionary<string, int> removals,
        IReadOnlyDictionary<string, IReadOnlySet<string>> titleFills)
    {
        if (Phase != ReplicatePhase.Reading) return;
        _removals = removals.Where(entry => entry.Value > 0).ToDictionary();
        _titles = titleFills.Where(entry => entry.Value.Count > 0).ToDictionary();
        Phase = ReplicatePhase.Planned;
    }

    public bool ConfirmRemovals(string target)
    {
        if (Phase != ReplicatePhase.Planned || !_removals.TryGetValue(target, out var count)) return false;
        _confirmed[target] = count;
        return true;
    }

    public void WithdrawRemovals(string target)
    {
        if (Phase == ReplicatePhase.Planned) _confirmed.Remove(target);
    }

    public bool ConfirmsRemovals(string target) =>
        _removals.TryGetValue(target, out var planned) && _confirmed.GetValueOrDefault(target) == planned;

    public bool ConfirmTitleFills(string target)
    {
        if (Phase != ReplicatePhase.Planned || !_titles.TryGetValue(target, out var ids)) return false;
        _confirmedTitles[target] = ids;
        return true;
    }

    public void WithdrawTitleFills(string target)
    {
        if (Phase == ReplicatePhase.Planned) _confirmedTitles.Remove(target);
    }

    public bool ConfirmsTitleFills(string target) =>
        _titles.TryGetValue(target, out var planned) && _confirmedTitles.TryGetValue(target, out var confirmed)
        && confirmed.SetEquals(planned);

    /// <summary>After a plan made again (a rate-limit hold): the confirmation holds only if every album the new plan
    /// would fill by title was listed. Unlisted reads as an empty set, which must not count as nothing new.</summary>
    public bool TitleFillsStillCovered(string target, IReadOnlySet<string> ids, bool listed) =>
        listed && _confirmedTitles.TryGetValue(target, out var confirmed) && ids.All(confirmed.Contains);

    public bool BeginApplying()
    {
        if (Phase != ReplicatePhase.Planned) return false;
        Phase = ReplicatePhase.Applying;
        return true;
    }

    public void BeginVerifying()
    {
        if (Phase == ReplicatePhase.Applying) Phase = ReplicatePhase.Verifying;
    }

    public void Finish()
    {
        if (Phase == ReplicatePhase.Verifying) Phase = ReplicatePhase.Finished;
    }

    /// <summary>A run that ends early.</summary>
    public void End(bool stopped)
    {
        if (IsRunning) Phase = stopped ? ReplicatePhase.Stopped : ReplicatePhase.Failed;
    }

    /// <summary>The plan on screen no longer describes anything; never while running.</summary>
    public void Reset()
    {
        if (IsRunning) return;
        Clear();
        Phase = ReplicatePhase.Idle;
    }

    private void Clear()
    {
        _removals = [];
        _confirmed = [];
        _titles = [];
        _confirmedTitles = [];
    }
}

/// <summary>Download and upload speed over the last ten seconds, from the bridge's running byte counts.</summary>
public sealed class ReplicateRateMeter
{
    private static readonly TimeSpan Window = TimeSpan.FromSeconds(10);
    private readonly List<(DateTimeOffset At, long Down, long Up)> _marks = [];

    public void Record(long down, long up, DateTimeOffset now)
    {
        _marks.Add((now, down, up));
        while (_marks.Count > 2 && _marks[1].At <= now - Window) _marks.RemoveAt(0);
    }

    public void Reset() => _marks.Clear();

    /// <summary>Bytes a second down and up; null until two readings a second apart.</summary>
    public (double Down, double Up)? Rates
    {
        get
        {
            if (_marks.Count < 2) return null;
            var (first, last) = (_marks[0], _marks[^1]);
            var seconds = (last.At - first.At).TotalSeconds;
            if (seconds < 1) return null;
            return (Math.Max(0, last.Down - first.Down) / seconds, Math.Max(0, last.Up - first.Up) / seconds);
        }
    }
}
