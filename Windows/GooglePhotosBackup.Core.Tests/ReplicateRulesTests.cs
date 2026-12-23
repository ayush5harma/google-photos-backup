using System.Text.Json.Nodes;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>What Replicate decides without a bridge: who takes part, what a confirmation covers, and how the bridge's
/// answers are read (the Mac's ReplicateRunTests and ReplicateProtocolTests).</summary>
public sealed class ReplicateRulesTests : IDisposable
{
    private static readonly BackupAccount Reference = new("ref@example.com", "ref@example.com");
    private static readonly BackupAccount First = new("first@example.com", "first@example.com");
    private static readonly BackupAccount Second = new("second@example.com", "second@example.com");
    private readonly string _root = Directory.CreateTempSubdirectory("replicate-rules-").FullName;

    public void Dispose() => Directory.Delete(_root, recursive: true);

    private static ReplicateEligibility Evaluate(string? chosen = null, Func<string, bool>? credential = null,
        Func<string, bool>? included = null, IReadOnlySet<string>? off = null, params BackupAccount[] accounts) =>
        ReplicateEligibility.Evaluate(accounts, credential ?? (_ => true), included ?? (_ => true), chosen,
            off ?? new HashSet<string>());

    [Fact]
    public void TheChosenReferenceIsFollowedAndAGoneOneFallsBackToTheFirst()
    {
        var chosen = Evaluate("first@example.com", accounts: [Reference, First]);
        Assert.Equal(First, chosen.Reference);
        Assert.Equal([Reference], chosen.Targets);

        Assert.Equal(Reference, Evaluate("gone@example.com", accounts: [Reference, First]).Reference);
    }

    [Fact]
    public void OneAccountCannotReplicate()
    {
        var result = Evaluate(accounts: [Reference]);
        Assert.Equal(ReplicateBlock.NeedsTwoAccounts, result.Blocked);
        Assert.Empty(result.Targets);
    }

    [Fact]
    public void AnAccountLeftOutOfBackupsOrSignedOutIsNotATarget()
    {
        var result = Evaluate(credential: id => id != Second.Id, included: id => id != First.Id,
            accounts: [Reference, First, Second]);

        Assert.Empty(result.Targets);
        Assert.Equal([(First, ReplicateExclusion.LeftOutOfBackups), (Second, ReplicateExclusion.NoSignIn)],
            result.Excluded.Select(entry => (entry.Account, entry.Reason)));
        Assert.Equal(ReplicateBlock.NoTarget, result.Blocked);
    }

    /// <summary>The reference is only read, so being left out of backups does not stop it being one.</summary>
    [Fact]
    public void AReferenceLeftOutOfBackupsStillLeadsAndASignedOutOneBlocks()
    {
        Assert.Null(Evaluate(included: id => id != Reference.Id, accounts: [Reference, First]).Blocked);
        Assert.Equal(ReplicateBlock.ReferenceSignedOut,
            Evaluate(credential: id => id != Reference.Id, accounts: [Reference, First]).Blocked);
    }

    [Fact]
    public void ASwitchedOffTargetStaysEligibleButIsNotTouched()
    {
        var one = Evaluate(off: new HashSet<string> { First.Id }, accounts: [Reference, First, Second]);
        Assert.Equal([First, Second], one.Eligible);
        Assert.Equal([Second], one.Targets);
        Assert.Null(one.Blocked);

        var all = Evaluate(off: new HashSet<string> { First.Id, Second.Id }, accounts: [Reference, First, Second]);
        Assert.Equal(ReplicateBlock.AllSwitchedOff, all.Blocked);
    }

    /// <summary>The Windows rule behind "an added account starts left out": the store does not include a second
    /// account, so Replicate does not fill it until its tick is on.</summary>
    [Fact]
    public void AnAccountJustAddedIsNotATargetUntilItIsIncludedInBackups()
    {
        var accounts = new AccountStore(_root, new PlainProtector());
        accounts.Connect("Email=ref%40example.com&Token=one");
        var added = accounts.Connect("Email=first%40example.com&Token=two").Account;

        ReplicateEligibility Now() => ReplicateEligibility.Evaluate(accounts.Accounts,
            id => accounts.Credential(id) is not null, accounts.IsIncluded, null, new HashSet<string>());

        Assert.Equal(ReplicateExclusion.LeftOutOfBackups, Assert.Single(Now().Excluded).Reason);
        accounts.Include(added.Id, true);
        Assert.Equal(added.Id, Assert.Single(Now().Targets).Id);
    }

