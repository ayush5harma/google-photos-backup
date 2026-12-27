using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json.Nodes;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

internal sealed class StubHandler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
{
    public List<HttpRequestMessage> Requests { get; } = [];

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        Requests.Add(request);
        return Task.FromResult(respond(request));
    }
}

public sealed class UpdateCheckerTests
{
    private const string Digest = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    private static readonly AppVersion Running = new(0, 6, 4);

    private static JsonObject Asset(string name, string? digest = Digest, string? url = null) => new()
    {
        ["name"] = name,
        ["size"] = 123456,
        ["digest"] = digest,
        ["browser_download_url"] = url ?? $"https://github.com/ayush5harma/google-photos-backup/releases/download/v9/{name}",
    };

    private static string Installer(string version, string arch) => $"Google-Photos-Backup-{version}-Windows-{arch}-Setup.exe";

    private static JsonObject Release(string tag, bool draft = false, bool prerelease = false, params JsonObject[] assets) => new()
    {
        ["tag_name"] = tag,
        ["draft"] = draft,
        ["prerelease"] = prerelease,
        ["assets"] = new JsonArray(assets.Select(asset => (JsonNode)asset.DeepClone()).ToArray()),
    };

    private static JsonObject FullRelease(string version) =>
        Release("v" + version, assets: [Asset(Installer(version, "x64")), Asset(Installer(version, "arm64"), "sha256:" + new string('a', 64))]);

    private static string List(params JsonObject[] releases) =>
        new JsonArray(releases.Select(release => (JsonNode)release.DeepClone()).ToArray()).ToJsonString();

    private static UpdateCheckResult Evaluate(string json, string arch = "x64", AppVersion? current = null) =>
        UpdateChecker.Evaluate(json, current ?? Running, arch);

    [Theory]
    [InlineData("0.10.0", "0.9.9")]
    [InlineData("1.0.0", "0.99.99")]
    [InlineData("0.6.10", "0.6.9")]
    [InlineData("0.6.5", "0.6.4")]
    public void VersionsCompareByNumberNotByText(string higher, string lower)
    {
        Assert.True(AppVersion.TryParse(higher, out var a));
        Assert.True(AppVersion.TryParse(lower, out var b));
        Assert.True(a > b);
        Assert.True(b < a);
        Assert.False(b > a);
        Assert.Equal(0, a.CompareTo(a));
        Assert.Equal(higher, a.ToString());
    }

    [Theory]
    [InlineData("v0.6.4")]
    [InlineData("v10.20.30")]
    [InlineData("v0.06.4")]
    public void StableTagsParse(string tag) => Assert.True(AppVersion.TryParseTag(tag, out _));

    [Theory]
    [InlineData("0.6.4")]
    [InlineData("V0.6.4")]
    [InlineData(" v0.6.4")]
    [InlineData("v0.6")]
    [InlineData("v0.6.4.1")]
    [InlineData("v0.6.4-preview.2")]
    [InlineData("v0.6.4-ios-preview.1")]
    [InlineData("v0.6.x")]
    [InlineData("v0.6.-1")]
    [InlineData("v0..4")]
    [InlineData("v0.6.4\n")]
    [InlineData("v0.6.99999999999")]
    [InlineData("v٣.0.0")]
    [InlineData("v")]
    [InlineData("")]
    [InlineData(null)]
    public void AnythingElseIsNotAStableTag(string? tag) => Assert.False(AppVersion.TryParseTag(tag, out _));

    [Fact]
    public void ANewerStableReleaseIsOfferedWithItsVerifiedInstaller()
    {
        var result = Evaluate(List(FullRelease("0.6.4"), FullRelease("0.7.0")));
        var available = Assert.IsType<UpdateAvailable>(result);
        Assert.Equal(new AppVersion(0, 7, 0), available.Latest);
        Assert.Equal("https://github.com/ayush5harma/google-photos-backup/releases/tag/v0.7.0", available.ReleaseUrl);
        Assert.NotNull(available.Installer);
        Assert.Equal(Installer("0.7.0", "x64"), available.Installer.Name);
        Assert.Equal(Digest["sha256:".Length..], available.Installer.Sha256);
        Assert.Equal(123456, available.Installer.Size);
        Assert.Equal("Photos Backup 0.7.0 is available.", available.Message);
    }

