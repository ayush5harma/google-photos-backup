using System.Collections.Concurrent;
using System.Text.Json.Nodes;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

public sealed class MultiAccountBackupTests : IDisposable
{
    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(10);
    private readonly string _root = Path.Combine(Path.GetTempPath(), "photos-multi-" + Guid.NewGuid().ToString("N"));
    private readonly string _photos;

    public MultiAccountBackupTests()
    {
        _photos = Directory.CreateDirectory(Path.Combine(_root, "photos")).FullName;
        File.WriteAllText(Path.Combine(_photos, "a.jpg"), "a");
        File.WriteAllText(Path.Combine(_photos, "b.jpg"), "b");
    }

    public void Dispose() => Directory.Delete(_root, recursive: true);

    private string State => Path.Combine(_root, "State");
    private BackupOptions Options => new([_photos], MirrorFolders: false);

    [Fact]
    public async Task OneRefusedAccountDoesNotLoseTheOthersProgress()
    {
        var bridge = new ScriptedBridge((request, emit) =>
        {
            if (ScriptedBridge.Command(request) == "upload" && ScriptedBridge.Account(request) == "two@example.com")
            {
                emit(new JsonObject { ["type"] = "fatal", ["kind"] = "auth" });
                return 4;
            }
            ScriptedBridge.Succeed(request, emit);
            return 0;
        });
        var run = new MultiAccountBackup(() => bridge, State);

        var results = await run.RunAsync([Turn("one@example.com"), Turn("two@example.com")], Options, CancellationToken.None);

        Assert.Equal(new BackupSummary(2, 0, 0, false), results[0].Summary);
        Assert.Null(results[0].Error);
        Assert.Equal("two@example.com", results[1].AccountId);
        Assert.Null(results[1].Summary);
        Assert.Equal("Google sign-in needs attention.", results[1].Error);
        // Each account has its own record: the next run owes nothing to one and everything to the other.
        var again = await new MultiAccountBackup(() => new ScriptedBridge(SucceedAll), State)
            .RunAsync([Turn("one@example.com"), Turn("two@example.com")], Options, CancellationToken.None);
        Assert.Equal(0, again[0].Summary!.Uploaded);
        Assert.Equal(2, again[1].Summary!.Uploaded);
    }

    [Fact]
    public async Task AccountsUploadAtTheSameTimeAndProgressNamesTheAccount()
    {
        var uploading = 0;
        var both = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run = new MultiAccountBackup(() => new ScriptedBridge(async (request, emit, ct) =>
        {
            if (ScriptedBridge.Command(request) == "upload")
            {
                if (Interlocked.Increment(ref uploading) == 2) both.TrySetResult();
                await both.Task.WaitAsync(ct);
            }
            ScriptedBridge.Succeed(request, emit);
            return 0;
        }), State);
        var seen = new ConcurrentDictionary<string, int>();
        run.ProgressChanged += update => seen[update.AccountId] = update.Progress.Completed;

        var results = await run.RunAsync([Turn("one@example.com"), Turn("two@example.com")], Options, CancellationToken.None)
            .WaitAsync(Wait);

        Assert.All(results, result => Assert.Equal(2, result.Summary!.Uploaded));
        Assert.Equal(2, seen["one@example.com"]);
        Assert.Equal(2, seen["two@example.com"]);
    }

    [Fact]
    public async Task EachAccountBacksUpItsOwnFoldersAndAFileIsHashedOnce()
    {
        var imports = Directory.CreateDirectory(Path.Combine(_root, "imports")).FullName;
        File.WriteAllText(Path.Combine(imports, "phone.jpg"), "p");
        var hashed = new ConcurrentQueue<string>();
        var run = new MultiAccountBackup(() => new ScriptedBridge(SucceedAll), State, fingerprint: (path, ct) =>
        {
            hashed.Enqueue(Path.GetFileName(path));
            return BackupCoordinator.FingerprintAsync(path, ct);
        });

        var results = await run.RunAsync(
            [Turn("one@example.com", _photos, imports), Turn("two@example.com")], Options, CancellationToken.None);

        Assert.Equal(3, results[0].Summary!.Uploaded);
        Assert.Equal(2, results[1].Summary!.Uploaded);
        Assert.Equal(["a.jpg", "b.jpg", "phone.jpg"], hashed.Order());
    }

    [Fact]
    public async Task PauseHoldsEveryAccountUntilResume()
    {
        var uploads = 0;
        var run = new MultiAccountBackup(() => new ScriptedBridge((request, emit) =>
        {
            if (ScriptedBridge.Command(request) == "upload") Interlocked.Increment(ref uploads);
            ScriptedBridge.Succeed(request, emit);
            return 0;
        }), State);
        var scanned = new CountdownEvent(2);
        run.ProgressChanged += update =>
        {
            // Pressed while both accounts are still scanning.
            if (update.Progress.Phase == "Scanning") { run.Pause(); scanned.Signal(); }
        };

        var running = run.RunAsync([Turn("one@example.com"), Turn("two@example.com")], Options, CancellationToken.None);
        Assert.True(await Task.Run(() => scanned.Wait(Wait)));
        await Task.Delay(200);
        Assert.Equal(0, uploads);
        Assert.False(running.IsCompleted);

        run.Resume();
        Assert.All(await running.WaitAsync(Wait), result => Assert.Equal(2, result.Summary!.Uploaded));
    }

