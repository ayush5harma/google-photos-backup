using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>Streams its bytes with no Content-Length, like a chunked answer.</summary>
internal sealed class UnknownLengthContent(byte[] bytes) : HttpContent
{
    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) =>
        stream.WriteAsync(bytes, 0, bytes.Length);

    protected override bool TryComputeLength(out long length)
    {
        length = 0;
        return false;
    }
}

public sealed class UpdateDownloaderTests : IDisposable
{
    private const string Url = "https://github.com/ayush5harma/google-photos-backup/releases/download/v0.7.0/Google-Photos-Backup-0.7.0-Windows-x64-Setup.exe";
    private readonly string _root = Path.Combine(Path.GetTempPath(), "gpb-update-tests-" + Guid.NewGuid().ToString("N"));
    private readonly byte[] _bytes = Enumerable.Range(0, 300_000).Select(i => (byte)(i * 31 % 251)).ToArray();

    public UpdateDownloaderTests() => Directory.CreateDirectory(_root);

    public void Dispose()
    {
        if (Directory.Exists(_root)) Directory.Delete(_root, recursive: true);
    }

    private UpdateInstaller Installer(string? sha256 = null, string url = Url) =>
        new("Google-Photos-Backup-0.7.0-Windows-x64-Setup.exe", url,
            sha256 ?? Convert.ToHexStringLower(SHA256.HashData(_bytes)), _bytes.Length);

    private static HttpClient Client(Func<HttpRequestMessage, HttpResponseMessage> respond) => new(new StubHandler(respond));