    [Fact]
    public void TheHighestVersionWinsWhateverTheListOrder()
    {
        var result = Evaluate(List(FullRelease("0.9.9"), FullRelease("0.10.0"), FullRelease("0.6.5")), current: new AppVersion(0, 6, 4));
        Assert.Equal(new AppVersion(0, 10, 0), Assert.IsType<UpdateAvailable>(result).Latest);
    }

    [Fact]
    public void TheRunningVersionIsNotNewerThanItself()
    {
        var same = Assert.IsType<UpToDate>(Evaluate(List(FullRelease("0.6.4"), FullRelease("0.6.3"))));
        Assert.Equal("Photos Backup 0.6.4 is the newest version.", same.Message);
        Assert.IsType<UpToDate>(Evaluate(List(FullRelease("0.6.3")))); // a build ahead of every release
    }

    [Fact]
    public void DraftsPreReleasesAndOddTagsAreNeverOffered()
    {
        var json = List(
            Release("v0.9.0", draft: true, assets: [Asset(Installer("0.9.0", "x64"))]),
            Release("v0.9.1", prerelease: true, assets: [Asset(Installer("0.9.1", "x64"))]),
            Release("v0.9.2-preview.2"),
            Release("v0.9.3-ios-preview.1"),
            Release("0.9.4"),
            Release("v0.9"),
            Release("v1.0.0.0"),
            FullRelease("0.6.4"));
        Assert.IsType<UpToDate>(Evaluate(json));
    }

    [Fact]
    public void AReleaseThatDoesNotSayItIsFinalIsNotOffered()
    {
        var missingFlags = new JsonObject { ["tag_name"] = "v0.9.0", ["assets"] = new JsonArray() };
        Assert.IsType<UpToDate>(Evaluate(List(missingFlags, FullRelease("0.6.4"))));
    }

    [Fact]
    public void AnInstallerForAnotherArchitectureIsNotUsed()
    {
        var json = List(Release("v0.7.0", assets: [Asset(Installer("0.7.0", "arm64"))]));
        var available = Assert.IsType<UpdateAvailable>(Evaluate(json, "x64"));
        Assert.Null(available.Installer);
        Assert.Contains("no installer this app can verify", available.Message);
        Assert.Equal("https://github.com/ayush5harma/google-photos-backup/releases/tag/v0.7.0", available.ReleaseUrl);
        Assert.Equal(Installer("0.7.0", "arm64"), Assert.IsType<UpdateAvailable>(Evaluate(json, "arm64")).Installer!.Name);
    }

    [Theory]
    [InlineData("Google-Photos-Backup-0.6.9-Windows-x64-Setup.exe")]
    [InlineData("Google-Photos-Backup-0.7.0-Windows-x64-Setup.exe.sha256")]
    [InlineData("Google-Photos-Backup-0.7.0-Windows-x64.zip")]
    [InlineData("google-photos-backup-0.7.0-windows-x64-setup.exe")]
    [InlineData("Other-0.7.0-Windows-x64-Setup.exe")]
    public void OnlyTheExactInstallerNameIsUsed(string name)
    {
        var json = List(Release("v0.7.0", assets: [Asset(name)]));
        Assert.Null(Assert.IsType<UpdateAvailable>(Evaluate(json)).Installer);
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("sha256:")]
    [InlineData("sha256:abcd")]
    [InlineData("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")]
    [InlineData("sha1:0123456789abcdef0123456789abcdef01234567")]
    [InlineData("SHA256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")]
    [InlineData("sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde")]
    [InlineData("sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0")]
    [InlineData("sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdeg")]
    [InlineData("sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde ")]
    public void AMissingOrMalformedDigestRefusesTheInstaller(string? digest)
    {
        var json = List(Release("v0.7.0", assets: [Asset(Installer("0.7.0", "x64"), digest)]));
        Assert.Null(Assert.IsType<UpdateAvailable>(Evaluate(json)).Installer);
    }

