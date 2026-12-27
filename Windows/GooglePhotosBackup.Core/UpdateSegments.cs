using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;

namespace GooglePhotosBackup.Core;

// 2026-12-27: GitHub's release download host limits each connection. Measured on a home line: 8 to 45 KB/s for one,
// while another host gave 5 MB/s at the same time; eight Range requests for different parts added up to 224 KB/s.
// So the installer is asked for in several parts at once. These are the decisions that go with that.

/// <summary><see cref="Length"/> bytes of the installer, starting at <see cref="Start"/>.</summary>
public readonly record struct DownloadPart(long Start, long Length)
{
    public long Last => Start + Length - 1;
}

/// <summary>What an answer to a request for a part allows.</summary>
public enum PartAnswer
{
    Accepted,
    /// <summary>The host gave the whole file, or would not say how large it is: one stream is used instead.</summary>
    NoRanges,
    Refused
}

public static class DownloadParts
{
    public const int MaxParts = 8;
    public const long MinPartBytes = 1L << 20;
    /// <summary>A larger file is neither split nor resumed, and a record that claims one is not believed.</summary>
    public const long MaxBytes = 300L * 1024 * 1024;

    /// <summary>Empty when the size is unknown or above <see cref="MaxBytes"/>.</summary>
    public static IReadOnlyList<DownloadPart> Split(long size)
    {
        if (size <= 0 || size > MaxBytes) return [];
        var count = (int)Math.Clamp(size / MinPartBytes, 1, MaxParts);
        var parts = new DownloadPart[count];
        for (var index = 0; index < count; index++)
        {
            var start = size * index / count;
            parts[index] = new DownloadPart(start, size * (index + 1) / count - start);
        }
        return parts;
    }

    /// <summary>Only an answer that names the first byte asked for and the size GitHub listed is written.</summary>
    public static PartAnswer Judge(HttpStatusCode status, ContentRangeHeaderValue? range, long from, long size)
    {
        if (status == HttpStatusCode.OK) return PartAnswer.NoRanges;
        if (status != HttpStatusCode.PartialContent || range is not { Unit: "bytes" }) return PartAnswer.Refused;
        if (!range.HasLength) return PartAnswer.NoRanges;
        return range.From == from && range.Length == size ? PartAnswer.Accepted : PartAnswer.Refused;
    }
}

/// <summary>
/// When one part's requests are given up. Counting a part's own bytes alone ended downloads that were going well:
/// measured 2026-12-27, new connections timed out for minutes while the open ones delivered megabytes.
/// </summary>
public sealed class PartRetry(long receivedByAll)
{
    public const int Limit = 5;
    private long _seen = receivedByAll;
    private int _failures;

    /// <param name="receivedNow">The bytes every part together has at this failure.</param>
    /// <returns>How long to wait before asking again, or null to give the download up.</returns>
    public TimeSpan? Failed(long receivedNow)
    {
        _failures = receivedNow > _seen ? 0 : _failures + 1;
        _seen = receivedNow;
        return _failures >= Limit ? null : TimeSpan.FromSeconds(1 << Math.Clamp(_failures - 1, 0, 3));
    }
}

/// <summary>How much of each part is on disk, kept beside the file so that an interrupted download goes on.</summary>
public static class DownloadRecord
{
    public const string FileName = "download.json";
    // Eight counts and a checksum are a few hundred bytes.
    private const long MaxRecordBytes = 4096;

    /// <summary>The bytes received per part, or null to start clean: the record is for something else, is damaged,
    /// or claims more than the file holds.</summary>
    public static long[]? Load(string recordPath, string filePath, string sha256, long size)
    {
        var parts = DownloadParts.Split(size);
        if (parts.Count == 0 || Read(recordPath) is not { } record) return null;
        using (record)
        {
            var root = record.RootElement;
            if (!string.Equals(Sha256(root), sha256, StringComparison.OrdinalIgnoreCase)
                || !root.TryGetProperty("size", out var recorded) || !IsWhole(recorded, out var recordedSize)
                || recordedSize != size
                || !root.TryGetProperty("received", out var counts) || counts.ValueKind != JsonValueKind.Array
                || counts.GetArrayLength() != parts.Count) return null;
            var received = new long[parts.Count];
            long needed = 0;
            for (var index = 0; index < parts.Count; index++)
            {
                if (!IsWhole(counts[index], out received[index]) || received[index] < 0
                    || received[index] > parts[index].Length) return null;
                if (received[index] > 0) needed = Math.Max(needed, parts[index].Start + received[index]);
            }
            var file = new FileInfo(filePath);
            return file.Exists && file.Length >= needed ? received : null;
        }
    }

    /// <summary>The release a record belongs to, or null when it cannot be read.</summary>
    public static string? Sha256Of(string recordPath)
    {
        if (Read(recordPath) is not { } record) return null;
        using (record) return Sha256(record.RootElement);
    }

    /// <summary>Written whole and renamed over the last one, so that a cut-off never leaves half of it.</summary>
    public static void Save(string recordPath, string sha256, long size, IReadOnlyList<long> received)
    {
        var next = recordPath + ".tmp";
        File.WriteAllText(next,
            $$"""{"sha256":"{{sha256.ToLowerInvariant()}}","size":{{size}},"received":[{{string.Join(',', received)}}]}""");
        File.Move(next, recordPath, overwrite: true);
    }

    private static JsonDocument? Read(string recordPath)
    {
        try
        {
            var file = new FileInfo(recordPath);
            if (!file.Exists || file.Length > MaxRecordBytes) return null;
            var document = JsonDocument.Parse(File.ReadAllBytes(recordPath));
            if (document.RootElement.ValueKind == JsonValueKind.Object) return document;
            document.Dispose();
            return null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException)
        {
            return null;
        }
    }

    private static string? Sha256(JsonElement record)
    {
        // A lone surrogate or bad UTF-8 parses, and throws only when the text is read.
        try
        {
            return record.TryGetProperty("sha256", out var value) && value.ValueKind == JsonValueKind.String
                ? value.GetString() : null;
        }
        catch (InvalidOperationException) { return null; }
    }

    // TryGetInt64 throws for anything that is not a number.
    private static bool IsWhole(JsonElement element, out long value)
    {
        value = 0;
        return element.ValueKind == JsonValueKind.Number && element.TryGetInt64(out value);
    }
}
