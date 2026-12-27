using System.Collections.Concurrent;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>Gives its first <paramref name="bytes"/> and then does <paramref name="then"/>: throws, ends (0) or waits.</summary>
internal sealed class CutStream(byte[] bytes, Func<CancellationToken, Task<int>> then) : Stream
{
    private int _at;

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (_at == bytes.Length) return await then(cancellationToken);
        var count = Math.Min(buffer.Length, bytes.Length - _at);
        bytes.AsMemory(_at, count).CopyTo(buffer);
        _at += count;
        return count;
    }

    public override bool CanRead => true;
    public override bool CanSeek => false;
    public override bool CanWrite => false;
    public override long Length => throw new NotSupportedException();
    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
    public override void Flush() { }
    public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
    public override void SetLength(long value) => throw new NotSupportedException();
    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
}

/// <summary>Says when it is closed, which the downloader does once it has counted what it read.</summary>
internal sealed class ClosingStream(byte[] bytes, Action closed) : MemoryStream(bytes)
{
    protected override void Dispose(bool disposing)
    {
        closed();
        base.Dispose(disposing);
    }
}

/// <summary>One request as the downloader made it; <see cref="From"/> is null when it asked for the whole file.</summary>
internal sealed record Asked(int Number, string Url, long? From, long? To, string Encoding);

/// <summary>A download host that honours ranges. <see cref="Answer"/> may replace the honest answer.</summary>
internal sealed class RangeHost(byte[] file) : HttpMessageHandler
{
    private int _count;
    public ConcurrentQueue<Asked> Asked { get; } = new();
    public Func<Asked, CancellationToken, Task<HttpResponseMessage?>> Answer { get; set; } =
        (_, _) => Task.FromResult<HttpResponseMessage?>(null);

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
        var range = request.Headers.Range?.Ranges.Single();
        var asked = new Asked(Interlocked.Increment(ref _count), request.RequestUri!.ToString(), range?.From, range?.To,
            request.Headers.AcceptEncoding.ToString());
        Asked.Enqueue(asked);
        return await Answer(asked, ct) ?? Honest(asked);
    }

    public HttpResponseMessage Honest(Asked asked) => asked.From is { } from
        ? Part(from, asked.To!.Value, new MemoryStream(Slice(from, asked.To.Value)))
        : Whole(new MemoryStream(file));

    public byte[] Slice(long from, long to) => file.AsSpan((int)from, (int)(to - from + 1)).ToArray();

    public HttpResponseMessage Part(long from, long to, Stream body, long? total = null)
    {
        var content = new StreamContent(body);
        content.Headers.ContentRange = new ContentRangeHeaderValue(from, to, total ?? file.Length);
        return new HttpResponseMessage(HttpStatusCode.PartialContent) { Content = content };
    }

    public static HttpResponseMessage Whole(Stream body) => new(HttpStatusCode.OK) { Content = new StreamContent(body) };

    /// <summary>The first <paramref name="count"/> bytes of what was asked for, then <paramref name="then"/>.</summary>
    public HttpResponseMessage Cut(Asked asked, int count, Func<CancellationToken, Task<int>> then) =>
        Part(asked.From!.Value, asked.To!.Value, new CutStream(Slice(asked.From.Value, asked.From.Value + count - 1), then));
}

public sealed class UpdateSegmentedDownloadTests : IDisposable
{
    private const int MiB = 1 << 20;
    private const string Url = "https://github.com/ayush5harma/google-photos-backup/releases/download/v0.13.0/Google-Photos-Backup-0.13.0-Windows-x64-Setup.exe";
    private const string Name = "Google-Photos-Backup-0.13.0-Windows-x64-Setup.exe";
    private readonly string _root = Path.Combine(Path.GetTempPath(), "gpb-parts-tests-" + Guid.NewGuid().ToString("N"));
    private readonly ConcurrentQueue<TimeSpan> _waits = new();
    private readonly List<UpdateProgress> _reports = [];

