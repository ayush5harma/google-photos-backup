using System.Collections.Concurrent;

namespace GooglePhotosBackup.Core;

/// <summary>
/// What automatic runs remember about single files, for as long as the app runs: since when one could not be read, so
/// that it is reported and not left out in silence, and how often Google has refused one, so that it is not sent again
/// every half hour. Any thread.
/// </summary>
public sealed class UnattendedFiles(TimeProvider time)
{
    public static readonly TimeSpan HeldLimit = TimeSpan.FromHours(1);

    /// <summary>The wait after the second failure in a row, the third, and so on; the last repeats. After the first
    /// it goes again at once: that may have been a passing thing.</summary>
    public static readonly IReadOnlyList<TimeSpan> RetryWaits =
        [TimeSpan.FromHours(1), TimeSpan.FromHours(6), TimeSpan.FromHours(24)];

    private readonly ConcurrentDictionary<string, DateTimeOffset> _held = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<(string Account, string Key), (string Fingerprint, int Count, DateTimeOffset NotBefore)>
        _failed = new();

    /// <summary>Notes that a file could not be taken; true once that has gone on too long.</summary>
    public bool Held(string path) => time.GetUtcNow() - _held.GetOrAdd(path, _ => time.GetUtcNow()) >= HeldLimit;

    public void Readable(string path) => _held.TryRemove(path, out _);

    /// <summary>True while a file that failed, unchanged since, is not to be sent to that account.</summary>
    public bool Deferred(string account, string key, string fingerprint) =>
        _failed.TryGetValue((account, key), out var failure) && failure.Fingerprint == fingerprint
        && time.GetUtcNow() < failure.NotBefore;

    public void Failed(string account, string key, string fingerprint)
    {
        var count = _failed.TryGetValue((account, key), out var before) && before.Fingerprint == fingerprint
            ? before.Count + 1 : 1;
        var wait = count < 2 ? TimeSpan.Zero : RetryWaits[Math.Min(count - 2, RetryWaits.Count - 1)];
        _failed[(account, key)] = (fingerprint, count, time.GetUtcNow() + wait);
    }

    public void Confirmed(string account, string key) => _failed.TryRemove((account, key), out _);
}