    private sealed class PlainProtector : ICredentialProtector
    {
        public byte[] Protect(byte[] clear) => clear.ToArray();
        public byte[] Unprotect(byte[] protectedBytes) => protectedBytes.ToArray();
    }

    private static ReplicateRunState Planned(int removals = 2, params string[] titles)
    {
        var state = new ReplicateRunState();
        Assert.True(state.BeginReading());
        state.Planned(new Dictionary<string, int> { ["t"] = removals },
            new Dictionary<string, IReadOnlySet<string>> { ["t"] = titles.ToHashSet() });
        return state;
    }

    [Fact]
    public void ARemovalIsConfirmedOnlyForExactlyTheCountOnTheSheetWhileThePlanIsOnScreen()
    {
        var state = Planned(removals: 2);
        Assert.False(state.ConfirmsRemovals("t"));
        Assert.False(state.ConfirmRemovals("other"));
        Assert.True(state.ConfirmRemovals("t"));
        Assert.True(state.ConfirmsRemovals("t"));

        state.WithdrawRemovals("t");
        Assert.False(state.ConfirmsRemovals("t"));

        state.ConfirmRemovals("t");
        Assert.True(state.BeginApplying());
        Assert.True(state.ConfirmsRemovals("t"));
        state.WithdrawRemovals("t");
        Assert.True(state.ConfirmsRemovals("t"));
        Assert.False(Planned(removals: 0).ConfirmRemovals("t"));
    }

    [Fact]
    public void ANewPreviewClearsEveryConfirmation()
    {
        var state = Planned(2, "a");
        state.ConfirmRemovals("t");
        state.ConfirmTitleFills("t");
        Assert.True(state.BeginReading());
        state.Planned(new Dictionary<string, int> { ["t"] = 2 },
            new Dictionary<string, IReadOnlySet<string>> { ["t"] = new HashSet<string> { "a" } });

        Assert.False(state.ConfirmsRemovals("t"));
        Assert.False(state.ConfirmsTitleFills("t"));
    }

    [Fact]
    public void TitleFillsAreCoveredOnlyByTheAlbumsThatWereListed()
    {
        var state = Planned(0, "a", "b");
        Assert.False(state.ConfirmsTitleFills("t"));
        Assert.True(state.ConfirmTitleFills("t"));
        Assert.True(state.ConfirmsTitleFills("t"));
        Assert.True(state.TitleFillsStillCovered("t", new HashSet<string> { "a" }, listed: true));
        Assert.False(state.TitleFillsStillCovered("t", new HashSet<string> { "a", "c" }, listed: true));
        // An unreadable list reads as empty, which must not count as nothing new.
        Assert.False(state.TitleFillsStillCovered("t", new HashSet<string>(), listed: false));
    }

    [Fact]
    public void ARunningStateCannotBeReadAgainOrReset()
    {
        var state = Planned();
        state.BeginApplying();
        Assert.True(state.IsRunning);
        Assert.False(state.BeginReading());
        state.Reset();
        Assert.Equal(ReplicatePhase.Applying, state.Phase);
        state.BeginVerifying();
        state.Finish();
        Assert.False(state.IsRunning);
        state.Reset();
        Assert.Equal(ReplicatePhase.Idle, state.Phase);
    }

    [Fact]
    public void TheRateIsWhatMovedOverTheLastTenSeconds()
    {
        var meter = new ReplicateRateMeter();
        var start = DateTimeOffset.UnixEpoch;
        meter.Record(0, 0, start);
        Assert.Null(meter.Rates);
        meter.Record(20_000_000, 10_000_000, start.AddSeconds(2));
        Assert.Equal((10_000_000d, 5_000_000d), meter.Rates);
        meter.Record(20_000_000, 10_000_000, start.AddSeconds(30));
        meter.Record(20_000_000, 10_000_000, start.AddSeconds(31));
        Assert.Equal((0d, 0d), meter.Rates);
    }