    public UpdateSegmentedDownloadTests() => Directory.CreateDirectory(_root);

    public void Dispose()
    {
        if (Directory.Exists(_root)) Directory.Delete(_root, recursive: true);
    }

    // Bytes that differ from one place to the next, so that a part written at the wrong offset shows.
    private static byte[] Bytes(int size)
    {
        var bytes = new byte[size];
        new Random(7).NextBytes(bytes);
        return bytes;
    }

    private static string Sha(byte[] bytes) => Convert.ToHexStringLower(SHA256.HashData(bytes));

    private static UpdateInstaller Installer(byte[] bytes, string? sha = null, long? size = null) =>
        new(Name, Url, sha ?? Sha(bytes), size ?? bytes.Length);

    private Task<UpdateDownloadResult> Download(RangeHost host, UpdateInstaller installer, CancellationToken ct = default,
        TimeSpan? stall = null) =>
        UpdateDownloader.DownloadAndVerifyAsync(new HttpClient(host), installer, _reports.Add, ct, _root,
            timing: new UpdateDownloadTiming
            {
                PartStall = stall ?? TimeSpan.FromSeconds(30),
                Wait = (wait, _) => { _waits.Enqueue(wait); return Task.CompletedTask; }
            }).WaitAsync(TimeSpan.FromSeconds(60));

    private string[] Folders() => Directory.GetDirectories(_root);
    private string[] Files() => Directory.GetFiles(_root, "*", SearchOption.AllDirectories);
    private string Folder() => Assert.Single(Folders());
    private string RecordPath() => Path.Combine(Folder(), "download.json");
    private string PartialPath() => Path.Combine(Folder(), Name);
    private long[] Received(byte[] bytes) => DownloadRecord.Load(RecordPath(), PartialPath(), Sha(bytes), bytes.Length)!;
    private long[] Downloading() =>
        _reports.Where(report => report.Stage == UpdateStage.Downloading).Select(report => report.Received).ToArray();

    private static Task<HttpResponseMessage?> Reply(HttpResponseMessage? response) => Task.FromResult(response);
    private static Func<CancellationToken, Task<int>> Reset => _ => throw new IOException("connection reset");
    private static Func<CancellationToken, Task<int>> End => _ => Task.FromResult(0);
    private static Func<CancellationToken, Task<int>> Hang => async ct => { await Task.Delay(Timeout.Infinite, ct); return 0; };

    private static async Task<byte[]> Verified(UpdateDownloadResult result) =>
        await File.ReadAllBytesAsync(Assert.IsType<UpdateVerified>(result).InstallerPath);

    private static string Failed(UpdateDownloadResult result) => Assert.IsType<UpdateDownloadFailed>(result).Message;

    /// <summary>A first try of two parts that brings the first whole and 3000 bytes of the second, then loses the host.</summary>
    private async Task<RangeHost> Interrupted(byte[] bytes)
    {
        var host = new RangeHost(bytes);
        var first = new TaskCompletionSource();
        host.Answer = async (asked, _) =>
        {
            if (asked.From == 0)
                return host.Part(0, asked.To!.Value, new ClosingStream(host.Slice(0, asked.To.Value), () => first.TrySetResult()));
            await first.Task;
            return asked.From == MiB ? host.Cut(asked, 3000, Reset) : throw new HttpRequestException("unreachable");
        };
        Failed(await Download(host, Installer(bytes)));
        return new RangeHost(bytes);
    }

