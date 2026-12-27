using System.Globalization;
using System.Net;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace GooglePhotosBackup.Core;

/// <summary>A release version of exactly three numbers; compared numerically, never as text.</summary>
public readonly record struct AppVersion(int Major, int Minor, int Patch) : IComparable<AppVersion>
{
    public static bool TryParse(string? text, out AppVersion version)
    {
        version = default;
        var parts = text?.Split('.');
        if (parts is not { Length: 3 }) return false;
        var numbers = new int[3];
        for (var index = 0; index < 3; index++)
            if (!TryPart(parts[index], out numbers[index])) return false;
        version = new AppVersion(numbers[0], numbers[1], numbers[2]);
        return true;
    }

    /// <summary>Accepts only the tags this project publishes for stable releases: v1.2.3.</summary>
    public static bool TryParseTag(string? tag, out AppVersion version)
    {
        version = default;
        return tag is { Length: > 1 } && tag[0] == 'v' && TryParse(tag[1..], out version);
    }

    // ASCII digits only: char.IsDigit and \d also accept digits of other scripts.
    private static bool TryPart(string part, out int value)
    {
        value = 0;
        if (part.Length is 0 or > 9) return false;
        foreach (var character in part)
            if (character is < '0' or > '9') return false;
        value = int.Parse(part, CultureInfo.InvariantCulture);
        return true;
    }

    public int CompareTo(AppVersion other)
    {
        var major = Major.CompareTo(other.Major);
        if (major != 0) return major;
        var minor = Minor.CompareTo(other.Minor);
        return minor != 0 ? minor : Patch.CompareTo(other.Patch);
    }

    public static bool operator >(AppVersion left, AppVersion right) => left.CompareTo(right) > 0;
    public static bool operator <(AppVersion left, AppVersion right) => left.CompareTo(right) < 0;

    public override string ToString() => $"{Major}.{Minor}.{Patch}";
}

/// <summary>An installer asset that passed every check; <see cref="Sha256"/> is 64 lowercase hex characters.</summary>
public sealed record UpdateInstaller(string Name, string Url, string Sha256, long Size);

public abstract record UpdateCheckResult(string Message);

public sealed record UpToDate(AppVersion Current)
    : UpdateCheckResult($"Photos Backup {Current} is the newest version.");

/// <summary>A newer stable release exists. <see cref="Installer"/> is null when no installer could be verified.</summary>
public sealed record UpdateAvailable(AppVersion Latest, string ReleaseUrl, UpdateInstaller? Installer, WhatsNew Notes)
    : UpdateCheckResult(Installer is null
        ? $"Photos Backup {Latest} is available, but its release has no installer this app can verify. Open the release page to download it yourself."
        : $"Photos Backup {Latest} is available.")
{
    /// <summary>Where the dialog's page button goes: cut notes have their rest on the list of releases.</summary>
    public string NotesPageUrl => Notes.Cut ? UpdateChecker.ReleaseListPageUrl : ReleaseUrl;
}

public sealed record UpdateCheckFailed(string Reason)
    : UpdateCheckResult($"The update check failed: {Reason}");

public static class UpdateChecker
{
    public const string Repository = "ayush5harma/google-photos-backup";
    public const string ReleasesUrl = "https://api.github.com/repos/" + Repository + "/releases?per_page=30";

    public const string ReleaseListPageUrl = "https://github.com/" + Repository + "/releases";
    private static readonly TimeSpan RequestLimit = TimeSpan.FromSeconds(30);

    // Thirty releases with their asset lists measured well under 1 MB; the cap only stops a runaway answer.
    private const int MaxAnswerBytes = 5 * 1024 * 1024;
    private const int ReleasesPerAnswer = 30; // the per_page of ReleasesUrl
    private const string DigestPrefix = "sha256:";

    /// <summary>"x64" or "arm64" for this process; an x64 app on an ARM64 PC keeps updating with x64.</summary>
    public static string CurrentArchitecture() =>
        RuntimeInformation.ProcessArchitecture.ToString().ToLowerInvariant();

    public static string ReleasePageUrl(AppVersion version) =>
        $"https://github.com/{Repository}/releases/tag/v{version}";

    /// <summary>Only https on github.com's own host, with no credentials or custom port in the address.</summary>
    public static bool IsAcceptableDownloadUrl(string? url) =>
        Uri.TryCreate(url, UriKind.Absolute, out var uri)
        && uri.Scheme == Uri.UriSchemeHttps
        && uri.IsDefaultPort
        && uri.UserInfo.Length == 0
        && string.Equals(uri.Host, "github.com", StringComparison.OrdinalIgnoreCase);

    /// <summary>GitHub's asset digest is "sha256:" and 64 hex characters; anything else is refused.</summary>
    public static bool TryNormalizeDigest(string? digest, out string sha256)
    {
        sha256 = "";
        if (digest is null || digest.Length != DigestPrefix.Length + 64
            || !digest.StartsWith(DigestPrefix, StringComparison.Ordinal)) return false;
        var hex = digest[DigestPrefix.Length..];
        foreach (var character in hex)
            if (!Uri.IsHexDigit(character)) return false;
        sha256 = hex.ToLowerInvariant();
        return true;
    }

