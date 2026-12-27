using System.Security.Cryptography;
using System.Text;

namespace GooglePhotosBackup.Core;

/// <summary>Boundary for MTP/PTP/WPD implementations.  A device object's id is stable on that device,
/// unlike a filename, and is consequently safe to use for resume state.</summary>
public interface IDeviceMediaSource
{
    Task<IReadOnlyList<DeviceDescriptor>> GetDevicesAsync(CancellationToken cancellationToken);
    Task<IReadOnlyList<DeviceMediaItem>> GetMediaAsync(string deviceId, CancellationToken cancellationToken);
    Task<Stream> OpenReadAsync(DeviceMediaItem item, CancellationToken cancellationToken);
}

public sealed record DeviceDescriptor(string Id, string Name, string Kind, string Status);
public sealed record DeviceMediaItem(string DeviceId, string ObjectId, string Name, long Size, string? AlbumName = null);
public sealed record StagedDeviceMedia(string StableId, string Path, string AlbumName);

/// <summary>
/// Copies explicitly selected device objects to a private, bounded cache.  The backup engine only ever
/// receives local, complete files; unplug/cancel failures never become upload candidates.
/// </summary>
public sealed class DeviceMediaStager(string root, long maximumBytes = 2L * 1024 * 1024 * 1024)
{
    public async Task<IReadOnlyList<StagedDeviceMedia>> StageAsync(
        IDeviceMediaSource source, IReadOnlyList<DeviceMediaItem> selected, CancellationToken ct)
    {
        if (selected.Count == 0) return [];
        long declared;
        try { declared = checked(selected.Aggregate(0L, (total, item) => checked(total + item.Size))); }
        catch (OverflowException) { throw new InvalidOperationException("Selected device media exceeds the private staging limit."); }
        var retained = Directory.Exists(root) ? Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories).Sum(path => new FileInfo(path).Length) : 0L;
        if (selected.Any(item => item.Size <= 0) || declared > maximumBytes || retained > maximumBytes - declared)
            throw new InvalidOperationException("Selected device media exceeds the private staging limit.");
        var output = new List<StagedDeviceMedia>();
        foreach (var item in selected)
        {
            ct.ThrowIfCancellationRequested();
            if (string.IsNullOrWhiteSpace(item.DeviceId) || string.IsNullOrWhiteSpace(item.ObjectId) || item.Size <= 0)
                throw new InvalidOperationException("The connected device returned an invalid media item.");
            var stableId = Hash(item.DeviceId + "\n" + item.ObjectId);
            var albumName = CleanAlbumName(item.AlbumName, item.Name);
            var deviceDir = Path.Combine(root, Hash(item.DeviceId), SafeFolderName(albumName));
            Directory.CreateDirectory(deviceDir);
            var finalPath = Path.Combine(deviceDir, stableId + SafeExtension(item.Name));
            if (!File.Exists(finalPath))
            {
                var temporary = finalPath + ".partial";
                try
                {
                    await using (var input = await source.OpenReadAsync(item, ct).ConfigureAwait(false))
                    await using (var outputStream = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.None,
                        128 * 1024, FileOptions.Asynchronous | FileOptions.SequentialScan))
                    {
                        var buffer = new byte[128 * 1024];
                        long copied = 0;
                        while (true)
                        {
                            var read = await input.ReadAsync(buffer, ct).ConfigureAwait(false);
                            if (read == 0) break;
                            copied = checked(copied + read);
                            if (copied > item.Size || copied > maximumBytes) throw new IOException("The device media size changed while copying.");
                            await outputStream.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);
                        }
                        if (copied != item.Size) throw new IOException("The device disconnected before the media copy finished.");
                        await outputStream.FlushAsync(ct).ConfigureAwait(false);
                    }
                    File.Move(temporary, finalPath, false);
                }
                catch
                {
                    try { if (File.Exists(temporary)) File.Delete(temporary); } catch { }
                    throw;
                }
            }
            output.Add(new StagedDeviceMedia(stableId, finalPath, albumName));
        }
        return output;
    }

    public void CleanupIncomplete()
    {
        if (!Directory.Exists(root)) return;
        foreach (var partial in Directory.EnumerateFiles(root, "*.partial", SearchOption.AllDirectories))
            try { File.Delete(partial); } catch { }
    }

    /// <summary>True when the primary, the only account that takes device imports, has everything it was given: only
    /// then may the staged copies go.</summary>
    public static bool Delivered(IReadOnlyList<AccountResult> results, string? primary) =>
        results.Any(result => result.AccountId == primary
            && result.Summary is { Canceled: false, Failed: 0, Deferred: 0 });

    /// <summary>The chosen folders that were staged imports and are no longer there. They were the app's own copies, so
    /// there is nothing to reconnect: left chosen, they would count as unavailable for ever.</summary>
    public IReadOnlyList<string> Gone(IEnumerable<string> folders)
    {
        var staging = Path.TrimEndingDirectorySeparator(root) + Path.DirectorySeparatorChar;
        var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        return folders.Where(folder => folder.StartsWith(staging, comparison) && !Directory.Exists(folder)).ToList();
    }

    /// <param name="listUnread">The chosen folders could not be read (<see cref="AppPreferences.LoadFailed"/>): a copy
    /// that is still waiting cannot be told from a delivered one, so all of them stay.</param>
    public void ClearCompleted(bool listUnread = false)
    {
        if (listUnread || !Directory.Exists(root)) return;
        foreach (var file in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories))
            try { File.Delete(file); } catch { }
        foreach (var directory in Directory.EnumerateDirectories(root, "*", SearchOption.AllDirectories).OrderByDescending(path => path.Length))
            try { Directory.Delete(directory); } catch { }
    }

    private static string SafeExtension(string name)
    {
        var extension = Path.GetExtension(name);
        return extension.Length is > 0 and <= 10 && extension.All(c => char.IsLetterOrDigit(c) || c == '.') ? extension : ".media";
    }
    private static string CleanAlbumName(string? album, string fallback) =>
        string.IsNullOrWhiteSpace(album) ? "Connected device" : album.Trim()[..Math.Min(120, album.Trim().Length)];
    private static string SafeFolderName(string value)
    {
        var sanitized = new string(value.Select(ch => Path.GetInvalidFileNameChars().Contains(ch) || ch is '.' or ' ' ? '_' : ch).ToArray()).Trim('_');
        return string.IsNullOrWhiteSpace(sanitized) ? "Connected_device" : sanitized;
    }
    private static string Hash(string text) => Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(text)));
}
