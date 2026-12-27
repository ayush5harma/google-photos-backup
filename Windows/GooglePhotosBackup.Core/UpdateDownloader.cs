using System.Collections.Concurrent;
using System.Net.Http.Headers;
using System.Runtime.ExceptionServices;
using System.Security.Cryptography;

namespace GooglePhotosBackup.Core;

public enum UpdateStage { Downloading, Verifying }

public readonly record struct UpdateProgress(UpdateStage Stage, long Received, long? Total);

public abstract record UpdateDownloadResult;

/// <summary>The installer is on disk at <see cref="InstallerPath"/> and its SHA-256 matched.</summary>
public sealed record UpdateVerified(string InstallerPath) : UpdateDownloadResult;

/// <summary>No installer to run; <see cref="Message"/> is a sentence for the person using the app.</summary>
public sealed record UpdateDownloadFailed(string Message) : UpdateDownloadResult;

/// <summary>The waits of a download; tests shorten them.</summary>
public sealed record UpdateDownloadTiming
{
    /// <summary>No data for this long on one part is a failed try.</summary>
    public TimeSpan PartStall { get; init; } = TimeSpan.FromSeconds(30);
    /// <summary>No data for this long ends a download on one connection.</summary>
    public TimeSpan StreamStall { get; init; } = TimeSpan.FromSeconds(60);
    /// <summary>The pause before a part is asked for again.</summary>
    public Func<TimeSpan, CancellationToken, Task> Wait { get; init; } = Task.Delay;
}

public static class UpdateDownloader
{
    public const long MaxInstallerBytes = 500L * 1024 * 1024;
    private const string FolderPrefix = "GooglePhotosBackup-Update-";
    private const string Unreachable = "GitHub could not be reached. Check your internet connection and try again.";
    private const string Stalled = "The download stalled and was stopped. Try again.";
    private const string NotSaved =
        "The installer could not be downloaded or saved. Check your connection and free disk space, then try again.";
    private const string OtherPart =
        "GitHub sent something other than the part of the installer that was asked for, so the download was stopped.";
    private const int BufferBytes = 81920;
    private static readonly TimeSpan StaleAfter = TimeSpan.FromDays(1);
    private static readonly TimeSpan PartialKeptFor = TimeSpan.FromDays(7);
    private static readonly TimeSpan WatchEvery = TimeSpan.FromMilliseconds(100);
    private const long ReportEveryMillis = 250;
    private const long RecordEveryMillis = 1000;
    // Folders a download is writing to in this process; a check that ends meanwhile must not remove one.
    private static readonly ConcurrentDictionary<string, byte> InUse = new(StringComparer.OrdinalIgnoreCase);