    public static async Task<UpdateCheckResult> CheckAsync(HttpClient http, AppVersion current, string architecture,
        CancellationToken ct, TimeSpan? limit = null)
    {
        ArgumentNullException.ThrowIfNull(http);
        try
        {
            // 2026-12-27: covers the body too. HttpClient's own timeout stops counting once the headers are in.
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
            deadline.CancelAfter(limit ?? RequestLimit);
            using var request = new HttpRequestMessage(HttpMethod.Get, ReleasesUrl);
            // GitHub's API refuses requests that carry no User-Agent.
            request.Headers.UserAgent.ParseAdd("GooglePhotosBackup-Windows/" + current);
            request.Headers.Accept.ParseAdd("application/vnd.github+json");
            request.Headers.TryAddWithoutValidation("X-GitHub-Api-Version", "2022-11-28");
            using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, deadline.Token);
            if (response.StatusCode is HttpStatusCode.Forbidden or HttpStatusCode.TooManyRequests)
                return new UpdateCheckFailed("GitHub is limiting requests from this connection right now. Try again in a few minutes.");
            if (!response.IsSuccessStatusCode)
                return new UpdateCheckFailed($"GitHub answered with status {(int)response.StatusCode}.");
            var body = await ReadLimitedAsync(response.Content, deadline.Token);
            return body is null
                ? new UpdateCheckFailed("GitHub's answer was larger than expected.")
                : Evaluate(body, current, architecture);
        }
        catch (HttpRequestException)
        {
            return new UpdateCheckFailed("GitHub could not be reached. Check your internet connection and try again.");
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            return new UpdateCheckFailed("GitHub did not answer in time. Try again.");
        }
    }

    public static UpdateCheckResult Evaluate(string releasesJson, AppVersion current, string architecture)
    {
        if (architecture is not ("x64" or "arm64"))
            return new UpdateCheckFailed($"there is no Windows installer for a {architecture} processor.");
        JsonDocument document;
        try { document = JsonDocument.Parse(releasesJson); }
        catch (JsonException) { return new UpdateCheckFailed("GitHub's answer could not be read."); }
        using (document)
        {
            if (document.RootElement.ValueKind != JsonValueKind.Array)
                return new UpdateCheckFailed("GitHub's answer could not be read.");

            var found = false;
            var latest = default(AppVersion);
            var latestRelease = default(JsonElement);
            // 2026-12-27: every newer release's notes, so that skipping a version does not lose what it said.
            var newer = new List<ReleaseNote>();
            var reachedCurrent = false;
            foreach (var release in document.RootElement.EnumerateArray())
            {
                if (release.ValueKind != JsonValueKind.Object) continue;
                // A missing flag is treated like a set one: only releases that say they are final count.
                if (!IsFalse(release, "draft") || !IsFalse(release, "prerelease")) continue;
                if (!release.TryGetProperty("tag_name", out var tag) || tag.ValueKind != JsonValueKind.String
                    || !AppVersion.TryParseTag(tag.GetString(), out var version)) continue;
                if (version > current)
                    newer.Add(new ReleaseNote(version, Published(release), StringProperty(release, "body") ?? ""));
                else reachedCurrent = true;
                if (found && !(version > latest)) continue;
                found = true;
                latest = version;
                latestRelease = release;
            }
            if (!found) return new UpdateCheckFailed("GitHub lists no release of Photos Backup.");
            if (!(latest > current)) return new UpToDate(current);
            var mayBeShort = !reachedCurrent && document.RootElement.GetArrayLength() >= ReleasesPerAnswer;
            return new UpdateAvailable(latest, ReleasePageUrl(latest), FindInstaller(latestRelease, latest, architecture),
                ReleaseNotes.Gather(newer, latest, mayBeShort));
        }
    }

    private static UpdateInstaller? FindInstaller(JsonElement release, AppVersion version, string architecture)
    {
        if (!release.TryGetProperty("assets", out var assets) || assets.ValueKind != JsonValueKind.Array) return null;
        var expectedName = $"Google-Photos-Backup-{version}-Windows-{architecture}-Setup.exe";
        foreach (var asset in assets.EnumerateArray())
        {
            if (asset.ValueKind != JsonValueKind.Object) continue;
            var name = StringProperty(asset, "name");
            if (!string.Equals(name, expectedName, StringComparison.Ordinal)) continue;
            var url = StringProperty(asset, "browser_download_url");
            if (!IsAcceptableDownloadUrl(url) || !TryNormalizeDigest(StringProperty(asset, "digest"), out var sha256)) continue;
            var size = asset.TryGetProperty("size", out var sizeElement) && sizeElement.TryGetInt64(out var bytes) ? bytes : 0;
            return new UpdateInstaller(expectedName, url!, sha256, size);
        }
        return null;
    }

    private static DateTimeOffset? Published(JsonElement release) =>
        release.TryGetProperty("published_at", out var value) && value.ValueKind == JsonValueKind.String
        && value.TryGetDateTimeOffset(out var published) ? published : null;

    private static bool IsFalse(JsonElement element, string name) =>
        element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.False;

    private static string? StringProperty(JsonElement element, string name) =>
        element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;

    private static async Task<string?> ReadLimitedAsync(HttpContent content, CancellationToken ct)
    {
        await using var stream = await content.ReadAsStreamAsync(ct);
        using var buffer = new MemoryStream();
        var chunk = new byte[16 * 1024];
        int read;
        while ((read = await stream.ReadAsync(chunk, ct)) > 0)
        {
            if (buffer.Length + read > MaxAnswerBytes) return null;
            buffer.Write(chunk, 0, read);
        }
        return Encoding.UTF8.GetString(buffer.GetBuffer(), 0, (int)buffer.Length);
    }
}

/// <summary>
/// How the app starts the downloaded installer. /relaunch=1 is read by windows-installer.iss
/// ({param:relaunch|0}); without it a silent install starts nothing, as the CI install check expects.
/// </summary>
public static class UpdateInstallerCommand
{
    public static readonly IReadOnlyList<string> Arguments =
        ["/SILENT", "/NORESTART", "/SP-", "/CLOSEAPPLICATIONS", "/relaunch=1"];
}
