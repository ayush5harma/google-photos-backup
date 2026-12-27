using GooglePhotosBackup.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace GooglePhotosBackup.App;

// The folder backup: every account it goes to at once, one Pause, Resume and Cancel for all of them.
public sealed partial class MainWindow
{
    private MultiAccountBackup? _backup;

    private async void Start_Click(object sender, RoutedEventArgs args)
    {
        // An automatic run that is waiting or paused goes on: "Back Up Now runs anyway".
        if (_automaticRun && _runCancellation is not null) { _scheduler?.BackUpNow(); return; }
        if (_store is null || _accounts is null || _runCancellation is not null || _icloudRunCancellation is not null
            || ReplicateRunning || _folders.Count == 0) return;
        if (_folders.Any(folder => !Directory.Exists(folder)))
        {
            ShowNotice(AutomaticNotices.FolderUnavailableMessage, InfoBarSeverity.Warning);
            return;
        }
        var turns = _accounts.Turns([.. _folders], IsDeviceImport);
        if (turns.Count == 0)
        {
            ShowNotice("Nothing was backed up: no signed-in Google account is included in backups. Choose one in Settings.",
                InfoBarSeverity.Warning);
            return;
        }
        using var cancellation = new CancellationTokenSource();
        try
        {
            var results = await RunBackupAsync(turns, cancellation, automatic: false);
            _scheduler?.ManualRunFinished(results);
        }
        catch (Exception) { ShowRunFailed(navigate: true); }
    }

    /// <summary>The one folder backup, manual or automatic, so every rule of a run holds for both.</summary>
    private async Task<IReadOnlyList<AccountResult>> RunBackupAsync(IReadOnlyList<AccountTurn> turns,
        CancellationTokenSource cancellation, bool automatic)
    {
        var emails = turns.ToDictionary(turn => turn.AccountId, turn => turn.Email);
        var primary = _accounts!.Primary?.Id;
        var several = _accounts.Accounts.Count > 1;
        var started = DateTimeOffset.Now;
        // A run someone started drops the Replicate preview as it starts; an automatic one only if it goes on to
        // change an account (see Writing below), so a run that finds nothing leaves a review alone.
        if (!automatic) DiscardReplicatePlan();
        _hasRunAttempt = true;
        var generation = ++_runGeneration;
        _runCancellation = cancellation;
        _automaticRun = automatic;
        _paused = false;
        var latest = new Dictionary<string, BackupProgress>(StringComparer.Ordinal);
        try
        {
            // One bridge per account for the whole run (issue #58); Cancel kills them, the end of the run closes them.
            _backup = new MultiAccountBackup(CreateSessionBridge, _store!.StateDirectory,
                fingerprint: automatic ? _fingerprints.FingerprintAsync : null);
            if (automatic) _backup.Writing += () => DispatcherQueue.TryEnqueue(DiscardReplicatePlan);
            _backup.ProgressChanged += update => DispatcherQueue.TryEnqueue(() =>
            {
                if (generation != _runGeneration) return;
                latest[update.AccountId] = update.Progress;
                ShowRunProgress(turns, latest, several);
            });
            RefreshControls();
            StatusText.Text = "Preparing backup";
            ShowAccountLines(turns.Count > 1 ? turns.Select(turn => $"{turn.Email} · preparing") : []);
            var options = new BackupOptions([.. _folders], _preferences.Quality, _preferences.MirrorFolders,
                _preferences.Threads, _preferences.ThreadsAutomatic, _preferences.BatchSize)
            {
                // A device import's copy is complete once it is there, and must be taken before it is cleared below.
                Ready = automatic ? path => IsDeviceImport(path) || FileReadiness.NotBeingWritten(path) : null,
                Files = automatic ? _unattendedFiles : null
            };
            var results = await _backup.RunAsync(turns, options, cancellation.Token);
            // Anything still queued from the run is older than what follows.
            _runGeneration++;
            // Only the primary takes device imports, so their copies go once it has them all.
            if (DeviceMediaStager.Delivered(results, primary))
            {
                new DeviceMediaStager(_store.DeviceStagingDirectory).ClearCompleted(_preferences.LoadFailed);
                ForgetClearedImports();
            }
            ShowRunResults(results, emails, several, navigate: !automatic);
            // An automatic run comes every half hour: only one that did or met something is history.
            RecordRun(started, automatic ? results.Where(WorthRecording).ToList() : results);
            return results;
        }
        finally
        {
            _runGeneration++;
            _backup = null;
            _runCancellation = null;
            _automaticRun = false;
            _paused = false;
            RefreshControls();
        }
    }

    private static bool WorthRecording(AccountResult result) => result.Error is not null
        || result.Summary is { Canceled: true } or { Uploaded: > 0 } or { Existing: > 0 } or { Failed: > 0 };

    private void ShowRunFailed(bool navigate)
    {
        StatusText.Text = "Backup could not finish";
        ShowNotice("Backup could not finish. Check folder access, the Google account, and the bundled uploader.",
            InfoBarSeverity.Error, navigate);
    }

