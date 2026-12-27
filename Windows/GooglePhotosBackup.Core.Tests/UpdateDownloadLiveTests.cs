using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using GooglePhotosBackup.Core;
using Xunit;
using Xunit.Abstractions;

namespace GooglePhotosBackup.Core.Tests;

public sealed class LiveDownloadFactAttribute : FactAttribute
{
    public LiveDownloadFactAttribute()
    {
        if (Environment.GetEnvironmentVariable("UPDATE_DOWNLOAD_LIVE") != "1")
            Skip = "Downloads a release from GitHub; set UPDATE_DOWNLOAD_LIVE=1 to run it.";
    }
}

/// <summary>Run by hand, never by CI:
/// UPDATE_DOWNLOAD_LIVE=1 dotnet test Windows/GooglePhotosBackup.Core.Tests --filter UpdateDownloadLiveTests
/// --logger "console;verbosity=detailed"
/// The lines arrive when the test ends; set UPDATE_DOWNLOAD_LIVE_LOG to a file to follow it while it runs.</summary>
public sealed class UpdateDownloadLiveTests(ITestOutputHelper output)
{
    private const string Tag = "v0.12.0";

    private readonly Lock _writing = new();

    private void Say(string line)
    {
        lock (_writing)
        {
            output.WriteLine(line);
            if (Environment.GetEnvironmentVariable("UPDATE_DOWNLOAD_LIVE_LOG") is { Length: > 0 } path)
                File.AppendAllText(path, line + Environment.NewLine);
        }
    }

    /// <summary>What each request came back with, after the handler has followed the redirect.</summary>
    private sealed class Log(HttpMessageHandler inner, Action<string> write) : DelegatingHandler(inner)
    {
        public ConcurrentQueue<HttpStatusCode> Statuses { get; } = new();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            var asked = request.Headers.Range?.ToString() ?? "whole file";
            var clock = Stopwatch.StartNew();
            try
            {
                var response = await base.SendAsync(request, ct);
                Statuses.Enqueue(response.StatusCode);
                write($"{asked}: {(int)response.StatusCode} from {response.RequestMessage?.RequestUri?.Host} after {clock.Elapsed.TotalSeconds:0.0} s");
                return response;
            }
            catch (Exception error)
            {
                write($"{asked}: {error.GetType().Name} after {clock.Elapsed.TotalSeconds:0.0} s");
                throw;
            }
        }
    }

    [LiveDownloadFact]
    public async Task ThePublishedInstallerArrivesInPartsAndMatchesItsDigest()
    {
        using var api = new HttpClient();
        api.DefaultRequestHeaders.UserAgent.ParseAdd("GooglePhotosBackup-Windows-check");
        var release = await api.GetStringAsync($"https://api.github.com/repos/{UpdateChecker.Repository}/releases/tags/{Tag}");
        var installer = Assert.IsType<UpdateAvailable>(
            UpdateChecker.Evaluate($"[{release}]", new AppVersion(0, 0, 1), "x64")).Installer;
        Assert.NotNull(installer);

        var root = Directory.CreateTempSubdirectory("gpb-live-download-").FullName;
        try
        {
            var clock = Stopwatch.StartNew();
            var log = new Log(UpdateConnection.CreateHandler(), line => Say($"[{clock.Elapsed.TotalSeconds,6:0.0}] {line}"));
            using var http = new HttpClient(log) { Timeout = TimeSpan.FromSeconds(60) };
            var shown = -10.0;
            var result = await UpdateDownloader.DownloadAndVerifyAsync(http, installer, progress =>
            {
                if (clock.Elapsed.TotalSeconds - shown < 10) return;
                shown = clock.Elapsed.TotalSeconds;
                Say($"[{shown,6:0.0}] {progress.Stage} {progress.Received:N0} of {progress.Total:N0}");
            }, CancellationToken.None, root);
            clock.Stop();

            var verified = Assert.IsType<UpdateVerified>(result);
            var bytes = new FileInfo(verified.InstallerPath).Length;
            await using var file = File.OpenRead(verified.InstallerPath);
            var sha256 = Convert.ToHexStringLower(await SHA256.HashDataAsync(file));
            Say($"{bytes:N0} bytes in {clock.Elapsed.TotalSeconds:0.0} s = {bytes / clock.Elapsed.TotalSeconds:N0} bytes/s");
            Say($"downloaded {sha256}");
            Say($"listed     {installer.Sha256}");
            Assert.Equal(installer.Sha256, sha256);
            // A host that ignored the ranges would have answered 200, and the download would have used one connection.
            Assert.All(log.Statuses, status => Assert.Equal(HttpStatusCode.PartialContent, status));
        }
        finally { Directory.Delete(root, recursive: true); }
    }
}