    /// <summary>
    /// Downloads the installer into a folder under <paramref name="tempRoot"/> (default: the user's temp directory),
    /// over several connections where the host gives ranges, then compares the whole file's SHA-256 with the one
    /// GitHub lists. What an interrupted or cancelled download received is kept, so that the next call asks only for
    /// the rest; a mismatch removes it. Cancellation throws.
    /// </summary>
    public static async Task<UpdateDownloadResult> DownloadAndVerifyAsync(HttpClient http, UpdateInstaller installer,
        Action<UpdateProgress>? progress, CancellationToken ct, string? tempRoot = null, long maxBytes = MaxInstallerBytes,
        UpdateDownloadTiming? timing = null)
    {
        ArgumentNullException.ThrowIfNull(http);
        ArgumentNullException.ThrowIfNull(installer);
        // The checker already filtered these; the downloader does not trust that it was the caller.
        if (!UpdateChecker.IsAcceptableDownloadUrl(installer.Url) || !IsSha256Hex(installer.Sha256)
            || installer.Name.Length == 0 || Path.GetFileName(installer.Name) != installer.Name)
            return new UpdateDownloadFailed("This installer's address or checksum is not one the app accepts, so it was not downloaded.");

        timing ??= new UpdateDownloadTiming();
        var root = tempRoot ?? Path.GetTempPath();
        Sweep(root, installer.Sha256);
        var folder = ClaimFolder(root, installer.Sha256);
        var path = Path.Combine(folder, installer.Name);
        var record = Path.Combine(folder, DownloadRecord.FileName);
        var whole = path + ".whole";
        var parts = installer.Size <= maxBytes ? DownloadParts.Split(installer.Size) : [];
        var report = new Reporter(progress);
        var keep = false;
        try
        {
            Directory.CreateDirectory(folder);
            var downloaded = path;
            long? total = installer.Size;
            if (parts.Count == 0 || !await InPartsAsync(http, installer, parts, path, record, report, timing, ct))
            {
                downloaded = whole;
                total = await InOneStreamAsync(http, installer.Url, whole, report, maxBytes, timing, ct);
            }

            report.Verifying(new FileInfo(downloaded).Length, total);
            string actual;
            await using (var file = new FileStream(downloaded, FileMode.Open, FileAccess.Read, FileShare.Read, BufferBytes, useAsync: true))
                actual = Convert.ToHexStringLower(await SHA256.HashDataAsync(file, ct));
            if (!string.Equals(actual, installer.Sha256, StringComparison.OrdinalIgnoreCase))
            {
                File.Delete(record);
                File.Delete(path);
                return new UpdateDownloadFailed("The download did not match the checksum GitHub lists for this release, so it was deleted and nothing was installed.");
            }

            if (downloaded != path) File.Move(downloaded, path, overwrite: true);
            // Says that all of it is here, so that an update refused or not started does not download it again.
            if (parts.Count > 0) TrySave(record, installer, parts.Select(part => part.Length).ToArray());
            keep = true;
            return new UpdateVerified(path);
        }
        catch (DownloadStopped stopped)
        {
            return new UpdateDownloadFailed(stopped.Message);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            return new UpdateDownloadFailed(Stalled);
        }
        catch (HttpRequestException)
        {
            return new UpdateDownloadFailed(Unreachable);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return new UpdateDownloadFailed(NotSaved);
        }
        finally
        {
            TryDeleteFile(whole);
            // Kept only when there is something to go on from.
            if (!keep && !(DownloadRecord.Load(record, path, installer.Sha256, installer.Size)?.Sum() > 0)) TryDelete(folder);
            InUse.TryRemove(Path.GetFileName(folder), out _);
        }
    }

    /// <summary>
    /// After an update check: removes downloads older than a week, and those of a release that is no longer the one
    /// offered. A check that failed, or an offer with no installer it can verify, says nothing about the latter.
    /// </summary>
    public static void Prune(UpdateCheckResult result, string? tempRoot = null) =>
        Sweep(tempRoot ?? Path.GetTempPath(), result switch
        {
            UpdateAvailable { Installer: { } installer } => installer.Sha256,
            UpToDate => "",
            _ => null
        });

    /// <summary>
    /// Forgets the download once its installer is running. The installer itself cannot be removed while it runs; a
    /// later download clears the folder.
    /// </summary>
    public static void InstallerStarted(string installerPath)
    {
        var folder = Path.GetDirectoryName(installerPath);
        if (folder is not null && Path.GetFileName(folder).StartsWith(FolderPrefix, StringComparison.Ordinal))
            TryDeleteFile(Path.Combine(folder, DownloadRecord.FileName));
    }

    // Parts