    [Fact]
    public async Task ThePartsAreAskedForAtTheSameTimeAndEachFromTheAssetsAddress()
    {
        var bytes = Bytes(8 * MiB + 11);
        var host = new RangeHost(bytes);
        var together = new TaskCompletionSource();
        var waiting = 0;
        host.Answer = async (_, ct) =>
        {
            if (Interlocked.Increment(ref waiting) == 8) together.SetResult();
            await together.Task.WaitAsync(TimeSpan.FromSeconds(20), ct);
            return null;
        };

        Assert.Equal(bytes, await Verified(await Download(host, Installer(bytes, Sha(bytes).ToUpperInvariant()))));

        var asked = host.Asked.OrderBy(request => request.From).ToArray();
        Assert.Equal(DownloadParts.Split(bytes.Length).Select(part => ((long?)part.Start, (long?)part.Last)),
            asked.Select(request => (request.From, request.To)));
        Assert.All(asked, request => Assert.Equal((Url, "identity"), (request.Url, request.Encoding)));
        var downloading = Downloading();
        Assert.Equal(downloading.Order(), downloading);
        Assert.Equal(bytes.Length, downloading[^1]);
        Assert.All(_reports, report => Assert.Equal(bytes.Length, report.Total));
        Assert.Equal(UpdateStage.Verifying, _reports[^1].Stage);
    }

    [Fact]
    public async Task APartThatBreaksHalfWayResumesFromItsOffset()
    {
        var bytes = Bytes(2 * MiB);
        var host = new RangeHost(bytes);
        var broke = false;
        host.Answer = (asked, _) =>
        {
            if (asked.From != MiB || broke) return Reply(null);
            broke = true;
            return Reply(host.Cut(asked, 1000, Reset));
        };

        Assert.Equal(bytes, await Verified(await Download(host, Installer(bytes))));

        Assert.Equal(3, host.Asked.Count);
        Assert.Contains(host.Asked, request => request.From == MiB + 1000 && request.To == 2 * MiB - 1 && request.Url == Url);
        Assert.Equal([TimeSpan.FromSeconds(1)], _waits);
    }

    [Fact]
    public async Task ABodyThatEndsEarlyIsAskedForAgain()
    {
        var bytes = Bytes(MiB);
        var host = new RangeHost(bytes);
        host.Answer = (asked, _) => Reply(asked.Number == 1 ? host.Cut(asked, 5000, End) : null);

        Assert.Equal(bytes, await Verified(await Download(host, Installer(bytes))));

        Assert.Equal(new long?[] { 0, 5000 }, host.Asked.Select(request => request.From));
    }

    [Fact]
    public async Task APartWithNoDataIsAskedForAgain()
    {
        var bytes = Bytes(2 * MiB);
        var host = new RangeHost(bytes);
        var stalled = false;
        host.Answer = (asked, _) =>
        {
            if (asked.From != 0 || stalled) return Reply(null);
            stalled = true;
            return Reply(host.Cut(asked, 100, Hang));
        };

        // Long enough that a paused runner does not count the healthy part as stalled too.
        Assert.Equal(bytes, await Verified(await Download(host, Installer(bytes), stall: TimeSpan.FromSeconds(3))));

        Assert.Contains(host.Asked, request => request.From == 100 && request.To == MiB - 1);
    }

    [Fact]
    public async Task FiveFailuresWithNoNewByteGiveUpAndKeepWhatArrived()
    {
        var bytes = Bytes(2 * MiB);
        await Interrupted(bytes);

        Assert.Equal([MiB, 3000], Received(bytes));
        Assert.Equal([1, 2, 4, 8], _waits.Select(wait => (int)wait.TotalSeconds).TakeLast(4));
    }

    [Fact]
    public async Task TheGivingUpIsSaidInASentence()
    {
        var host = new RangeHost(Bytes(MiB)) { Answer = (_, _) => throw new HttpRequestException("unreachable") };

        Assert.Contains("could not be reached", Failed(await Download(host, Installer(Bytes(MiB)))));

        Assert.Equal(5, host.Asked.Count);
        Assert.Equal([1, 2, 4, 8], _waits.Select(wait => (int)wait.TotalSeconds));
        Assert.Empty(Folders());
    }