    [Fact]
    public async Task APausePressedBeforeAnAccountIsRegisteredStillHoldsIt()
    {
        var uploads = 0;
        MultiAccountBackup? run = null;
        run = new MultiAccountBackup(() =>
        {
            // The part asks for its bridge before it has anything that Pause could reach.
            run!.Pause();
            return new ScriptedBridge((request, emit) =>
            {
                if (ScriptedBridge.Command(request) == "upload") Interlocked.Increment(ref uploads);
                ScriptedBridge.Succeed(request, emit);
                return 0;
            });
        }, State);

        var running = run.RunAsync([Turn("one@example.com")], Options, CancellationToken.None);
        await Task.Delay(500);
        Assert.Equal(0, uploads);
        Assert.False(running.IsCompleted);

        run.Resume();
        Assert.Equal(2, Assert.Single(await running.WaitAsync(Wait)).Summary!.Uploaded);
    }

    [Fact]
    public async Task ASecondRunIsRefusedWhileOneIsRunning()
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var run = new MultiAccountBackup(() => new ScriptedBridge(async (request, emit, ct) =>
        {
            await release.Task.WaitAsync(ct);
            ScriptedBridge.Succeed(request, emit);
            return 0;
        }), State);

        var first = run.RunAsync([Turn("one@example.com")], Options, CancellationToken.None);
        // Bounded: let in, the second run would wait for the release below and never return.
        await Assert.ThrowsAsync<InvalidOperationException>(
            () => run.RunAsync([Turn("two@example.com")], Options, CancellationToken.None).WaitAsync(Wait));

        release.SetResult();
        Assert.Equal(2, Assert.Single(await first.WaitAsync(Wait)).Summary!.Uploaded);
        // And the next one is let in again.
        Assert.Single(await run.RunAsync([Turn("one@example.com")], Options, CancellationToken.None).WaitAsync(Wait));
    }

    [Theory]
    [InlineData("network", 6)]
    [InlineData("rate_limit", 7)]
    public async Task AnUnreachableGoogleAtTheStartIsNotASignInProblem(string kind, int exit)
    {
        var bridge = new ScriptedBridge((_, emit) =>
        {
            emit(new JsonObject { ["type"] = "fatal", ["kind"] = kind });
            return exit;
        });

        var result = Assert.Single(await new MultiAccountBackup(() => bridge, State)
            .RunAsync([Turn("one@example.com")], Options, CancellationToken.None));

        Assert.Equal("Google could not be reached. Check your connection and try again.", result.Error);
    }

    [Fact]
    public void ARunSettlesWhatSettingsSaysAboutAnAccount()
    {
        static AccountResult Result(BackupSummary? summary, string? error) => new("one@example.com", summary, error);

        // A good run clears an earlier complaint; only a refused sign-in raises one.
        Assert.Equal("Connected to Google Photos", MultiAccountBackup.StatusAfter(Result(new(1, 0, 1, false), null)));
        Assert.Equal(BackupCoordinator.SignInNeedsAttention,
            MultiAccountBackup.StatusAfter(Result(null, BackupCoordinator.SignInNeedsAttention)));
        Assert.Null(MultiAccountBackup.StatusAfter(Result(null, BackupCoordinator.GoogleUnreachable)));
        Assert.Null(MultiAccountBackup.StatusAfter(Result(new(0, 0, 0, true), null)));
    }

    [Fact]
    public async Task CancelStopsEveryAccount()
    {
        var uploading = new CountdownEvent(2);
        using var cancel = new CancellationTokenSource();
        var run = new MultiAccountBackup(() => new ScriptedBridge(async (request, emit, ct) =>
        {
            if (ScriptedBridge.Command(request) == "upload")
            {
                uploading.Signal();
                await Task.Delay(Timeout.Infinite, ct);
            }
            ScriptedBridge.Succeed(request, emit);
            return 0;
        }), State);

        var running = run.RunAsync([Turn("one@example.com"), Turn("two@example.com")], Options, cancel.Token);
        Assert.True(await Task.Run(() => uploading.Wait(Wait)));
        cancel.Cancel();

        Assert.All(await running.WaitAsync(Wait), result => Assert.True(result.Summary!.Canceled));
    }

    [Theory]
    [InlineData("auth", 4, AccountCheck.Refused)]
    [InlineData("network", 6, AccountCheck.Unreachable)]
    public async Task AFailedCheckTellsARefusalFromAnUnreachableGoogle(string kind, int exit, AccountCheck expected)
    {
        var bridge = new ScriptedBridge((_, emit) =>
        {
            emit(new JsonObject { ["type"] = "fatal", ["kind"] = kind });
            return exit;
        });

        Assert.Equal(expected, await new BackupCoordinator(bridge, State).CheckAccountAsync(Credential("one@example.com"), CancellationToken.None));
        Assert.Equal(AccountCheck.Connected, await new BackupCoordinator(new ScriptedBridge(SucceedAll), State)
            .CheckAccountAsync(Credential("one@example.com"), CancellationToken.None));
    }

    private static int SucceedAll(JsonObject request, Action<JsonObject> emit)
    {
        ScriptedBridge.Succeed(request, emit);
        return 0;
    }

    private static string Credential(string email) => $"Email={Uri.EscapeDataString(email)}&Token=fixture-token&androidId=1234567890abcdef";

    private AccountTurn Turn(string email, params string[] folders) =>
        new(email, email, Credential(email), folders.Length > 0 ? folders : [_photos]);
}