    /// <summary>False when the host would not give ranges; nothing that was already on disk is lost by that.</summary>
    private static async Task<bool> InPartsAsync(HttpClient http, UpdateInstaller installer,
        IReadOnlyList<DownloadPart> parts, string path, string record, Reporter report, UpdateDownloadTiming timing,
        CancellationToken ct)
    {
        var received = DownloadRecord.Load(record, path, installer.Sha256, installer.Size);
        if (received is null)
        {
            File.Delete(record);
            File.Delete(path);
            received = new long[parts.Count];
        }
        using var file = File.OpenHandle(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read, FileOptions.Asynchronous);
        if (RandomAccess.GetLength(file) > installer.Size) RandomAccess.SetLength(file, installer.Size);

        long[] Snapshot() => Enumerable.Range(0, received.Length).Select(index => Interlocked.Read(ref received[index])).ToArray();
        long Total() => Snapshot().Sum();

        using var halt = CancellationTokenSource.CreateLinkedTokenSource(ct);
        Exception? failure = null;

        async Task FetchAsync(int index)
        {
            try
            {
                var part = parts[index];
                var retry = new PartRetry(Total());
                var buffer = new byte[BufferBytes];
                while (true)
                {
                    var problem = await TryPartAsync(part, index, buffer);
                    if (problem is null) return;
                    var wait = retry.Failed(Total()) ?? throw new DownloadStopped(problem);
                    await timing.Wait(wait, halt.Token);
                }
            }
            catch (OperationCanceledException) when (halt.IsCancellationRequested) { }
            catch (Exception error)
            {
                // The first failure is the reason; what follows the halt is not one.
                if (!halt.IsCancellationRequested) Interlocked.CompareExchange(ref failure, error, null);
                await halt.CancelAsync();
            }
        }

        // One request for what the part still lacks. Null when the part is complete, otherwise why to ask again.
        async Task<string?> TryPartAsync(DownloadPart part, int index, byte[] buffer)
        {
            if (received[index] >= part.Length) return null;
            halt.Token.ThrowIfCancellationRequested();
            using var stall = CancellationTokenSource.CreateLinkedTokenSource(halt.Token);
            stall.CancelAfter(timing.PartStall);
            try
            {
                var from = part.Start + received[index];
                // Asked at the asset's own address every time, so that the signed address it redirects to is fresh.
                using var request = new HttpRequestMessage(HttpMethod.Get, installer.Url);
                request.Headers.Range = new RangeHeaderValue(from, part.Last);
                // A range counts the bytes as sent.
                request.Headers.AcceptEncoding.ParseAdd("identity");
                using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, stall.Token);
                var status = (int)response.StatusCode;
                var answered = $"GitHub answered with status {status} for the installer.";
                if (status is 408 or >= 500) return answered;
                switch (DownloadParts.Judge(response.StatusCode, response.Content.Headers.ContentRange, from, installer.Size))
                {
                    case PartAnswer.NoRanges: throw new NoRanges();
                    case PartAnswer.Refused: throw new DownloadStopped(status == 206 ? OtherPart : answered);
                }
                await using var source = await response.Content.ReadAsStreamAsync(stall.Token);
                while (received[index] < part.Length)
                {
                    var wanted = (int)Math.Min(buffer.Length, part.Length - received[index]);
                    var read = await source.ReadAsync(buffer.AsMemory(0, wanted), stall.Token);
                    if (read == 0) return NotSaved;
                    try { await RandomAccess.WriteAsync(file, buffer.AsMemory(0, read), part.Start + received[index], halt.Token); }
                    // A full disk does not get better by asking GitHub again.
                    catch (IOException) { throw new DownloadStopped(NotSaved); }
                    // Counted after the write, so that the record never claims more than the file holds.
                    Interlocked.Add(ref received[index], read);
                    stall.CancelAfter(timing.PartStall);
                }
                return null;
            }
            catch (OperationCanceledException) when (!halt.IsCancellationRequested) { return Stalled; }
            catch (HttpRequestException) { return Unreachable; }
            catch (IOException) { return NotSaved; }
        }