    [Fact]
    public async Task ADownloadInterruptedEarlierAsksOnlyForTheMissingBytes()
    {
        var bytes = Bytes(2 * MiB);
        var host = await Interrupted(bytes);
        var folder = Folder();
        _reports.Clear();

        // A new client and handler: after a restart only the two files are left of the first try.
        var result = await Download(host, Installer(bytes));

        Assert.Equal(bytes, await Verified(result));
        Assert.Equal(folder, Folder());
        var request = Assert.Single(host.Asked);
        Assert.Equal((MiB + 3000L, 2L * MiB - 1), (request.From, request.To));
        Assert.Equal(MiB + 3000, Downloading()[0]);
    }

    [Fact]
    public async Task ARecordOfAnotherReleaseIsDiscarded()
    {
        await Interrupted(Bytes(2 * MiB));
        var old = Folder();
        var other = Bytes(2 * MiB + 1);
        var host = new RangeHost(other);

        var result = await Download(host, Installer(other));

        Assert.Equal(other, await Verified(result));
        Assert.False(Directory.Exists(old));
        Assert.Equal(new long?[] { 0, MiB }, host.Asked.Select(request => request.From).Order());
    }

    [Theory]
    [InlineData("junk")]
    [InlineData("short")]
    public async Task ADamagedRecordOrAShortFileStartsClean(string damage)
    {
        var bytes = Bytes(2 * MiB);
        var host = await Interrupted(bytes);
        if (damage == "junk") File.WriteAllText(RecordPath(), "{");
        else File.WriteAllBytes(PartialPath(), new byte[10]);

        Assert.Equal(bytes, await Verified(await Download(host, Installer(bytes))));

        Assert.Equal(new long?[] { 0, MiB }, host.Asked.Select(request => request.From).Order());
    }

    [Fact]
    public async Task AVerifiedInstallerThatWasNotStartedIsNotDownloadedAgain()
    {
        var bytes = Bytes(2 * MiB);
        Assert.IsType<UpdateVerified>(await Download(new RangeHost(bytes), Installer(bytes)));
        var again = new RangeHost(bytes);

        Assert.Equal(bytes, await Verified(await Download(again, Installer(bytes))));

        Assert.Empty(again.Asked);
    }

    [Theory]
    [InlineData("ok")]
    [InlineData("star")]
    public async Task AHostWithoutRangesIsReadInOneStream(string answer)
    {
        var bytes = Bytes(3 * MiB);
        var host = new RangeHost(bytes);
        host.Answer = (asked, _) =>
        {
            if (asked.From is not { } from) return Reply(null);
            if (answer == "ok") return Reply(RangeHost.Whole(new MemoryStream(bytes)));
            var content = new ByteArrayContent(host.Slice(from, asked.To!.Value));
            content.Headers.TryAddWithoutValidation("Content-Range", $"bytes {from}-{asked.To}/*");
            return Reply(new HttpResponseMessage(HttpStatusCode.PartialContent) { Content = content });
        };

        Assert.Equal(bytes, await Verified(await Download(host, Installer(bytes))));

        Assert.Null(host.Asked.Last().From);
        Assert.Equal(Downloading().Order(), Downloading());
    }

    [Fact]
    public async Task AnUnknownSizeIsReadInOneStreamWithoutARange()
    {
        var bytes = Bytes(3 * MiB);
        var host = new RangeHost(bytes);

        Assert.Equal(bytes, await Verified(await Download(host, Installer(bytes, size: 0))));

        Assert.Null(Assert.Single(host.Asked).From);
    }

    [Fact]
    public async Task ASizeAboveTheResumeCapIsReadInOneStream()
    {
        var bytes = Bytes(MiB);
        var host = new RangeHost(bytes);

        Assert.IsType<UpdateVerified>(await Download(host, Installer(bytes, size: DownloadParts.MaxBytes + 1)));

        Assert.Null(Assert.Single(host.Asked).From);
    }