    [Theory]
    [InlineData("jane@example.com", "j***@example.com")]
    [InlineData("not-an-address", "***")]
    public void AnAddressIsMaskedForTheTimeline(string email, string masked) =>
        Assert.Equal(masked, ReplicateText.MaskEmail(email));

    private static ReplicatePlanFile Plan(string json) => ReplicatePlanFile.Parse(json);

    [Fact]
    public void ThePlanFileListsAlbumsByTitleAndDropsWhatAddsNothing()
    {
        var plan = Plan("""
            {"summary":{"copy":3,"copy_bytes":9000000000,"title_fills":1},
             "albums":[
              {"source":"1","title":"New","target":null,"add":["a","b"],"matched":"new","held":null},
              {"source":"2","title":"Paired","target":"p","add":["c"],"matched":"ledger"},
              {"source":"3","title":"Same name","target":"q","add":["d"],"matched":"title"},
              {"source":"4","title":"Shared","target":"r","add":[],"matched":"ledger","held":"target_shared","would_add":4},
              {"source":"5","title":"Untitled twin","target":null,"add":[],"held":"target_untitled"},
              {"source":"6","title":"Later reason","target":null,"add":[],"held":"something_new"},
              {"source":"7","title":"Nothing to add","target":"s","add":[],"matched":"ledger"},
              {"source":"8","title":"Odd match","target":"u","add":["e"],"matched":"guess"}],
             "removals":{"trash":[{"dedup":"x","name":"IMG_2.HEIC"}],"album":[{"title":"Trip","name":"IMG_3.HEIC"}],
                         "albums_deleted":["Old"],"alarm":true}}
            """);

        Assert.Equal(9_000_000_000, plan.Summary.CopyBytes);
        Assert.Equal(["New", "Paired", "Same name", "Shared", "Untitled twin", "Later reason", "Odd match"],
            plan.Albums.Select(album => album.Title));
        var held = new ReplicateTargetPlan { Albums = plan.Albums };
        Assert.Equal(["New"], held.AlbumsToCreate.Select(album => album.Title));
        Assert.Equal(["Paired"], held.AlbumsPaired.Select(album => album.Title));
        // A match this version does not know is asked about, never filled silently.
        Assert.Equal(["Same name", "Odd match"], held.AlbumsTitleMatched.Select(album => album.Title));
        Assert.Equal(["q", "u"], held.TitleMatchedIds.Order());
        Assert.Equal(["Shared"], held.AlbumsHeldShared.Select(album => album.Title));
        Assert.Equal(4, held.AlbumsHeldShared[0].WouldAdd);
        Assert.Equal(["Untitled twin"], held.AlbumsHeldUntitled.Select(album => album.Title));
        Assert.Equal(["Later reason"], held.AlbumsHeldUnknown.Select(album => album.Title));
        Assert.Equal("IMG_2.HEIC", Assert.Single(plan.Removals.Trash).Name);
        Assert.Equal("Trip", Assert.Single(plan.Removals.Album).Title);
        Assert.True(plan.Removals.Alarm);
    }

    [Fact]
    public void OneEntryThatCannotBeReadEmptiesItsWholeList()
    {
        var plan = Plan("""
            {"albums":[{"title":"Fine","target":null,"add":["a"],"matched":"new"},7],
             "removals":{"trash":[{"dedup":"x","name":"a"},{"dedup":"y"}],"alarm":false}}
            """);

        Assert.Empty(plan.Albums);
        Assert.Empty(plan.Removals.Trash);
    }

    [Fact]
    public void TheEventsAreReadTolerantly()
    {
        var summary = ReplicatePlanSummary.From(JsonNode.Parse("""{"copy":2,"trash":"many"}""")!.AsObject());
        Assert.Equal(2, summary.Copy);
        Assert.Equal(0, summary.Trash);
        Assert.False(summary.IsEmpty);
        Assert.True(ReplicatePlanSummary.From(null).IsEmpty);
        // Albums held back are work deliberately not done.
        Assert.True(new ReplicatePlanSummary { AlbumsHeldUntitled = 2 }.IsEmpty);

        var held = ReplicatePlanHeld.From(JsonNode.Parse(
            """{"removals":"source_incomplete","album_create":"target_incomplete"}""")!.AsObject());
        Assert.Equal(ReplicateHeldRemovals.SourceIncomplete, held.Removals);
        Assert.Equal(ReplicateHeldAlbumCreate.TargetIncomplete, held.AlbumCreate);
        var later = ReplicatePlanHeld.From(JsonNode.Parse("""{"removals":"new_reason","album_create":null}""")!.AsObject());
        Assert.Equal(ReplicateHeldRemovals.Other, later.Removals);
        Assert.Null(later.AlbumCreate);
    }

