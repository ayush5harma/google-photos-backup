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

        Assert.Equal(new BackupSummary(1, 0, 0, false), result.Summary);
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
}
