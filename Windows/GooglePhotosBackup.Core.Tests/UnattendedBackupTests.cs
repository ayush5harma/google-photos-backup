using System.Text.Json.Nodes;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>What a run nobody is watching needs from the backup itself.</summary>
public sealed class UnattendedBackupTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "photos-unattended-" + Guid.NewGuid().ToString("N"));
    private readonly string _photos;
    private readonly List<string> _log = [];

    public UnattendedBackupTests()
    {
        _photos = Directory.CreateDirectory(Path.Combine(_root, "photos")).FullName;
        File.WriteAllText(Path.Combine(_photos, "a.jpg"), "a");
    }

    public void Dispose() => Directory.Delete(_root, recursive: true);

    private string State => Path.Combine(_root, "State");

    private MultiAccountBackup Backup()
    {
        var backup = new MultiAccountBackup(() => new ScriptedBridge((request, emit) =>
        {
            var command = ScriptedBridge.Command(request);
            lock (_log) _log.Add(command);
            if (command == "add-to-album") emit(new JsonObject { ["type"] = "album", ["album_id"] = "album" });
            else ScriptedBridge.Succeed(request, emit);
            return 0;
        }), State);
        backup.Writing += () => { lock (_log) _log.Add("writing"); };
        return backup;
    }

    private Task<IReadOnlyList<AccountResult>> Run(MultiAccountBackup backup, BackupOptions options) =>
        backup.RunAsync([new AccountTurn("one@example.com", "one@example.com",
            "Email=one%40example.com&Token=fixture-token&androidId=1234567890abcdef", options.Folders)],
            options, CancellationToken.None);

    /// <summary>A Replicate plan is dropped when the accounts are about to change, not when a run that may find
    /// nothing starts.</summary>
    [Fact]
    public async Task ARunSaysItIsAboutToWriteOnlyWhenItIs()
    {
        var backup = Backup();

        await Run(backup, new BackupOptions([_photos]));

        Assert.Equal(["check-auth", "writing", "upload", "writing", "add-to-album"], _log);
        _log.Clear();
        await Run(backup, new BackupOptions([_photos]));
        Assert.Equal(["check-auth"], _log);
    }

    /// <summary>A file another program is still writing is left for a later run instead of being uploaded half, or
    /// failing the scan.</summary>
    [Fact]
    public async Task AFileThatIsNotReadyIsLeftForLater()
    {
        File.WriteAllText(Path.Combine(_photos, "copying.jpg"), "half");
        var options = new BackupOptions([_photos], MirrorFolders: false)
        {
            Ready = path => Path.GetFileName(path) != "copying.jpg"
        };

        var result = Assert.Single(await Run(Backup(), options));

        Assert.Equal(new BackupSummary(1, 0, 0, false) { Waiting = 1 }, result.Summary);
        var later = Assert.Single(await Run(Backup(), options with { Ready = null }));
        Assert.Equal(1, later.Summary!.Uploaded);
    }

    /// <summary>Every run hashes every file, which every half hour would read the whole library from disk.</summary>
    [Fact]
    public async Task AnUnchangedFileIsNotHashedAgain()
    {
        var path = Path.Combine(_photos, "a.jpg");
        var hashed = 0;
        var cache = new FingerprintCache((file, ct) =>
        {
            hashed++;
            return BackupCoordinator.FingerprintAsync(file, ct);
        });

        var first = await cache.FingerprintAsync(path, CancellationToken.None);
        Assert.Equal(first, await cache.FingerprintAsync(path, CancellationToken.None));
        Assert.Equal(1, hashed);

        File.WriteAllText(path, "longer");
        Assert.NotEqual(first, await cache.FingerprintAsync(path, CancellationToken.None));
        Assert.Equal(2, hashed);

        File.WriteAllText(path, "LONGER");
        File.SetLastWriteTimeUtc(path, new DateTime(2020, 1, 1, 0, 0, 0, DateTimeKind.Utc));
        await cache.FingerprintAsync(path, CancellationToken.None);
        Assert.Equal(3, hashed);
    }

    [Fact]
    public void AFileSomethingElseIsWritingIsNotReady()
    {
        var path = Path.Combine(_photos, "a.jpg");
        Assert.True(FileReadiness.NotBeingWritten(path));

        using (new FileStream(path, FileMode.Open, FileAccess.Write, FileShare.None))
            Assert.False(FileReadiness.NotBeingWritten(path));

        Assert.True(FileReadiness.NotBeingWritten(path));
    }

    private readonly FakeTime _time = new();

    private string Add(string name, string content = "x")
    {
        var path = Path.Combine(_photos, name);
        File.WriteAllText(path, content);
        return path;
    }

    private async Task<BackupSummary> Only(MultiAccountBackup backup, BackupOptions options) =>
        Assert.Single(await Run(backup, options)).Summary!;

    /// <summary>A file another program never lets go of must not be left out in silence.</summary>
    [Fact]
    public async Task AFileHeldBackForAnHourIsCountedAsStuck()
    {
        Add("busy.jpg");
        var ready = false;
        var options = new BackupOptions([_photos], MirrorFolders: false)
        {
            Ready = path => ready || Path.GetFileName(path) != "busy.jpg",
            Files = new UnattendedFiles(_time)
        };

        Assert.Equal((1, 0), Held(await Only(Backup(), options)));
        _time.Advance(UnattendedFiles.HeldLimit);
        Assert.Equal((0, 1), Held(await Only(Backup(), options)));
        ready = true;
        Assert.Equal(1, (await Only(Backup(), options)).Uploaded);

        static (int, int) Held(BackupSummary summary) => (summary.Waiting, summary.Stuck);
    }

    /// <summary>A photo open in an editor after it was backed up leaves nothing out.</summary>
    [Fact]
    public async Task AHeldFileThatIsAlreadyInGooglePhotosIsNotLeftOut()
    {
        var path = Path.Combine(_photos, "a.jpg");
        await Only(Backup(), new BackupOptions([_photos]));
        var held = new BackupOptions([_photos]) { Ready = _ => false };

        Assert.Equal(new BackupSummary(0, 0, 0, false), await Only(Backup(), held));

        File.WriteAllText(path, "edited");
        Assert.Equal(1, (await Only(Backup(), held)).Waiting);
    }

    /// <summary>Access denied looks like "still being written" to the readiness check; it must not fail the whole
    /// run when the hash cannot be read either.</summary>
    [Fact]
    public async Task AHeldFileThatCannotBeReadDoesNotStopTheRun()
    {
        Add("locked.jpg");
        var backup = new MultiAccountBackup(() => new ScriptedBridge((request, emit) =>
        {
            ScriptedBridge.Succeed(request, emit);
            return 0;
        }), State, fingerprint: (file, ct) => Path.GetFileName(file) == "locked.jpg"
            ? throw new UnauthorizedAccessException()
            : BackupCoordinator.FingerprintAsync(file, ct));

        var summary = await Only(backup, new BackupOptions([_photos], MirrorFolders: false)
        {
            Ready = path => Path.GetFileName(path) != "locked.jpg"
        });

        Assert.Equal(new BackupSummary(1, 0, 0, false) { Waiting = 1 }, summary);
    }

    /// <summary>Refuses every file called bad.jpg, as Google does with one it will never take.</summary>
    private MultiAccountBackup Refusing() => WritingTo(new MultiAccountBackup(() => new ScriptedBridge((request, emit) =>
    {
        if (ScriptedBridge.Command(request) != "upload") ScriptedBridge.Succeed(request, emit);
        else
            foreach (var item in request["items"]!.AsArray().Select(node => node!.AsObject()))
            {
                var id = item["id"]!.GetValue<string>();
                emit(item["filename"]!.GetValue<string>() == "bad.jpg"
                    ? new JsonObject { ["type"] = "item_failed", ["id"] = id, ["message"] = "400 Client Error", ["retryable"] = false }
                    : new JsonObject { ["type"] = "item", ["id"] = id, ["media_key"] = "key-" + id, ["status"] = "uploaded" });
            }
        return 0;
    }), State));

    private MultiAccountBackup WritingTo(MultiAccountBackup backup)
    {
        backup.Writing += () => { lock (_log) _log.Add("writing"); };
        return backup;
    }

    [Fact]
    public async Task AFileThatKeepsFailingIsSentLessOften()
    {
        File.Delete(Path.Combine(_photos, "a.jpg"));
        var path = Add("bad.jpg");
        var options = new BackupOptions([_photos], MirrorFolders: false) { Files = new UnattendedFiles(_time) };
        async Task<(int Failed, int Deferred, bool Sent)> Try()
        {
            _log.Clear();
            var summary = await Only(Refusing(), options);
            return (summary.Failed, summary.Deferred, _log.Contains("writing"));
        }

        // Once more at once, in case it was a passing thing.
        Assert.Equal((1, 0, true), await Try());
        Assert.Equal((1, 0, true), await Try());
        Assert.Equal((0, 1, false), await Try());
        _time.Advance(TimeSpan.FromHours(1));
        Assert.Equal((1, 0, true), await Try());
        _time.Advance(TimeSpan.FromHours(5));
        Assert.Equal((0, 1, false), await Try());
        File.WriteAllText(path, "changed");
        Assert.Equal((1, 0, true), await Try());

        // A backup someone starts sends it whatever happened before.
        Assert.Equal(1, (await Only(Refusing(), options with { Files = null })).Failed);
    }

    [Fact]
    public async Task ALostConnectionIsNotTheFilesFault()
    {
        var files = new UnattendedFiles(_time);
        var backup = () => new MultiAccountBackup(() => new ScriptedBridge((request, emit) =>
        {
            if (ScriptedBridge.Command(request) != "check-auth") return 3;
            ScriptedBridge.Succeed(request, emit);
            return 0;
        }), State);

        for (var run = 0; run < 3; run++)
        {
            var summary = await Only(backup(), new BackupOptions([_photos], MirrorFolders: false) { Files = files });
            Assert.Equal((1, 0), (summary.Failed, summary.Deferred));
        }
    }
}