    [Fact]
    public void EveryCounterOfAnotherTryIsAdded()
    {
        var names = new[]
        {
            "copied", "existing", "failed", "albums_created", "albums_filled", "albums_failed", "albums_adopted",
            "album_adds", "archived", "unarchived", "favourited", "unfavourited", "trashed", "removals_unconfirmed",
            "album_removals_unsupported", "removals_still_in_reference", "removals_unchecked", "title_fills_unconfirmed",
            "flags_failed"
        };
        var message = new JsonObject();
        for (var index = 0; index < names.Length; index++) message[names[index]] = index + 1;
        var one = ReplicateTotals.From(message);
        var twice = one.Add(one);

        var properties = typeof(ReplicateTotals).GetProperties().Where(property => property.PropertyType == typeof(int)).ToList();
        Assert.Equal(names.Length, properties.Count);
        Assert.All(properties, property =>
        {
            Assert.NotEqual(0, (int)property.GetValue(one)!);
            Assert.Equal(2 * (int)property.GetValue(one)!, (int)property.GetValue(twice)!);
        });
    }

    [Fact]
    public void TheChargeCountsOnlyTheCopiedItemsStillThere()
    {
        var charge = ReplicateCharge.Of("""{"items":{"a":{"q":4096},"b":{"q":0},"c":{"q":99}}}""",
            new HashSet<string> { "a", "b", "gone" }, complete: true);

        Assert.Equal(new ReplicateCharge(Copied: 3, Found: 2, Items: 1, Bytes: 4096, Complete: true), charge);
    }

    [Theory]
    // An item Google sent that could not be read carries a placeholder zero, and one with no charge field says nothing.
    [InlineData("""{"items":{"a":{"q":0,"u":1}}}""")]
    [InlineData("""{"items":{"a":{}}}""")]
    [InlineData("""{"items":{"a":{"q":null}}}""")]
    public void ACopyWhoseChargeCannotBeReadIsNotFound(string snapshot)
    {
        var charge = ReplicateCharge.Of(snapshot, new HashSet<string> { "a" }, complete: true);

        Assert.Equal(0, charge.Found);
        Assert.False(charge.Known);
    }

    [Fact]
    public void NothingChargedIsSaidOnlyWhenEveryCopyWasFoundInACompleteRead()
    {
        const string nothing = "Nothing the copies added counts against this account's storage.";
        Assert.Equal(nothing, ReplicateText.Storage(new ReplicateCharge(2, 2, 0, 0, Complete: true)));
        // Nothing copied: there is nothing whose charge could be missing.
        Assert.Equal(nothing, ReplicateText.Storage(new ReplicateCharge(0, 0, 0, 0, Complete: false)));

        Assert.Equal("2 of 2 copies were not found again, so their charge is not known.",
            ReplicateText.Storage(new ReplicateCharge(2, 0, 0, 0, Complete: true)));
        Assert.Equal("1 of 2 copies was not found again, so its charge is not known.",
            ReplicateText.Storage(new ReplicateCharge(2, 1, 0, 0, Complete: true)));
        Assert.Equal("The account was not read completely, so what the copies cost in storage is not known.",
            ReplicateText.Storage(new ReplicateCharge(2, 2, 0, 0, Complete: false)));
        Assert.Equal("1 copied item counts against this account's storage: 4 KB. 1 of 2 copies was not found again, "
            + "so its charge is not known.", ReplicateText.Storage(new ReplicateCharge(2, 1, 1, 4096, Complete: true)));
        Assert.Equal("Storage charged for the copies could not be read.", ReplicateText.Storage(null));
    }

