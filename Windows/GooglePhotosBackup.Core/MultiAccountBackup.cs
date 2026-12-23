using System.Collections.Concurrent;

namespace GooglePhotosBackup.Core;

public sealed record AccountProgress(string AccountId, BackupProgress Progress);

/// <param name="Summary">Null when the account's part ended early.</param>
/// <param name="Error">Why it did; never holds a credential.</param>
public sealed record AccountResult(string AccountId, BackupSummary? Summary, string? Error);

/// <summary>
/// One folder backup to several accounts, all at the same time, as the Mac's AccountRunner does it: each account
/// has its own bridge process (a serve session answers one request at a time), parallel uploads, retries, album
/// work and state file, so one account failing does not touch another's progress. Pause, Resume and the run's
/// cancellation act on all of them.
/// </summary>
public sealed class MultiAccountBackup(
    Func<IBridgeClient> createBridge, string stateDirectory, TimeProvider? timeProvider = null,
    Func<string, CancellationToken, Task<(string Hash, long Size)>>? fingerprint = null)
{
    private readonly object _gate = new();
    private readonly List<BackupCoordinator> _running = [];
    private bool _busy;
    private bool _paused;

    public event Action<AccountProgress>? ProgressChanged;

    /// <summary>One of the accounts is about to be changed; see <see cref="BackupCoordinator.Writing"/>. Any thread.
    /// </summary>
    public event Action? Writing;

    public void Pause()
    {
        lock (_gate)
        {
            _paused = true;
            foreach (var coordinator in _running) coordinator.Pause();
        }
    }

    public void Resume()
    {
        lock (_gate)
        {
            _paused = false;
            foreach (var coordinator in _running) coordinator.Resume();
        }
    }

    /// <summary>What a run's result says about the account's sign-in, for its line in Settings; null when it says
    /// nothing. A connection problem is the run's, not the account's.</summary>
    public static string? StatusAfter(AccountResult result) =>
        result.Summary is { Canceled: false } ? "Connected to Google Photos"
        : result.Error == BackupCoordinator.SignInNeedsAttention ? result.Error : null;

    /// <summary>What the rows say before any run this time, for the accounts whose sign-in was refused earlier.
    /// </summary>
    /// <param name="needingSignIn">As <see cref="AccountStore.Reference"/>.</param>
    public static IReadOnlyList<(string Id, string Status)> StatusAtStart(IEnumerable<BackupAccount> accounts,
        IReadOnlyCollection<string> needingSignIn) =>
        accounts.Where(account => needingSignIn.Contains(AccountStore.Reference(account.Id)))
            .Select(account => (account.Id, BackupCoordinator.SignInNeedsAttention)).ToList();

    /// <summary>One result per turn, in the turns' order. Never throws for one account's failure.</summary>
    public async Task<IReadOnlyList<AccountResult>> RunAsync(
        IReadOnlyList<AccountTurn> turns, BackupOptions options, CancellationToken ct)
    {
        lock (_gate)
        {
            if (_busy) throw new InvalidOperationException("A backup is already running.");
            _busy = true;
        }
        try
        {
            // The accounts scan the same folders: each file is hashed once for all of them.
            var hashed = new ConcurrentDictionary<string, Lazy<Task<(string Hash, long Size)>>>(StringComparer.Ordinal);
            var compute = fingerprint ?? BackupCoordinator.FingerprintAsync;
            Task<(string Hash, long Size)> Once(string path, CancellationToken token) =>
                hashed.GetOrAdd(path, file => new Lazy<Task<(string Hash, long Size)>>(() => compute(file, token))).Value;
            return await Task.WhenAll(turns.Select(turn => RunOneAsync(turn, options, Once, ct)))
                .ConfigureAwait(false);
        }
        finally
        {
            lock (_gate) { _busy = false; _paused = false; }
        }
    }

    private async Task<AccountResult> RunOneAsync(AccountTurn turn, BackupOptions options,
        Func<string, CancellationToken, Task<(string Hash, long Size)>> hash, CancellationToken ct)
    {
        IBridgeClient? bridge = null;
        BackupCoordinator? coordinator = null;
        try
        {
            bridge = createBridge();
            coordinator = new BackupCoordinator(bridge, stateDirectory, timeProvider, hash);
            coordinator.ProgressChanged += progress => ProgressChanged?.Invoke(new AccountProgress(turn.AccountId, progress));
            coordinator.Writing += () => Writing?.Invoke();
            lock (_gate)
            {
                _running.Add(coordinator);
                if (_paused) coordinator.Pause();
            }
            var summary = await coordinator.RunAsync(options with { Folders = turn.Folders }, turn.Credential, ct)
                .ConfigureAwait(false);
            return new AccountResult(turn.AccountId, summary, null);
        }
        // The coordinator's own messages are fixed text for people to read.
        catch (InvalidOperationException error) { return new AccountResult(turn.AccountId, null, error.Message); }
        catch (Exception) { return new AccountResult(turn.AccountId, null, "The backup could not finish."); }
        finally
        {
            if (coordinator is not null) lock (_gate) _running.Remove(coordinator);
            try { if (bridge is IAsyncDisposable disposable) await disposable.DisposeAsync().ConfigureAwait(false); }
            catch (Exception) { /* The account's result stands whatever closing its bridge does. */ }
        }
    }
}
