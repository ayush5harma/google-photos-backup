using System.Security.Cryptography;

namespace GooglePhotosBackup.Core;

public enum UpdateStage { Downloading, Verifying }

public readonly record struct UpdateProgress(UpdateStage Stage, long Received, long? Total);

public abstract record UpdateDownloadResult;

/// <summary>The installer is on disk at <see cref="InstallerPath"/> and its SHA-256 matched.</summary>
public sealed record UpdateVerified(string InstallerPath) : UpdateDownloadResult;

/// <summary>Nothing is left on disk; <see cref="Message"/> is a sentence for the person using the app.</summary>
public sealed record UpdateDownloadFailed(string Message) : UpdateDownloadResult;

public static class UpdateDownloader
{
    public const long MaxInstallerBytes = 500L * 1024 * 1024;
    private const string FolderPrefix = "GooglePhotosBackup-Update-";
    private static readonly TimeSpan StallTimeout = TimeSpan.FromSeconds(60);
    private static readonly TimeSpan StaleAfter = TimeSpan.FromDays(1);

    /// <summary>
    /// Streams the installer into a new folder under <paramref name="tempRoot"/> (default: the user's temp
    /// directory), then compares its SHA-256 with the one GitHub lists. A mismatch or any failure removes the
    /// folder. Cancellation throws after the same cleanup.
    /// </summary>
    public static async Task<UpdateDownloadResult> DownloadAndVerifyAsync(HttpClient http, UpdateInstaller installer,
        Action<UpdateProgress>? progress, CancellationToken ct, string? tempRoot = null, long maxBytes = MaxInstallerBytes)
    {
        ArgumentNullException.ThrowIfNull(http);
        ArgumentNullException.ThrowIfNull(installer);
        // The checker already filtered these; the downloader does not trust that it was the caller.
        if (!UpdateChecker.IsAcceptableDownloadUrl(installer.Url) || !IsSha256Hex(installer.Sha256)
            || installer.Name.Length == 0 || Path.GetFileName(installer.Name) != installer.Name)
            return new UpdateDownloadFailed("This installer's address or checksum is not one the app accepts, so it was not downloaded.");

        var root = tempRoot ?? Path.GetTempPath();
        RemoveStaleFolders(root);
        var folder = Path.Combine(root, FolderPrefix + Guid.NewGuid().ToString("N"));
        var path = Path.Combine(folder, installer.Name);
        var keep = false;
        try
        {
            Directory.CreateDirectory(folder);
            using var stall = CancellationTokenSource.CreateLinkedTokenSource(ct);
            stall.CancelAfter(StallTimeout);
            using var response = await http.GetAsync(installer.Url, HttpCompletionOption.ResponseHeadersRead, stall.Token);
            if (!response.IsSuccessStatusCode)
                return new UpdateDownloadFailed($"GitHub answered with status {(int)response.StatusCode} for the installer.");
            var total = response.Content.Headers.ContentLength;
            var tooLarge = new UpdateDownloadFailed($"The installer is larger than {maxBytes / (1024 * 1024)} MB, so it was not downloaded.");
            if (total > maxBytes) return tooLarge;

            long received = 0;
            await using (var source = await response.Content.ReadAsStreamAsync(stall.Token))
            await using (var target = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None, 81920, useAsync: true))
            {
                var buffer = new byte[81920];
                int read;
                while ((read = await source.ReadAsync(buffer, stall.Token)) > 0)
                {
                    received += read;
                    // The header can be absent or wrong, so the bytes actually received are counted too.
                    if (received > maxBytes) return tooLarge;
                    await target.WriteAsync(buffer.AsMemory(0, read), stall.Token);
                    stall.CancelAfter(StallTimeout);
                    progress?.Invoke(new UpdateProgress(UpdateStage.Downloading, received, total));
                }
            }

            progress?.Invoke(new UpdateProgress(UpdateStage.Verifying, received, total));
            string actual;
            await using (var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 81920, useAsync: true))
                actual = Convert.ToHexStringLower(await SHA256.HashDataAsync(file, ct));
            if (!string.Equals(actual, installer.Sha256, StringComparison.OrdinalIgnoreCase))
                return new UpdateDownloadFailed("The download did not match the checksum GitHub lists for this release, so it was deleted and nothing was installed.");

            keep = true;
            return new UpdateVerified(path);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            return new UpdateDownloadFailed("The download stalled and was stopped. Try again.");
        }
        catch (HttpRequestException)
        {
            return new UpdateDownloadFailed("GitHub could not be reached. Check your internet connection and try again.");
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return new UpdateDownloadFailed("The installer could not be downloaded or saved. Check your connection and free disk space, then try again.");
        }
        finally
        {
            if (!keep) TryDelete(folder);
        }
    }

    /// <summary>Removes a verified installer's download folder, and only a folder this class created.</summary>
    public static void Discard(string installerPath)
    {
        var folder = Path.GetDirectoryName(installerPath);
        if (folder is not null && Path.GetFileName(folder).StartsWith(FolderPrefix, StringComparison.Ordinal))
            TryDelete(folder);
    }

    // A started installer keeps running from its folder after the app exits, so the folder cannot be removed
    // then; the next download clears what earlier updates left behind.
    private static void RemoveStaleFolders(string root)
    {
        try
        {
            foreach (var folder in Directory.EnumerateDirectories(root, FolderPrefix + "*"))
                if (DateTime.UtcNow - Directory.GetLastWriteTimeUtc(folder) > StaleAfter) TryDelete(folder);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static void TryDelete(string folder)
    {
        try { if (Directory.Exists(folder)) Directory.Delete(folder, recursive: true); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static bool IsSha256Hex(string value) => value.Length == 64 && value.All(Uri.IsHexDigit);
}
