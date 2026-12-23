using System.Text.Json.Nodes;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>What stays of the pairing record when an account is removed. It is the one Replicate file that outlives a
/// run, and album titles are the person's own text.</summary>
public sealed class ReplicateLedgerTests : IDisposable
{
    private const string Account = "gone@example.com";
    private const string Other = "kept@example.com";
    private const string Ledger = """
        {"v":1,"written_at":"2026-12-23T00:00:00Z","source_account":"0123456789abcdef","target_account":"fedcba9876543210",
         "library":["k1","k2"],"albums":{"s1":{"target":"t1","title":"Private trip \u00e9","members":["k1"]},
         "s2":{"target":"t2","title":"Private family","members":[]}}}
        """;

    private readonly string _root = Directory.CreateTempSubdirectory("replicate-ledger-").FullName;
    private readonly ReplicateStore _store;

    public ReplicateLedgerTests()
    {
        _store = new ReplicateStore(_root);
        _store.Prepare();
    }

    public void Dispose() => Directory.Delete(_root, recursive: true);

    private ReplicateLedgerFate Strip() => _store.StripLedgers(Account, [Account, Other]);

    [Fact]
    public void BothDirectionsKeepThePairingAndLoseTheTitles()
    {
        var paths = new[] { _store.LedgerPath(Account, Other), _store.LedgerPath(Other, Account) };
        foreach (var path in paths) File.WriteAllText(path, Ledger);
        var expected = JsonNode.Parse(Ledger)!;
        foreach (var album in new[] { "s1", "s2" }) expected["albums"]![album]!.AsObject().Remove("title");

        Assert.Equal(ReplicateLedgerFate.Kept, Strip());

        foreach (var path in paths)
        {
            var text = File.ReadAllText(path);
            Assert.DoesNotContain("Private", text);
            Assert.DoesNotContain("title", text);
            Assert.True(JsonNode.DeepEquals(expected, JsonNode.Parse(text)), text);
            if (!OperatingSystem.IsWindows())
                Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite, File.GetUnixFileMode(path));
        }
        Assert.Equal(paths.Length, Directory.GetFiles(_store.Directory).Length);
    }

    [Theory]
    [InlineData("not json")]
    [InlineData("[]")]
    [InlineData("""{"v":1,"albums":["Private trip"]}""")]
    [InlineData("""{"v":1,"albums":{"s1":"Private trip"}}""")]
    [InlineData("""{"v":1,"albums":{},"albums":{"s1":{"title":"Private trip"}}}""")]
    public void ARecordThatCannotBeReadIsDeleted(string content)
    {
        var path = _store.LedgerPath(Account, Other);
        File.WriteAllText(path, content);

        Assert.Equal(ReplicateLedgerFate.Deleted, Strip());
        Assert.False(File.Exists(path));
    }

    [Fact]
    public void ARecordThatCannotBeRewrittenIsDeleted()
    {
        var path = _store.LedgerPath(Account, Other);
        File.WriteAllText(path, Ledger);
        // Nothing can be written where the temporary file goes.
        Directory.CreateDirectory(path + ".strip.tmp");

        Assert.Equal(ReplicateLedgerFate.Deleted, Strip());
        Assert.False(File.Exists(path));
    }

    [Fact]
    public void ARecordThatCanBeNeitherRewrittenNorDeletedIsNotClaimedGone()
    {
        File.WriteAllText(_store.LedgerPath(Other, Account), Ledger);
        // A folder under the ledger's name can be neither read nor deleted as a file.
        Directory.CreateDirectory(_store.LedgerPath(Account, Other));

        Assert.Equal(ReplicateLedgerFate.Failed, Strip());
        var notice = ReplicateText.LedgerNotice(ReplicateLedgerFate.Failed)!;
        Assert.Contains("may still hold album titles", notice);
        Assert.DoesNotContain("was deleted", notice);
    }

    /// <summary>The bridge writes the ledger through a temporary file, which a killed run leaves behind.</summary>
    [Fact]
    public void AHalfWrittenRecordGoesToo()
    {
        var left = _store.LedgerPath(Account, Other) + ".x1y2.tmp";
        File.WriteAllText(left, Ledger);

        Assert.Equal(ReplicateLedgerFate.None, Strip());
        Assert.False(File.Exists(left));
    }

    [Fact]
    public void WhatIsSaidMatchesWhatHappened()
    {
        Assert.Null(ReplicateText.LedgerNotice(ReplicateLedgerFate.None));
        Assert.Null(ReplicateText.LedgerNotice(ReplicateLedgerFate.Kept));
        Assert.Contains("was deleted", ReplicateText.LedgerNotice(ReplicateLedgerFate.Deleted));
        Assert.Contains("without album titles", ReplicateText.RemovalKeepsRecord);
    }
}
