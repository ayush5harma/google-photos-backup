namespace GooglePhotosBackup.Core;

/// <summary>Says that a chosen folder may hold something new to upload.</summary>
public interface IFolderWatcher : IDisposable
{
    /// <summary>Any thread, and in bursts.</summary>
    event Action? Changed;

    /// <summary>The folders to watch from now on; an empty list stops watching. Calling it again picks up a folder
    /// that was not there before.</summary>
    void Watch(IReadOnlyList<string> folders);
}

/// <param name="watchable">Which folders may be held open. A watched folder keeps a handle on its drive, which stops
/// Windows ejecting it, so the app leaves removable drives to the half-hourly run.</param>
/// <param name="create">For tests, which need one whose events they can raise.</param>
public sealed class FileSystemFolderWatcher(Func<string, bool>? watchable = null,
    Func<string, FileSystemWatcher>? create = null) : IFolderWatcher
{
    private readonly object _gate = new();
    private readonly object _asked = new();
    private IReadOnlyList<string> _wanted = [];
    private volatile bool _disposed;
    private readonly Dictionary<string, FileSystemWatcher> _watchers = new(
        OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);

    public event Action? Changed;

    public void Watch(IReadOnlyList<string> folders)
    {
        lock (_asked) _wanted = [.. folders];
        Apply();
    }

    /// <summary><see cref="Watch"/> away from the caller's thread: a folder on a share that does not answer takes long
    /// to be found missing.</summary>
    public Task WatchAsync(IReadOnlyList<string> folders)
    {
        lock (_asked) _wanted = [.. folders];
        return Task.Run(Apply);
    }

    private void Apply()
    {
        lock (_gate)
        {
            // Whatever was asked for last, however late this turn comes.
            IReadOnlyList<string> folders;
            lock (_asked) folders = _wanted;
            foreach (var gone in _watchers.Keys.Except(folders, _watchers.Comparer).ToList()) Drop(gone);
            foreach (var folder in folders)
            {
                if (_disposed) break;
                if (_watchers.ContainsKey(folder) || !Directory.Exists(folder) || watchable?.Invoke(folder) == false) continue;
                FileSystemWatcher? watcher = null;
                try
                {
                    watcher = create?.Invoke(folder) ?? new FileSystemWatcher(folder);
                    watcher.IncludeSubdirectories = true;
                    watcher.InternalBufferSize = 64 * 1024;
                    watcher.NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite
                        | NotifyFilters.Size;
                    // Removals are not heard: there is nothing to upload for one.
                    watcher.Created += (_, args) => Report(args.FullPath, folderCounts: true);
                    watcher.Renamed += (_, args) => Report(args.FullPath, folderCounts: true);
                    watcher.Changed += (_, args) => Report(args.FullPath, folderCounts: false);
                    // Too many events at once, or the folder went away: something changed, and the next call watches
                    // it afresh.
                    watcher.Error += (_, _) => { lock (_gate) Drop(folder); Changed?.Invoke(); };
                    watcher.EnableRaisingEvents = true;
                    _watchers[folder] = watcher;
                }
                // A folder that cannot be watched is still backed up by the half-hourly run.
                catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
                {
                    watcher?.Dispose();
                }
            }
            if (_disposed) DropAll();
        }
    }

    private void Report(string path, bool folderCounts)
    {
        // Only what is there now: a path that has gone again has nothing to upload.
        if ((BackupCoordinator.MediaExtensions.Contains(Path.GetExtension(path)) && File.Exists(path))
            || (folderCounts && Directory.Exists(path)))
            Changed?.Invoke();
    }

    private void Drop(string folder)
    {
        if (_watchers.Remove(folder, out var watcher)) watcher.Dispose();
    }

    private void DropAll()
    {
        foreach (var folder in _watchers.Keys.ToList()) Drop(folder);
    }

    public void Dispose()
    {
        _disposed = true;
        // A turn that is still looking for a folder drops everything itself when it is done: do not wait for it.
        if (!Monitor.TryEnter(_gate, TimeSpan.FromSeconds(1))) return;
        try { DropAll(); }
        finally { Monitor.Exit(_gate); }
    }
}
