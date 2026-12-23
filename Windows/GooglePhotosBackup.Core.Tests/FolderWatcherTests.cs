using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>The real file system watcher: only something that could be uploaded is a change.</summary>
public sealed class FolderWatcherTests : IDisposable
{
    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(20);
    private readonly string _root = Directory.CreateTempSubdirectory("watch-").FullName;
    private readonly FileSystemFolderWatcher _watcher = new();
    private readonly SemaphoreSlim _changes = new(0);

    public FolderWatcherTests() => _watcher.Changed += () => _changes.Release();

    public void Dispose()
    {
        _watcher.Dispose();
        Directory.Delete(_root, recursive: true);
    }

    [Fact]
    public async Task AMediaFileInASubfolderIsAChange()
    {
        var inside = Directory.CreateDirectory(Path.Combine(_root, "trip")).FullName;
        _watcher.Watch([_root]);

        File.WriteAllText(Path.Combine(inside, "a.jpg"), "a");

        Assert.True(await _changes.WaitAsync(Wait));
    }

    /// <summary>A folder of photos moved in raises one event, for the folder.</summary>
    [Fact]
    public async Task AFolderMovedInIsAChange()
    {
        var elsewhere = Directory.CreateTempSubdirectory("watch-source-").FullName;
        File.WriteAllText(Path.Combine(elsewhere, "a.jpg"), "a");
        _watcher.Watch([_root]);

        Directory.Move(elsewhere, Path.Combine(_root, "moved"));

        Assert.True(await _changes.WaitAsync(Wait));
    }

    /// <summary>A chosen folder may hold the app's own records, or other programs' files: writing them must not start
    /// a backup, which would write them again. Removing photos has nothing to upload either.</summary>
    [Fact]
    public async Task OtherFilesAndRemovalsAreNotAChange()
    {
        var photo = Path.Combine(_root, "old.jpg");
        File.WriteAllText(photo, "a");
        _watcher.Watch([_root]);
        await Task.Delay(1500);
        while (await _changes.WaitAsync(0)) { }

        File.WriteAllText(Path.Combine(_root, "history.json"), "[]");
        File.Delete(photo);

        Assert.False(await _changes.WaitAsync(TimeSpan.FromSeconds(2)));
    }

    [Fact]
    public async Task AFolderThatAppearsLaterIsWatchedOnTheNextCall()
    {
        var later = Path.Combine(_root, "drive");
        _watcher.Watch([later]);
        Directory.CreateDirectory(later);

        _watcher.Watch([later]);
        File.WriteAllText(Path.Combine(later, "a.jpg"), "a");

        Assert.True(await _changes.WaitAsync(Wait));
    }

    [Fact]
    public async Task NothingIsHeardAfterTheListIsEmptied()
    {
        _watcher.Watch([_root]);
        _watcher.Watch([]);

        File.WriteAllText(Path.Combine(_root, "a.jpg"), "a");

        Assert.False(await _changes.WaitAsync(TimeSpan.FromSeconds(2)));
    }

    private sealed class Overflowing(string folder) : FileSystemWatcher(folder)
    {
        public void Overflow() => OnError(new ErrorEventArgs(new InternalBufferOverflowException()));
    }

    /// <summary>Windows drops events when too many arrive at once: something did change, and the watch is remade.
    /// </summary>
    [Fact]
    public async Task TooManyChangesAtOnceAreStillAChange()
    {
        var made = new List<Overflowing>();
        using var watcher = new FileSystemFolderWatcher(create: folder =>
        {
            made.Add(new Overflowing(folder));
            return made[^1];
        });
        var changes = 0;
        watcher.Changed += () => changes++;
        watcher.Watch([_root]);

        made[0].Overflow();
        Assert.Equal(1, changes);
        await watcher.WatchAsync([_root]);

        Assert.Equal(2, made.Count);
    }

    /// <summary>Looking for a folder can take long, so it happens off the caller's thread; an older list must not win
    /// over a newer one.</summary>
    [Fact]
    public async Task WhatWasAskedForLastIsWhatIsWatched()
    {
        var first = Directory.CreateDirectory(Path.Combine(_root, "first")).FullName;
        var second = Directory.CreateDirectory(Path.Combine(_root, "second")).FullName;
        var made = new List<string>();
        using var release = new ManualResetEventSlim();
        using var watcher = new FileSystemFolderWatcher(create: folder =>
        {
            release.Wait(Wait);
            lock (made) made.Add(folder);
            return new FileSystemWatcher(folder);
        });
        var older = watcher.WatchAsync([first]);
        var newer = watcher.WatchAsync([second]);

        release.Set();
        await Task.WhenAll(older, newer);
        watcher.Watch([second]);

        Assert.Equal(second, made[^1]);
    }
}
