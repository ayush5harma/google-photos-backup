using System.Net;
using System.Net.Http.Headers;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

public sealed class UpdateSegmentsTests : IDisposable
{
    private const long MiB = 1L << 20;
    private const string Sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    private readonly string _root = Path.Combine(Path.GetTempPath(), "gpb-segment-tests-" + Guid.NewGuid().ToString("N"));

    public UpdateSegmentsTests() => Directory.CreateDirectory(_root);

    public void Dispose()
    {
        if (Directory.Exists(_root)) Directory.Delete(_root, recursive: true);
    }

    private string RecordPath => Path.Combine(_root, "download.json");
    private string FilePath => Path.Combine(_root, "Setup.exe");

    [Theory]
    [InlineData(1, 1)]
    [InlineData(2 * MiB - 1, 1)]
    [InlineData(2 * MiB, 2)]
    [InlineData(3 * MiB + 5, 3)]
    [InlineData(8 * MiB, 8)]
    [InlineData(49_000_001, 8)]
    [InlineData(300 * MiB, 8)]
    public void AFileIsSplitIntoUpToEightPartsOfAtLeastOneMebibyte(long size, int count)
    {
        var parts = DownloadParts.Split(size);

        Assert.Equal(count, parts.Count);
        Assert.Equal(0, parts[0].Start);
        Assert.Equal(size - 1, parts[^1].Last);
        for (var index = 1; index < parts.Count; index++) Assert.Equal(parts[index - 1].Last + 1, parts[index].Start);
        if (count > 1) Assert.All(parts, part => Assert.True(part.Length >= MiB));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    [InlineData(300 * MiB + 1)]
    public void AnUnknownOrTooLargeSizeHasNoParts(long size) => Assert.Empty(DownloadParts.Split(size));

    [Theory]
    [InlineData(206, "bytes 100-199/1000", PartAnswer.Accepted)]
    // The server may end a part earlier or later than asked; only as many bytes as asked are taken.
    [InlineData(206, "bytes 100-999/1000", PartAnswer.Accepted)]
    [InlineData(200, null, PartAnswer.NoRanges)]
    [InlineData(200, "bytes 100-199/1000", PartAnswer.NoRanges)]
    [InlineData(206, "bytes 100-199/*", PartAnswer.NoRanges)]
    [InlineData(206, null, PartAnswer.Refused)]
    [InlineData(206, "bytes 0-199/1000", PartAnswer.Refused)]
    [InlineData(206, "bytes 101-199/1000", PartAnswer.Refused)]
    [InlineData(206, "bytes 100-199/1001", PartAnswer.Refused)]
    [InlineData(206, "bytes */1000", PartAnswer.Refused)]
    [InlineData(206, "items 100-199/1000", PartAnswer.Refused)]
    [InlineData(416, "bytes */1000", PartAnswer.Refused)]
    [InlineData(404, null, PartAnswer.Refused)]
    public void OnlyThePartAskedForIsAccepted(int status, string? contentRange, PartAnswer expected)
    {
        var range = contentRange is null ? null : ContentRangeHeaderValue.Parse(contentRange);
        Assert.Equal(expected, DownloadParts.Judge((HttpStatusCode)status, range, from: 100, size: 1000));
    }

    [Fact]
    public void APartIsGivenUpAfterFiveFailuresWithNoNewByte()
    {
        var retry = new PartRetry(0);
        var waits = Enumerable.Range(0, 5).Select(_ => retry.Failed(0)?.TotalSeconds).ToArray();
        Assert.Equal([1, 2, 4, 8, null], waits);
    }

    [Fact]
    public void AByteAnywhereStartsTheCountOfFailuresAgain()
    {
        var retry = new PartRetry(10);
        for (var failure = 0; failure < 4; failure++) Assert.NotNull(retry.Failed(10));
        Assert.Equal(1, retry.Failed(11)!.Value.TotalSeconds);
        var waits = Enumerable.Range(0, 5).Select(_ => retry.Failed(11)?.TotalSeconds).ToArray();
        Assert.Equal([1, 2, 4, 8, null], waits);
    }

    [Fact]
    public void ARecordIsReadBackForTheSameReleaseAndSize()
    {
        File.WriteAllBytes(FilePath, new byte[MiB + 7]);
        DownloadRecord.Save(RecordPath, Sha, 2 * MiB, [5, 7]);

        Assert.Equal([5, 7], DownloadRecord.Load(RecordPath, FilePath, Sha.ToUpperInvariant(), 2 * MiB)!);
        Assert.Equal(Sha, DownloadRecord.Sha256Of(RecordPath));
        Assert.Equal(["Setup.exe", "download.json"], Directory.GetFiles(_root).Select(Path.GetFileName).Order(StringComparer.Ordinal));
    }

    [Fact]
    public void ARecordOfAnotherReleaseOrSizeIsNotUsed()
    {
        File.WriteAllBytes(FilePath, new byte[2 * MiB]);
        DownloadRecord.Save(RecordPath, Sha, 2 * MiB, [5, 7]);

        Assert.Null(DownloadRecord.Load(RecordPath, FilePath, new string('f', 64), 2 * MiB));
        Assert.Null(DownloadRecord.Load(RecordPath, FilePath, Sha, 2 * MiB + 1));
        Assert.Null(DownloadRecord.Load(RecordPath, Path.Combine(_root, "gone.exe"), Sha, 2 * MiB));
        Assert.Null(DownloadRecord.Load(Path.Combine(_root, "gone.json"), FilePath, Sha, 2 * MiB));
    }

    [Theory]
    [InlineData("")]
    [InlineData("{")]
    [InlineData("[]")]
    [InlineData("null")]
    [InlineData("""{"sha256":5,"size":2097152,"received":[0,0]}""")]
    [InlineData("""{"sha256":"SHA","size":"2097152","received":[0,0]}""")]
    [InlineData("""{"sha256":"SHA","size":0,"received":[]}""")]
    [InlineData("""{"sha256":"SHA","size":2097152}""")]
    [InlineData("""{"sha256":"SHA","size":2097152,"received":0}""")]
    [InlineData("""{"sha256":"SHA","size":2097152,"received":[0]}""")]
    [InlineData("""{"sha256":"SHA","size":2097152,"received":[0,0,0]}""")]
    [InlineData("""{"sha256":"SHA","size":2097152,"received":[-1,0]}""")]
    [InlineData("""{"sha256":"SHA","size":2097152,"received":[1048577,0]}""")]
    [InlineData("""{"sha256":"SHA","size":2097152,"received":["1",0]}""")]
    [InlineData("""{"sha256":"SHA","size":2097152,"received":[1.5,0]}""")]
    [InlineData("""{"sha256":"SHA","size":2097152,"received":[1e30,0]}""")]
    // More than the file holds.
    [InlineData("""{"sha256":"SHA","size":2097152,"received":[0,11]}""")]
    public void ADamagedRecordStartsClean(string json)
    {
        File.WriteAllBytes(FilePath, new byte[MiB + 10]);
        File.WriteAllText(RecordPath, json.Replace("SHA", Sha));
        Assert.Null(DownloadRecord.Load(RecordPath, FilePath, Sha, 2 * MiB));
    }

    // Escapes that parse as JSON and then cannot be read as text.
    [Theory]
    [InlineData("""{"sha256":"\ud800","size":2097152,"received":[0,0]}""")]
    [InlineData("""{"\ud800":1,"size":2097152,"received":[0,0]}""")]
    public void ARecordWithTextThatCannotBeReadStartsClean(string json)
    {
        File.WriteAllBytes(FilePath, new byte[MiB]);
        File.WriteAllText(RecordPath, json);

        Assert.Null(DownloadRecord.Load(RecordPath, FilePath, Sha, 2 * MiB));
        Assert.Null(DownloadRecord.Sha256Of(RecordPath));
    }

    [Fact]
    public void ARecordForASizeAboveTheCapStartsClean()
    {
        var size = 300 * MiB + 1;
        File.WriteAllBytes(FilePath, []);
        File.WriteAllText(RecordPath, $$"""{"sha256":"{{Sha}}","size":{{size}},"received":[0,0,0,0,0,0,0,0]}""");
        Assert.Null(DownloadRecord.Load(RecordPath, FilePath, Sha, size));
    }
}