    private HttpClient Serving() => Client(_ => new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(_bytes) });

    private string[] Leftovers() => Directory.GetFileSystemEntries(_root, "*", SearchOption.AllDirectories);

    [Fact]
    public async Task AMatchingDownloadIsKeptInANewFolderAndReportsProgress()
    {
        var reports = new List<UpdateProgress>();
        using var http = Serving();
        var result = await UpdateDownloader.DownloadAndVerifyAsync(http, Installer(), reports.Add, CancellationToken.None, _root);

        var verified = Assert.IsType<UpdateVerified>(result);
        Assert.Equal(_bytes, await File.ReadAllBytesAsync(verified.InstallerPath));
        Assert.Equal(_root, Path.GetDirectoryName(Path.GetDirectoryName(verified.InstallerPath)));
        Assert.Equal(Installer().Name, Path.GetFileName(verified.InstallerPath));
        Assert.Contains(reports, report => report.Stage == UpdateStage.Downloading && report.Received == _bytes.Length && report.Total == _bytes.Length);
        Assert.Equal(UpdateStage.Verifying, reports[^1].Stage);
        Assert.True(reports.Count(report => report.Stage == UpdateStage.Downloading) > 1);
    }

    [Fact]
    public async Task TheChecksumComparisonIgnoresCase()
    {
        using var http = Serving();
        var result = await UpdateDownloader.DownloadAndVerifyAsync(http, Installer(Convert.ToHexString(SHA256.HashData(_bytes))),
            null, CancellationToken.None, _root);
        Assert.IsType<UpdateVerified>(result);
    }

    [Fact]
    public async Task AChecksumMismatchDeletesTheFileAndSaysSo()
    {
        var reports = new List<UpdateProgress>();
        using var http = Serving();
        var wrong = new string('0', 64);
        var result = await UpdateDownloader.DownloadAndVerifyAsync(http, Installer(wrong), reports.Add, CancellationToken.None, _root);

        var failed = Assert.IsType<UpdateDownloadFailed>(result);
        Assert.Contains("did not match the checksum", failed.Message);
        Assert.Contains("deleted", failed.Message);
        Assert.Empty(Leftovers());
        Assert.Equal(UpdateStage.Verifying, reports[^1].Stage);
    }

    [Fact]
    public async Task AnAnswerLargerThanTheCapIsRefusedByItsHeader()
    {
        using var http = Client(_ =>
        {
            var content = new ByteArrayContent(_bytes);
            content.Headers.ContentLength = UpdateDownloader.MaxInstallerBytes + 1;
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = content };
        });
        var failed = Assert.IsType<UpdateDownloadFailed>(
            await UpdateDownloader.DownloadAndVerifyAsync(http, Installer(), null, CancellationToken.None, _root));
        Assert.Contains("500 MB", failed.Message);
        Assert.Empty(Leftovers());
    }

    [Fact]
    public async Task AStreamPastTheCapIsStoppedEvenWithoutAHeader()
    {
        using var http = Client(_ => new HttpResponseMessage(HttpStatusCode.OK) { Content = new UnknownLengthContent(_bytes) });
        var failed = Assert.IsType<UpdateDownloadFailed>(
            await UpdateDownloader.DownloadAndVerifyAsync(http, Installer(), null, CancellationToken.None, _root, maxBytes: 100_000));
        Assert.Contains("larger than", failed.Message);
        Assert.Empty(Leftovers());
    }

    [Fact]
    public async Task ADownloadWithNoLengthHeaderStillVerifies()
    {
        using var http = Client(_ => new HttpResponseMessage(HttpStatusCode.OK) { Content = new UnknownLengthContent(_bytes) });
        var reports = new List<UpdateProgress>();
        Assert.IsType<UpdateVerified>(
            await UpdateDownloader.DownloadAndVerifyAsync(http, Installer(), reports.Add, CancellationToken.None, _root));
        Assert.All(reports, report => Assert.Null(report.Total));
    }

    [Fact]
    public async Task AnErrorStatusLeavesNothingBehind()
    {
        using var http = Client(_ => new HttpResponseMessage(HttpStatusCode.NotFound));
        var failed = Assert.IsType<UpdateDownloadFailed>(
            await UpdateDownloader.DownloadAndVerifyAsync(http, Installer(), null, CancellationToken.None, _root));
        Assert.Contains("status 404", failed.Message);
        Assert.Empty(Leftovers());
    }

    [Fact]
    public async Task ALostConnectionLeavesNothingBehind()
    {
        using var http = Client(_ => throw new HttpRequestException("reset"));
        var failed = Assert.IsType<UpdateDownloadFailed>(
            await UpdateDownloader.DownloadAndVerifyAsync(http, Installer(), null, CancellationToken.None, _root));
        Assert.Contains("could not be reached", failed.Message);
        Assert.Empty(Leftovers());
    }

    [Theory]
    [InlineData("http://github.com/x/Google-Photos-Backup-0.7.0-Windows-x64-Setup.exe", null)]
    [InlineData("https://example.com/Google-Photos-Backup-0.7.0-Windows-x64-Setup.exe", null)]
    [InlineData(Url, "not-a-checksum")]
    [InlineData(Url, "")]
    public async Task AnInstallerTheCheckerWouldRefuseIsNeverRequested(string url, string? sha256)
    {
        using var http = Client(_ => throw new InvalidOperationException("The network must not be touched."));
        var result = await UpdateDownloader.DownloadAndVerifyAsync(http, Installer(sha256, url), null, CancellationToken.None, _root);
        Assert.IsType<UpdateDownloadFailed>(result);
        Assert.Empty(Leftovers());
    }

    [Fact]
    public async Task ACanceledDownloadThrowsAndCleansUp()
    {
        using var cancellation = new CancellationTokenSource();
        using var http = Client(_ =>
        {
            cancellation.Cancel();
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(_bytes) };
        });
        await Assert.ThrowsAnyAsync<OperationCanceledException>(
            () => UpdateDownloader.DownloadAndVerifyAsync(http, Installer(), null, cancellation.Token, _root));
        Assert.Empty(Leftovers());
    }

    [Fact]
    public async Task FoldersFromEarlierUpdatesAreClearedOnceStaleAndNotBefore()
    {
        var stale = Directory.CreateDirectory(Path.Combine(_root, "GooglePhotosBackup-Update-old"));
        var recent = Directory.CreateDirectory(Path.Combine(_root, "GooglePhotosBackup-Update-new"));
        var unrelated = Directory.CreateDirectory(Path.Combine(_root, "SomethingElse-old"));
        File.WriteAllText(Path.Combine(stale.FullName, "Setup.exe"), "x");
        foreach (var folder in new[] { stale, unrelated }) Directory.SetLastWriteTimeUtc(folder.FullName, DateTime.UtcNow.AddDays(-3));

        using var http = Serving();
        Assert.IsType<UpdateVerified>(await UpdateDownloader.DownloadAndVerifyAsync(http, Installer(), null, CancellationToken.None, _root));

        Assert.False(Directory.Exists(stale.FullName));
        Assert.True(Directory.Exists(recent.FullName));
        Assert.True(Directory.Exists(unrelated.FullName));
    }

    [Fact]
    public async Task DiscardRemovesOnlyAFolderTheDownloaderMade()
    {
        using var http = Serving();
        var verified = Assert.IsType<UpdateVerified>(
            await UpdateDownloader.DownloadAndVerifyAsync(http, Installer(), null, CancellationToken.None, _root));
        var elsewhere = Directory.CreateDirectory(Path.Combine(_root, "keep-me"));
        var file = Path.Combine(elsewhere.FullName, "important.txt");
        File.WriteAllText(file, "x");

        UpdateDownloader.Discard(file);
        Assert.True(File.Exists(file));
        UpdateDownloader.Discard(verified.InstallerPath);
        Assert.False(File.Exists(verified.InstallerPath));
        Assert.False(Directory.Exists(Path.GetDirectoryName(verified.InstallerPath)));
    }
}