        if (Total() > 0) report.Downloading(Total(), installer.Size);
        TrySave(record, installer, Snapshot());
        var savedAt = Environment.TickCount64;
        var all = Task.WhenAll(Enumerable.Range(0, parts.Count).Select(index => Task.Run(() => FetchAsync(index))).ToArray());
        try
        {
            while (!all.IsCompleted)
            {
                await Task.WhenAny(all, Task.Delay(WatchEvery, CancellationToken.None));
                if (Total() > 0) report.Downloading(Total(), installer.Size);
                if (Environment.TickCount64 - savedAt < RecordEveryMillis) continue;
                TrySave(record, installer, Snapshot());
                savedAt = Environment.TickCount64;
            }
        }
        finally
        {
            // Nothing writes to the file once this is left.
            if (!all.IsCompleted) await halt.CancelAsync();
            await all;
            TrySave(record, installer, Snapshot());
        }
        ct.ThrowIfCancellationRequested();
        if (failure is NoRanges) return false;
        if (failure is not null) ExceptionDispatchInfo.Throw(failure);
        report.Downloading(Total(), installer.Size, always: true);
        return true;
    }

    // One stream

    /// <summary>The download on one connection, for a host without ranges or an installer of unknown size.</summary>
    /// <returns>The length the host named, if it named one.</returns>
    private static async Task<long?> InOneStreamAsync(HttpClient http, string url, string target, Reporter report,
        long maxBytes, UpdateDownloadTiming timing, CancellationToken ct)
    {
        using var stall = CancellationTokenSource.CreateLinkedTokenSource(ct);
        stall.CancelAfter(timing.StreamStall);
        using var response = await http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, stall.Token);
        if (!response.IsSuccessStatusCode)
            throw new DownloadStopped($"GitHub answered with status {(int)response.StatusCode} for the installer.");
        var total = response.Content.Headers.ContentLength;
        var tooLarge = $"The installer is larger than {maxBytes / (1024 * 1024)} MB, so it was not downloaded.";
        if (total > maxBytes) throw new DownloadStopped(tooLarge);

        long received = 0;
        await using var source = await response.Content.ReadAsStreamAsync(stall.Token);
        await using var file = new FileStream(target, FileMode.Create, FileAccess.Write, FileShare.None, BufferBytes, useAsync: true);
        var buffer = new byte[BufferBytes];
        int read;
        while ((read = await source.ReadAsync(buffer, stall.Token)) > 0)
        {
            received += read;
            // The header can be absent or wrong, so the bytes actually received are counted too.
            if (received > maxBytes) throw new DownloadStopped(tooLarge);
            await file.WriteAsync(buffer.AsMemory(0, read), stall.Token);
            stall.CancelAfter(timing.StreamStall);
            report.Downloading(received, total);
        }
        report.Downloading(received, total, always: true);
        return total;
    }

    // Folders

    /// <summary>The folder that already holds part of this release, or a new one.</summary>
    private static string ClaimFolder(string root, string sha256)
    {
        try
        {
            foreach (var folder in Directory.EnumerateDirectories(root, FolderPrefix + "*"))
                if (string.Equals(DownloadRecord.Sha256Of(Path.Combine(folder, DownloadRecord.FileName)), sha256,
                        StringComparison.OrdinalIgnoreCase) && InUse.TryAdd(Path.GetFileName(folder), 0))
                    return folder;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        var name = FolderPrefix + Guid.NewGuid().ToString("N");
        InUse.TryAdd(name, 0);
        return Path.Combine(root, name);
    }

    /// <summary>
    /// A folder with a record holds a download that can go on: it stays for a week. One without is what an installer
    /// ran from (it keeps running after the app exits, so it could not be removed then): it stays for a day.
    /// </summary>
    /// <param name="offered">The checksum of the release on offer, "" when there is none, null when that is not known.</param>
    private static void Sweep(string root, string? offered)
    {
        try
        {
            foreach (var folder in Directory.EnumerateDirectories(root, FolderPrefix + "*"))
            {
                if (InUse.ContainsKey(Path.GetFileName(folder))) continue;
                var record = Path.Combine(folder, DownloadRecord.FileName);
                var remove = File.Exists(record)
                    ? DateTime.UtcNow - File.GetLastWriteTimeUtc(record) > PartialKeptFor
                        || (offered is not null && !string.Equals(DownloadRecord.Sha256Of(record), offered, StringComparison.OrdinalIgnoreCase))
                    : DateTime.UtcNow - Directory.GetLastWriteTimeUtc(folder) > StaleAfter;
                if (remove) TryDelete(folder);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    // A record that cannot be written costs only the chance to go on later.
    private static void TrySave(string record, UpdateInstaller installer, IReadOnlyList<long> received)
    {
        try { DownloadRecord.Save(record, installer.Sha256, installer.Size, received); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static void TryDeleteFile(string path)
    {
        try { File.Delete(path); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static void TryDelete(string folder)
    {
        try { if (Directory.Exists(folder)) Directory.Delete(folder, recursive: true); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static bool IsSha256Hex(string value) => value.Length == 64 && value.All(Uri.IsHexDigit);

    /// <summary>Bytes on disk, only ever rising, at most a few times a second.</summary>
    private sealed class Reporter(Action<UpdateProgress>? progress)
    {
        private long _shown = -1;
        private long _at;

        public void Downloading(long received, long? total, bool always = false)
        {
            if (received <= _shown || (!always && _shown >= 0 && Environment.TickCount64 - _at < ReportEveryMillis)) return;
            (_shown, _at) = (received, Environment.TickCount64);
            progress?.Invoke(new UpdateProgress(UpdateStage.Downloading, received, total));
        }

        public void Verifying(long received, long? total) =>
            progress?.Invoke(new UpdateProgress(UpdateStage.Verifying, received, total));
    }

    /// <summary>The download is over; the message is a sentence for the person using the app.</summary>
    private sealed class DownloadStopped(string message) : Exception(message);

    private sealed class NoRanges : Exception;
}
