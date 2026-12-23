namespace GooglePhotosBackup.App;

/// <summary>
/// One app per user. The lock file keeps a second process from writing the same state; the two named events let that
/// second process ask the first to show its window, or to quit, before it leaves.
/// </summary>
internal sealed class SingleInstance : IDisposable
{
    private const string ShowName = @"Local\GooglePhotosBackup.Show";
    private const string QuitName = @"Local\GooglePhotosBackup.Quit";

    private readonly string _lockPath;
    // Made before the lock is tried, so a signal can never arrive before there is something to hold it.
    private readonly EventWaitHandle _show = new(false, EventResetMode.AutoReset, ShowName);
    private readonly EventWaitHandle _quit = new(false, EventResetMode.AutoReset, QuitName);
    private readonly List<RegisteredWaitHandle> _waits = [];
    private FileStream? _lock;

    public SingleInstance(string directory)
    {
        Directory.CreateDirectory(directory);
        _lockPath = Path.Combine(directory, "instance.lock");
    }

    public bool TryAcquire()
    {
        // 2026-10-15: An exclusive per-user file prevents separate app processes from racing state writes.
        try
        {
            _lock = new FileStream(_lockPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
            return true;
        }
        catch (IOException) { return false; }
    }

    public void SignalShow()
    {
        // Only the process the person just started may hand the foreground on.
        NativeMethods.AllowSetForegroundWindow(-1);
        _show.Set();
    }

    /// <summary>Asks the running app to quit and waits for it, so an uninstaller can go on. False if it stayed.
    /// </summary>
    public bool QuitOther(TimeSpan patience)
    {
        _quit.Set();
        var deadline = DateTime.UtcNow + patience;
        while (DateTime.UtcNow < deadline)
        {
            if (TryAcquire()) return true;
            Thread.Sleep(200);
        }
        return false;
    }

    /// <summary>The callbacks arrive on a pool thread.</summary>
    public void Listen(Action show, Action quit)
    {
        _waits.Add(ThreadPool.RegisterWaitForSingleObject(_show, (_, _) => show(), null, Timeout.Infinite, false));
        _waits.Add(ThreadPool.RegisterWaitForSingleObject(_quit, (_, _) => quit(), null, Timeout.Infinite, false));
    }

    public void Dispose()
    {
        foreach (var wait in _waits) wait.Unregister(null);
        _show.Dispose();
        _quit.Dispose();
        _lock?.Dispose();
    }
}