    [Fact]
    public void AHoldSaysHowLongIsLeftAndNeverLessThanNothing()
    {
        var now = new DateTimeOffset(2026, 12, 23, 9, 0, 0, TimeSpan.Zero);
        var hold = new ReplicateHold(now.AddSeconds(59.2), 1, 3, 2);
        Assert.Equal("Waiting 60 s, then trying again with 2 at a time (retry 1 of 3).", ReplicateText.Waiting(hold, now));
        Assert.Equal("Waiting 0 s, then reading again (retry 1 of 3).",
            ReplicateText.Waiting(hold with { Threads = 0 }, now.AddSeconds(90)));
    }

    private static string Row(ReplicateTargetResult result, string label) =>
        ReplicateText.ResultRows(result).Single(row => row.Label == label).Value;

    /// <summary>The bridge sends the trash, archive and favourite counts only when it finishes.</summary>
    [Fact]
    public void ACountFromATryThatEndedEarlyIsNeverShownAsNought()
    {
        var cut = new ReplicateTargetResult
        {
            Totals = new ReplicateTotals { Copied = 2 },
            CountsAreLowerBound = true,
            RemovalsAttempted = true
        };

        Assert.Equal("at least 2", Row(cut, "Photos copied"));
        Assert.Equal("not known", Row(cut, "Failed"));
        Assert.Equal("not known, not known", Row(cut, "Albums created, filled"));
        Assert.Equal("not known, not known", Row(cut, "Archive, favourites changed"));
        Assert.Equal("not known", Row(cut, "Moved to the trash"));
        Assert.Equal("at least 3", Row(cut with { Totals = new ReplicateTotals { Trashed = 3 } }, "Moved to the trash"));
        // Whole counts are said as they are.
        Assert.Equal("0", Row(cut with { CountsAreLowerBound = false }, "Moved to the trash"));
    }

    [Theory]
    [InlineData(ReplicatePhase.Stopped, "Stopped")]
    [InlineData(ReplicatePhase.Failed, "Not finished")]
    [InlineData(ReplicatePhase.Applying, "Not checked yet")]
    [InlineData(ReplicatePhase.Verifying, "Not checked yet")]
    public void AResultThatWasNotCheckedIsNotCalledDone(ReplicatePhase phase, string status)
    {
        Assert.Equal(status, ReplicateText.ResultStatus(new ReplicateTargetResult(), phase));
        Assert.Equal("In line", ReplicateText.ResultStatus(new ReplicateTargetResult { Left = new() }, phase));
    }

    [Fact]
    public void TheCheckIsMentionedOnlyWhenThereIsOne()
    {
        var cut = new ReplicateTargetResult { CountsAreLowerBound = true };

        var unchecked_ = Assert.Single(ReplicateText.ResultNotes(cut));
        Assert.DoesNotContain("check below", unchecked_);
        Assert.Contains("Preview again", unchecked_);
        Assert.Contains("check below", Assert.Single(ReplicateText.ResultNotes(cut with { Left = new() })));
    }

    /// <summary>A hold the plan reports is never shown as nothing.</summary>
    [Fact]
    public void EveryHoldHasItsSentence()
    {
        Assert.Equal("No albums will be created on this account in this run, because its own albums could not all be "
            + "read.", ReplicateText.AlbumCreateHeld(ReplicateHeldAlbumCreate.TargetIncomplete));
        Assert.Equal("No albums will be created on this account in this run, because it has albums without a title, so "
            + "one of the same name cannot be ruled out.",
            ReplicateText.AlbumCreateHeld(ReplicateHeldAlbumCreate.TargetUntitled));
        Assert.Equal("No albums will be created on this account in this run, because Replicate could not rule out that "
            + "an album of that name exists.", ReplicateText.AlbumCreateHeld(ReplicateHeldAlbumCreate.Other));
        Assert.Equal("No removals are proposed, because the reference account could not be read completely. There is "
            + "nothing to confirm.", ReplicateText.RemovalsHeld);
        Assert.Equal("1 album is left alone on this account because it is shared or holds other people's photos.",
            ReplicateText.HeldSharedLine(1));
        Assert.Equal("2 albums are held back on this account for a reason this version of Photos Backup does not know, "
            + "so nothing is created or added.", ReplicateText.HeldUnknownLine(2));
        Assert.StartsWith("Not created: an album without a title", ReplicateText.HeldUntitledNote);
        Assert.StartsWith("1 album is not created", ReplicateText.HeldUntitledLine(1));
        Assert.Equal("Google asked the app to slow down", ReplicateText.SlowDown);
    }
}
