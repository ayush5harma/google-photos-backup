using System.Text.Json.Nodes;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>The interpreter the tests that run a real process use: PHOTOS_BACKUP_TEST_PYTHON, else the one on the
/// PATH.</summary>
internal static class TestPython
{
    public static string Path => Environment.GetEnvironmentVariable("PHOTOS_BACKUP_TEST_PYTHON")
        ?? (OperatingSystem.IsWindows() ? "python" : "python3");
}

public sealed class BridgeStopTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("bridge-stop-").FullName;

    public void Dispose() => Directory.Delete(_root, recursive: true);

    /// <summary>A bridge in miniature: says it is ready, then works until the stop signal the real one handles.
    /// </summary>
    private string Script(bool heedsStop)
    {
        var path = System.IO.Path.Combine(_root, "bridge.py");
        File.WriteAllText(path, $$"""
            import json, signal, sys, time

            def emit(kind):
                print(json.dumps({"type": kind}), flush=True)

            def stop(*_):
                if {{(heedsStop ? "True" : "False")}}:
                    emit("stopped")
                    sys.exit(5)

            signal.signal(getattr(signal, "SIGBREAK", signal.SIGTERM), stop)
            sys.stdin.read()
            emit("ready")
            for _ in range(600):
                time.sleep(0.1)
            """);
        return path;
    }

    [Fact]
    public async Task AStopAsksTheBridgeAndReadsWhatItStillReports()
    {
        var bridge = new BridgeProcessClient(TestPython.Path, Script(heedsStop: true)) { StopGrace = TimeSpan.FromSeconds(30) };
        using var stop = new CancellationTokenSource();
        var events = new List<string>();

        var code = await bridge.ExecuteAsync(new JsonObject { ["command"] = "snapshot" }, message =>
        {
            events.Add(message["type"]!.GetValue<string>());
            if (events.Count == 1) stop.Cancel();
        }, stop.Token);

        Assert.Equal(5, code);
        Assert.Equal(["ready", "stopped"], events);
    }

    [Fact]
    public async Task ABridgeThatDoesNotStopIsKilledAfterTheGrace()
    {
        var bridge = new BridgeProcessClient(TestPython.Path, Script(heedsStop: false)) { StopGrace = TimeSpan.FromSeconds(1) };
        using var stop = new CancellationTokenSource();
        var started = DateTime.UtcNow;

        var code = await bridge.ExecuteAsync(new JsonObject { ["command"] = "snapshot" }, _ => stop.Cancel(), stop.Token);

        Assert.NotEqual(0, code);
        Assert.True(DateTime.UtcNow - started < TimeSpan.FromSeconds(30));
    }

    /// <summary>Closing does not leave a bridge behind: past its wait it ends the one still running.</summary>
    [Fact]
    public async Task ClosingTheAppEndsABridgeThatDoesNotStopInTime()
    {
        var bridge = new BridgeProcessClient(TestPython.Path, Script(heedsStop: false)) { StopGrace = TimeSpan.FromSeconds(60) };
        using var stop = new CancellationTokenSource();
        var ready = new TaskCompletionSource();
        var run = bridge.ExecuteAsync(new JsonObject { ["command"] = "snapshot" }, _ => ready.TrySetResult(), stop.Token);
        await ready.Task;

        stop.Cancel();
        Assert.False(bridge.WaitForStop(TimeSpan.FromSeconds(1)));
        // Well inside the grace, so it is the wait that ended it.
        Assert.NotEqual(0, await run.WaitAsync(TimeSpan.FromSeconds(20)));
    }

    [Fact]
    public async Task ClosingTheAppWaitsForTheStoppedBridge()
    {
        var bridge = new BridgeProcessClient(TestPython.Path, Script(heedsStop: true)) { StopGrace = TimeSpan.FromSeconds(30) };
        using var stop = new CancellationTokenSource();
        var ready = new TaskCompletionSource();
        var run = bridge.ExecuteAsync(new JsonObject { ["command"] = "snapshot" }, _ => ready.TrySetResult(), stop.Token);
        await ready.Task;

        stop.Cancel();
        Assert.True(bridge.WaitForStop(TimeSpan.FromSeconds(30)));
        Assert.Equal(5, await run);
    }
}