    [Fact]
    public async Task ALateAnswerWithoutRangesKeepsWhatArrivedUntilTheWholeFileIsIn()
    {
        var bytes = Bytes(2 * MiB);
        var host = await Interrupted(bytes);
        host.Answer = (asked, _) => Reply(RangeHost.Whole(asked.From is null
            ? new CutStream(bytes[..10], Reset) : new MemoryStream(bytes)));

        Failed(await Download(host, Installer(bytes)));

        Assert.Equal([MiB, 3000], Received(bytes));
        Assert.Equal(bytes[..MiB], File.ReadAllBytes(PartialPath())[..MiB]);
        Assert.Equal(2, Files().Length);
    }

    [Theory]
    [InlineData("bytes 1-1048575/1048576")]
    [InlineData("bytes 0-1048575/1048577")]
    [InlineData("items 0-1048575/1048576")]
    [InlineData(null)]
    public async Task AnAnswerForOtherBytesOrAnotherFileIsRefused(string? contentRange)
    {
        var bytes = Bytes(MiB);
        var host = new RangeHost(bytes);
        host.Answer = (_, _) =>
        {
            var content = new ByteArrayContent(bytes);
            if (contentRange is not null) content.Headers.TryAddWithoutValidation("Content-Range", contentRange);
            return Reply(new HttpResponseMessage(HttpStatusCode.PartialContent) { Content = content });
        };

        Assert.Contains("other than the part", Failed(await Download(host, Installer(bytes))));

        Assert.Single(host.Asked);
        Assert.Empty(Folders());
    }

    [Theory]
    // A redirect the handler would not follow (https to http) comes back as its status.
    [InlineData(302, 1)]
    [InlineData(403, 1)]
    [InlineData(404, 1)]
    [InlineData(429, 1)]
    [InlineData(408, 5)]
    [InlineData(500, 5)]
    [InlineData(503, 5)]
    public async Task OnlyAStatusThatMayPassIsAskedAgain(int status, int requests)
    {
        var host = new RangeHost(Bytes(MiB))
        {
            Answer = (_, _) => Reply(new HttpResponseMessage((HttpStatusCode)status))
        };

        Assert.Contains($"status {status}", Failed(await Download(host, Installer(Bytes(MiB)))));

        Assert.Equal(requests, host.Asked.Count);
    }

    [Fact]
    public async Task AServerThatSendsMoreThanAskedIsCutOffAtThePartsEnd()
    {
        var bytes = Bytes(2 * MiB);
        var host = new RangeHost(bytes);
        host.Answer = (asked, _) => Reply(host.Part(asked.From!.Value, bytes.Length - 1,
            new MemoryStream([.. bytes[(int)asked.From.Value..], .. new byte[5000]])));

        Assert.Equal(bytes, await Verified(await Download(host, Installer(bytes))));
    }

    [Fact]
    public async Task AChecksumMismatchDeletesTheFileAndItsRecord()
    {
        var bytes = Bytes(2 * MiB);

        Assert.Contains("did not match the checksum",
            Failed(await Download(new RangeHost(bytes), Installer(bytes, sha: Sha([1])))));

        Assert.Empty(Files());
        Assert.Empty(Folders());
    }

    [Fact]
    public async Task ACanceledDownloadKeepsWhatArrivedAndTheNextContinues()
    {
        var bytes = Bytes(MiB);
        var host = new RangeHost(bytes);
        using var cancellation = new CancellationTokenSource();
        host.Answer = (asked, _) => Reply(host.Cut(asked, 400, async ct =>
        {
            cancellation.Cancel();
            return await Hang(ct);
        }));

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => Download(host, Installer(bytes), cancellation.Token));