    [Fact]
    public void AnAssetWithNoDigestFieldAtAllIsRefused()
    {
        var asset = Asset(Installer("0.7.0", "x64"));
        asset.Remove("digest");
        Assert.Null(Assert.IsType<UpdateAvailable>(Evaluate(List(Release("v0.7.0", assets: [asset])))).Installer);
    }

    [Fact]
    public void AnUppercaseDigestIsAcceptedAndNormalized()
    {
        var upper = "sha256:" + new string('A', 32) + new string('B', 32);
        var json = List(Release("v0.7.0", assets: [Asset(Installer("0.7.0", "x64"), upper)]));
        Assert.Equal(new string('a', 32) + new string('b', 32), Assert.IsType<UpdateAvailable>(Evaluate(json)).Installer!.Sha256);
    }

    [Theory]
    [InlineData("http://github.com/ayush5harma/google-photos-backup/releases/download/v0.7.0/x.exe")]
    [InlineData("https://example.com/x.exe")]
    [InlineData("https://github.com.example.com/x.exe")]
    [InlineData("https://notgithub.com/x.exe")]
    [InlineData("https://api.github.com/x.exe")]
    [InlineData("https://github.com@example.com/x.exe")]
    [InlineData("https://user:pass@github.com/x.exe")]
    [InlineData("https://github.com:8443/x.exe")]
    [InlineData("https://example.com/github.com/x.exe")]
    [InlineData("//github.com/x.exe")]
    [InlineData("/ayush5harma/x.exe")]
    [InlineData("ftp://github.com/x.exe")]
    [InlineData("")]
    public void ADownloadAddressThatIsNotHttpsGitHubIsRefused(string url)
    {
        Assert.False(UpdateChecker.IsAcceptableDownloadUrl(url));
        var json = List(Release("v0.7.0", assets: [Asset(Installer("0.7.0", "x64"), url: url)]));
        Assert.Null(Assert.IsType<UpdateAvailable>(Evaluate(json)).Installer);
    }

    [Fact]
    public void AMissingDownloadAddressIsRefused()
    {
        Assert.False(UpdateChecker.IsAcceptableDownloadUrl(null));
        Assert.True(UpdateChecker.IsAcceptableDownloadUrl("https://github.com/ayush5harma/google-photos-backup/releases/download/v0.7.0/x.exe"));
        Assert.True(UpdateChecker.IsAcceptableDownloadUrl("https://GitHub.com/ayush5harma/x.exe"));
    }

    [Fact]
    public void ABadFirstAssetDoesNotHideAGoodOne()
    {
        var name = Installer("0.7.0", "x64");
        var json = List(Release("v0.7.0", assets: [Asset(name, "sha256:bad"), Asset(name)]));
        Assert.NotNull(Assert.IsType<UpdateAvailable>(Evaluate(json)).Installer);
    }

    [Theory]
    [InlineData("not json")]
    [InlineData("")]
    [InlineData("{}")]
    [InlineData("{\"message\":\"Not Found\"}")]
    [InlineData("[]")]
    [InlineData("[1,\"x\",null,{}]")]
    public void AnUnreadableOrEmptyAnswerIsAFailureWithAReason(string json)
    {
        var failed = Assert.IsType<UpdateCheckFailed>(Evaluate(json));
        Assert.StartsWith("The update check failed: ", failed.Message);
    }

    [Fact]
    public void AnUnknownArchitectureIsAFailureNotAGuess()
    {
        Assert.IsType<UpdateCheckFailed>(Evaluate(List(FullRelease("0.7.0")), "x86"));
    }

    [Fact]
    public async Task TheCheckAsksGitHubForTheReleaseListAndAnswersInPlainWords()
    {
        var handler = new StubHandler(_ => new HttpResponseMessage(HttpStatusCode.OK)
        { Content = new StringContent(List(FullRelease("0.7.0")), Encoding.UTF8, "application/json") });
        using var http = new HttpClient(handler);
        var result = await UpdateChecker.CheckAsync(http, Running, "x64", CancellationToken.None);
        Assert.IsType<UpdateAvailable>(result);
        var request = Assert.Single(handler.Requests);
        Assert.Equal(UpdateChecker.ReleasesUrl, request.RequestUri!.ToString());
        Assert.Equal("https://api.github.com/repos/ayush5harma/google-photos-backup/releases?per_page=30", UpdateChecker.ReleasesUrl);
        Assert.NotEmpty(request.Headers.UserAgent);
    }

