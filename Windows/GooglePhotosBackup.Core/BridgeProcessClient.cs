using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json.Nodes;

namespace GooglePhotosBackup.Core;

/// <summary>One bridge process per request: the one-shot path, kept for single requests (a credential check,
/// iCloud) and as the fallback beside <see cref="BridgeSessionClient"/>.</summary>
public sealed class BridgeProcessClient(string pythonPath, string bridgePath) : IBridgeClient
{
    private readonly object _gate = new();
    private Process? _running;

    /// <summary>Null: cancelling a request kills the bridge at once. Set: cancelling asks the bridge to stop
    /// (Ctrl+Break, the signal it handles on Windows; SIGTERM elsewhere), keeps reading what it reports and returns
    /// its exit status, and kills it only after this long. Replicate needs that: the bridge defers a stop while
    /// Google has made an album its ledger does not name yet. After a kill there the next preview normally offers that
    /// album as a title match, which then needs confirming.</summary>
    public TimeSpan? StopGrace { get; init; }

    /// <summary>For an app that is closing, after it has cancelled the request: false when the bridge was still
    /// running after <paramref name="timeout"/> and had to be killed.</summary>
    public bool WaitForStop(TimeSpan timeout)
    {
        Process? process;
        lock (_gate) process = _running;
        if (process is null) return true;
        try
        {
            if (process.WaitForExit(timeout)) return true;
            Kill(process);
            return false;
        }
        // The request finished and disposed it while this waited.
        catch (Exception error) when (error is InvalidOperationException or System.ComponentModel.Win32Exception)
        {
            return true;
        }
    }

    internal static ProcessStartInfo StartInfo(string pythonPath, string bridgePath)
    {
        var start = new ProcessStartInfo(pythonPath)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            // No BOM: the bridge parses its first stdin line as JSON.
            StandardInputEncoding = new UTF8Encoding(false),
            StandardOutputEncoding = new UTF8Encoding(false),
            StandardErrorEncoding = new UTF8Encoding(false)
        };
        start.ArgumentList.Add("-I");
        start.ArgumentList.Add("-B");
        start.ArgumentList.Add(bridgePath);
        return start;
    }

    public async Task<int> ExecuteAsync(JsonObject request, Action<JsonObject> onEvent, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        ArgumentNullException.ThrowIfNull(onEvent);
        cancellationToken.ThrowIfCancellationRequested();
        var start = StartInfo(pythonPath, bridgePath);
        var graceful = StopGrace is not null;
        if (graceful && OperatingSystem.IsWindows())
        {
            // Ctrl+Break goes to a process group through a console. An app with a window has none, so the bridge
            // gets a hidden one of its own to attach to; a console parent (the tests) shares its own instead.
            start.CreateNewProcessGroup = true;
            start.CreateNoWindow = GetConsoleCP() == 0;
        }
        using var process = new Process { StartInfo = start };
        using var overdue = new CancellationTokenSource();
        // A graceful stop must go on reading after the cancel: the bridge's last events are what it confirmed.
        var io = graceful ? CancellationToken.None : cancellationToken;
        Task? stderr = null;
        var started = false;
        try
        {
            if (!process.Start()) throw new InvalidOperationException("The uploader could not start.");
            started = true;
            // 2026-10-15: The long-lived credential goes only through stdin;
            // argv, environment, and discarded stderr never carry it from us.
            stderr = process.StandardError.BaseStream.CopyToAsync(Stream.Null, CancellationToken.None);
            lock (_gate) _running = process;
            using var deadline = overdue.Token.Register(() => Kill(process));
            using var registration = cancellationToken.Register(() =>
            {
                if (StopGrace is not { } grace || !SendStop(process)) Kill(process);
                else overdue.CancelAfter(grace);
            });
            await process.StandardInput.WriteLineAsync(request.ToJsonString().AsMemory(), io).ConfigureAwait(false);
            process.StandardInput.Close();
            string? line;
            while ((line = await process.StandardOutput.ReadLineAsync(io).ConfigureAwait(false)) is not null)
            {
                if (line.Length > 64 * 1024 || JsonNode.Parse(line) is not JsonObject message)
                    throw new InvalidOperationException("The uploader returned an invalid response.");
                onEvent(message);
            }
            await process.WaitForExitAsync(io).ConfigureAwait(false);
            await stderr.ConfigureAwait(false);
            return process.ExitCode;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception error) when (error is not InvalidOperationException)
        {
            throw new InvalidOperationException("The uploader could not complete.");
        }
        finally
        {
            lock (_gate) if (ReferenceEquals(_running, process)) _running = null;
            Kill(process);
            if (started)
            {
                // 2026-10-15: Wait for a canceled uploader to exit before a
                // new run can use the same account and source files.
                try { await process.WaitForExitAsync(CancellationToken.None).WaitAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(false); }
                catch (Exception error) when (error is TimeoutException or InvalidOperationException) { }
                if (stderr is not null)
                {
                    try { await stderr.WaitAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(false); }
                    catch (Exception error) when (error is TimeoutException or IOException) { }
                }
            }
        }
    }

    /// <summary>False when the signal could not be delivered, so the caller kills instead.</summary>
    private static bool SendStop(Process process)
    {
        try
        {
            if (process.HasExited) return true;
            if (!OperatingSystem.IsWindows()) return SendSignal(process.Id, SigTerm) == 0;
            // One console per process: attach to the bridge's, unless this process already has one it shares.
            lock (ConsoleGate)
            {
                var attached = AttachConsole((uint)process.Id);
                var sent = GenerateConsoleCtrlEvent(CtrlBreakEvent, (uint)process.Id);
                if (attached) FreeConsole();
                return sent;
            }
        }
        catch (InvalidOperationException) { return false; }
    }

    private const int SigTerm = 15;
    private const uint CtrlBreakEvent = 1;
    private static readonly object ConsoleGate = new();

    [DllImport("libc", EntryPoint = "kill")]
    private static extern int SendSignal(int pid, int signal);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AttachConsole(uint processId);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool FreeConsole();

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GenerateConsoleCtrlEvent(uint controlEvent, uint processGroupId);

    [DllImport("kernel32.dll")]
    private static extern uint GetConsoleCP();

    internal static void Kill(Process process)
    {
        try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
        catch (InvalidOperationException) { }
        catch (System.ComponentModel.Win32Exception) { }
    }
}