        Assert.Equal([400], Received(bytes));
        var next = new RangeHost(bytes);
        Assert.Equal(bytes, await Verified(await Download(next, Installer(bytes))));
        Assert.Equal(400, Assert.Single(next.Asked).From);
    }

    [Fact]
    public async Task APartialOlderThanSevenDaysIsNotContinued()
    {
        var bytes = Bytes(2 * MiB);
        var host = await Interrupted(bytes);
        var old = Folder();
        File.SetLastWriteTimeUtc(RecordPath(), DateTime.UtcNow.AddDays(-8));

        Assert.Equal(bytes, await Verified(await Download(host, Installer(bytes))));

        Assert.False(Directory.Exists(old));
        Assert.Equal(2, host.Asked.Count);
    }

    [Fact]
    public async Task APartialSixDaysOldIsStillContinued()
    {
        var bytes = Bytes(2 * MiB);
        var host = await Interrupted(bytes);
        File.SetLastWriteTimeUtc(RecordPath(), DateTime.UtcNow.AddDays(-6));
        Directory.SetLastWriteTimeUtc(Folder(), DateTime.UtcNow.AddDays(-6));

        Assert.IsType<UpdateVerified>(await Download(host, Installer(bytes)));

        Assert.Single(host.Asked);
    }

    private static UpdateAvailable Offer(UpdateInstaller? installer) =>
        new(new AppVersion(0, 13, 0), "https://github.com/x", installer,
            ((UpdateAvailable)UpdateChecker.Evaluate("""[{"tag_name":"v0.13.0","draft":false,"prerelease":false,"assets":[]}]""",
                new AppVersion(0, 12, 0), "x64")).Notes);

    [Fact]
    public async Task ACheckRemovesAPartialOnlyWhenTheOfferedReleaseIsAnother()
    {
        var bytes = Bytes(2 * MiB);
        await Interrupted(bytes);
        var folder = Folder();

        UpdateDownloader.Prune(new UpdateCheckFailed("offline"), _root);
        UpdateDownloader.Prune(Offer(Installer(bytes)), _root);
        UpdateDownloader.Prune(Offer(null), _root);
        Assert.True(Directory.Exists(folder));

        UpdateDownloader.Prune(Offer(Installer(bytes, sha: Sha([1]))), _root);
        Assert.False(Directory.Exists(folder));
    }

    [Fact]
    public async Task ACheckThatFindsNothingNewerRemovesThePartial()
    {
        await Interrupted(Bytes(2 * MiB));

        UpdateDownloader.Prune(new UpToDate(new AppVersion(0, 13, 0)), _root);

        Assert.Empty(Folders());
    }

    [Fact]
    public async Task ACheckRemovesAWeekOldPartialEvenWhenItFails()
    {
        await Interrupted(Bytes(2 * MiB));
        File.SetLastWriteTimeUtc(RecordPath(), DateTime.UtcNow.AddDays(-8));

        UpdateDownloader.Prune(new UpdateCheckFailed("offline"), _root);

        Assert.Empty(Folders());
    }

    [Fact]
    public async Task ACheckLeavesADownloadThatIsRunningAlone()
    {
        var bytes = Bytes(MiB);
        var host = new RangeHost(bytes);
        var go = new TaskCompletionSource();
        var started = new TaskCompletionSource();
        host.Answer = async (_, _) => { started.SetResult(); await go.Task; return null; };
        var download = Download(host, Installer(bytes));
        await started.Task;

        UpdateDownloader.Prune(new UpToDate(new AppVersion(0, 13, 0)), _root);
        go.SetResult();

        Assert.Equal(bytes, await Verified(await download));
    }

    [Fact]
    public async Task OnceTheInstallerHasStartedItsRecordGoesAndTheRunningFileStays()
    {
        var bytes = Bytes(2 * MiB);
        var verified = Assert.IsType<UpdateVerified>(await Download(new RangeHost(bytes), Installer(bytes)));

        UpdateDownloader.InstallerStarted(verified.InstallerPath);

        Assert.Equal([verified.InstallerPath], Files());
        // A later download must not write over an installer that may still be running.
        var again = new RangeHost(bytes);
        var next = Assert.IsType<UpdateVerified>(await Download(again, Installer(bytes)));
        Assert.NotEqual(verified.InstallerPath, next.InstallerPath);
        Assert.Equal(2, again.Asked.Count);
    }
}
