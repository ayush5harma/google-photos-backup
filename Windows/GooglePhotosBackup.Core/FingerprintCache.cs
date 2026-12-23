using System.Collections.Concurrent;

namespace GooglePhotosBackup.Core;

/// <summary>
/// Remembers a file's hash while its size and modification time stand, for as long as the app runs. Automatic runs
/// use it: they come every half hour and would otherwise read every chosen file from disk each time. A backup someone
/// starts hashes everything again, so a change that kept both is still found.
/// </summary>
public sealed class FingerprintCache(Func<string, CancellationToken, Task<(string Hash, long Size)>>? compute = null)
{
    private readonly ConcurrentDictionary<string, (long Length, DateTime Written, string Hash, long Size)> _known =
        new(OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);
    private readonly Func<string, CancellationToken, Task<(string Hash, long Size)>> _compute =
        compute ?? BackupCoordinator.FingerprintAsync;

    public async Task<(string Hash, long Size)> FingerprintAsync(string path, CancellationToken ct)
    {
        var before = new FileInfo(path);
        var (length, written) = (before.Length, before.LastWriteTimeUtc);
        if (_known.TryGetValue(path, out var known) && known.Length == length && known.Written == written)
            return (known.Hash, known.Size);
        var result = await _compute(path, ct).ConfigureAwait(false);
        // Stored under what was seen before hashing: a file that changed meanwhile is hashed again next time.
        _known[path] = (length, written, result.Hash, result.Size);
        return result;
    }
}