    private void ShowRunProgress(IReadOnlyList<AccountTurn> turns, IReadOnlyDictionary<string, BackupProgress> latest,
        bool several)
    {
        var total = latest.Values.Sum(progress => progress.Total);
        var completed = latest.Values.Sum(progress => progress.Completed);
        RunProgress.Value = total > 0 ? 100.0 * completed / total : 0;
        if (turns.Count == 1)
        {
            var (id, email) = (turns[0].AccountId, turns[0].Email);
            if (!latest.TryGetValue(id, out var progress)) return;
            StatusText.Text = progress.Phase;
            var line = Describe(progress);
            ProgressText.Text = several ? $"{email} · {line}" : line;
            return;
        }
        if (!_paused) StatusText.Text = $"Backing up to {turns.Count} accounts";
        ProgressText.Text = total > 0
            ? $"{completed} of {total} uploads across accounts · {latest.Values.Sum(progress => progress.Failed)} failed"
            : "Preparing files";
        ShowAccountLines(turns.Select(turn => latest.TryGetValue(turn.AccountId, out var progress)
            ? $"{turn.Email} · {progress.Phase} · {Describe(progress)}"
            : $"{turn.Email} · preparing"));
    }

    private static string Describe(BackupProgress progress)
    {
        if (progress.Total <= 0) return progress.Message ?? "Preparing files";
        var text = $"{progress.Completed} of {progress.Total} files · {progress.Failed} failed";
        if (ThroughputMeter.Describe(progress.BytesPerSecond, progress.SecondsLeft) is { } throughput) text += " · " + throughput;
        if (progress.Parallelism is { } parallelism) text += " · " + parallelism;
        return text;
    }

    private void ShowRunResults(IReadOnlyList<AccountResult> results, IReadOnlyDictionary<string, string> emails, bool several,
        bool navigate)
    {
        var errors = results.Where(result => result.Error is not null).ToList();
        var summaries = results.Select(result => result.Summary).OfType<BackupSummary>().ToList();
        StatusText.Text = summaries.Any(summary => summary.Canceled) ? "Backup canceled"
            : errors.Count == results.Count ? "Backup could not finish"
            : errors.Count > 0 ? "Backup finished, but not for every account"
            : summaries.Any(summary => summary.Failed > 0) ? "Backup finished with failures" : "Backup complete";
        var lines = results.Select(result => result.Summary is { } summary ? Counts(summary) : result.Error!).ToList();
        if (results.Count == 1)
        {
            ProgressText.Text = several ? $"{emails[results[0].AccountId]} · {lines[0]}" : lines[0];
            ShowAccountLines([]);
        }
        else
        {
            ProgressText.Text = $"{summaries.Sum(summary => summary.Uploaded)} uploaded · "
                + $"{summaries.Sum(summary => summary.Existing)} already backed up · {summaries.Sum(summary => summary.Failed)} failed";
            ShowAccountLines(results.Zip(lines, (result, line) => $"{emails[result.AccountId]} · {line}"));
        }
        foreach (var result in results)
            if (MultiAccountBackup.StatusAfter(result) is { } status) _accountStatus[result.AccountId] = status;
        if (errors.Count > 0)
            ShowNotice(string.Join(Environment.NewLine, errors.Select(result => $"{emails[result.AccountId]}: {result.Error}")),
                InfoBarSeverity.Error, navigate);
    }

    private void RecordRun(DateTimeOffset started, IReadOnlyList<AccountResult> results)
    {
        if (results.Count == 0) return;
        _history.InsertRange(0, results.Select(result => new RunRecord(started, result.Summary?.Uploaded ?? 0,
            result.Summary?.Existing ?? 0, result.Summary?.Failed ?? 0, result.Summary?.Canceled ?? false,
            AccountStore.Reference(result.AccountId), result.Error)));
        try { _store!.SaveHistory(_history); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        { ShowNotice("The backup completed, but its history could not be saved.", InfoBarSeverity.Warning, navigate: false); }
        RefreshHistory();
    }

    private void AddHistoryNote(string message)
    {
        _history.Insert(0, new RunRecord(DateTimeOffset.Now, 0, 0, 0, false, Note: message));
        try { _store!.SaveHistory(_history); }
        // The run matters more than its line in the history.
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        RefreshHistory();
    }

    private static string Counts(BackupSummary summary)
    {
        var left = summary.Waiting + summary.Stuck + summary.Deferred;
        return $"{summary.Uploaded} uploaded · {summary.Existing} already backed up · {summary.Failed} failed"
            + (left > 0 ? $" · {left} left for later" : "");
    }

    private void ShowAccountLines(IEnumerable<string> lines)
    {
        AccountProgressList.Children.Clear();
        foreach (var line in lines)
            AccountProgressList.Children.Add(new TextBlock { Text = line, TextWrapping = TextWrapping.Wrap, Opacity = 0.75 });
    }

    private void Pause_Click(object sender, RoutedEventArgs args)
    {
        if (_backup is null) return;
        // The scheduler holds an automatic run, so a condition that clears does not resume it.
        if (_automaticRun) { _scheduler?.Pause(); return; }
        HoldBackup();
    }

    private void Resume_Click(object sender, RoutedEventArgs args)
    {
        if (_automaticRun) { _scheduler?.ResumeFromWindow(); return; }
        // A pause from the tray holds automatic backups too, during a manual run or with none.
        _scheduler?.Resume();
        ResumeBackup();
    }

    private void HoldBackup()
    {
        if (_backup is null) return;
        _backup.Pause();
        _paused = true;
        StatusText.Text = "Paused after the current uploads";
        RefreshControls();
    }

    private void ResumeBackup()
    {
        if (_backup is null) return;
        _backup.Resume();
        _paused = false;
        StatusText.Text = "Resuming backup";
        RefreshControls();
    }

    private void Cancel_Click(object sender, RoutedEventArgs args)
    {
        if (_automaticRun) _scheduler?.Cancel();
        else _runCancellation?.Cancel();
        StatusText.Text = "Stopping backup";
        CancelButton.IsEnabled = false;
    }
}