    [Theory]
    [InlineData(HttpStatusCode.Forbidden, "limiting requests")]
    [InlineData(HttpStatusCode.TooManyRequests, "limiting requests")]
    [InlineData(HttpStatusCode.NotFound, "status 404")]
    [InlineData(HttpStatusCode.InternalServerError, "status 500")]
    public async Task AnErrorStatusIsAFailureWithAReason(HttpStatusCode status, string expected)
    {
        using var http = new HttpClient(new StubHandler(_ => new HttpResponseMessage(status)));
        var failed = Assert.IsType<UpdateCheckFailed>(await UpdateChecker.CheckAsync(http, Running, "x64", CancellationToken.None));
        Assert.Contains(expected, failed.Message);
    }

    [Fact]
    public async Task AnUnreachableGitHubIsAFailureWithAReason()
    {
        using var http = new HttpClient(new StubHandler(_ => throw new HttpRequestException("offline")));
        var failed = Assert.IsType<UpdateCheckFailed>(await UpdateChecker.CheckAsync(http, Running, "x64", CancellationToken.None));
        Assert.Contains("could not be reached", failed.Message);
    }

    [Fact]
    public async Task AnOversizedAnswerIsRefusedWithoutBeingParsed()
    {
        using var http = new HttpClient(new StubHandler(_ => new HttpResponseMessage(HttpStatusCode.OK)
        { Content = new StringContent("[" + new string(' ', 6 * 1024 * 1024) + "]") }));
        var failed = Assert.IsType<UpdateCheckFailed>(await UpdateChecker.CheckAsync(http, Running, "x64", CancellationToken.None));
        Assert.Contains("larger than expected", failed.Message);
    }

    /// <summary>Headers at once, then nothing: HttpClient's own timeout no longer counts by then.</summary>
    [Fact]
    public async Task ABodyThatStallsIsAFailureWithAReasonNotAWaitForEver()
    {
        using var http = new HttpClient(new StubHandler(_ => new HttpResponseMessage(HttpStatusCode.OK)
        { Content = new StreamContent(new StalledStream()) }));

        var check = UpdateChecker.CheckAsync(http, Running, "x64", CancellationToken.None, TimeSpan.FromMilliseconds(200));
        var failed = Assert.IsType<UpdateCheckFailed>(await check.WaitAsync(TimeSpan.FromSeconds(10)));

        Assert.Contains("did not answer in time", failed.Message);
    }

    private sealed class StalledStream : MemoryStream
    {
        public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            await Task.Delay(Timeout.Infinite, cancellationToken);
            return 0;
        }

        public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
            ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();
    }

    [Fact]
    public async Task ACanceledCheckThrowsInsteadOfReportingAFailure()
    {
        using var http = new HttpClient(new StubHandler(_ => new HttpResponseMessage(HttpStatusCode.OK)));
        using var cancellation = new CancellationTokenSource();
        await cancellation.CancelAsync();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(
            () => UpdateChecker.CheckAsync(http, Running, "x64", cancellation.Token));
    }

    [Fact]
    public void TheInstallerIsStartedSilentlyAndAsksToRelaunch()
    {
        Assert.Contains("/SILENT", UpdateInstallerCommand.Arguments);
        Assert.Contains("/relaunch=1", UpdateInstallerCommand.Arguments);
        Assert.Contains("/NORESTART", UpdateInstallerCommand.Arguments);
        Assert.DoesNotContain("/VERYSILENT", UpdateInstallerCommand.Arguments);
    }

    [Fact]
    public void ThisProcessHasAnInstallerArchitecture()
    {
        Assert.Contains(UpdateChecker.CurrentArchitecture(), new[] { "x64", "arm64" });
    }
}
