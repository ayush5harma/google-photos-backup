using System.Text.Json.Nodes;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>The run itself against a bridge that answers from a script (the Mac's ReplicateControllerTests). The real
/// bridge is driven by <see cref="ReplicateRealBridgeTests"/>.</summary>
public sealed class ReplicateCoordinatorTests : IDisposable
{
    private const string Reference = "ref@example.com";
    private const string First = "first@example.com";
    private const string Second = "second@example.com";

    private readonly string _root = Directory.CreateTempSubdirectory("replicate-").FullName;
    private readonly Host _host = new();
    private readonly World _world = new();
    private readonly ReplicateStore _store;
    private readonly ReplicateCoordinator _replicate;
    private DateTimeOffset _now = new(2026, 12, 1, 12, 0, 0, TimeSpan.Zero);
    private Action? _whileWaiting;

    public ReplicateCoordinatorTests()
    {
        _store = new ReplicateStore(_root);
        _replicate = new ReplicateCoordinator(_host, _store, new ScriptedBridge(_world.Answer), () => _now, (wait, _) =>
        {
            _now += wait;
            _whileWaiting?.Invoke();
            return Task.CompletedTask;
        });
    }

    public void Dispose() => Directory.Delete(_root, recursive: true);

    private ReplicateScreen Screen => _replicate.Screen;

    private ReplicateTargetPlan PlanOf(string account) => Screen.Plans[account];

    private static JsonObject Plan(int copy = 1, string[]? trash = null, string albums = "[]", int titleFills = 0,
        int albumsCreate = 0, int? trashCount = null, int albumsFill = 0)
    {
        var removals = new JsonArray((trash ?? []).Select(dedup =>
            (JsonNode)new JsonObject { ["dedup"] = dedup, ["name"] = $"secret-{dedup}.jpg" }).ToArray());
        return new JsonObject
        {
            ["summary"] = new JsonObject
            {
                ["copy"] = copy, ["copy_bytes"] = copy * 1000, ["trash"] = trashCount ?? (trash?.Length ?? 0),
                ["title_fills"] = titleFills, ["albums_create"] = albumsCreate, ["albums_fill"] = albumsFill
            },
            ["albums"] = JsonNode.Parse(albums),
            ["removals"] = new JsonObject { ["trash"] = removals, ["album"] = new JsonArray(), ["alarm"] = false }
        };
    }

    private static string TitleAlbum(params string[] targets) => "[" + string.Join(",", targets.Select(target =>
        $$"""{"source":"s-{{target}}","title":"Private {{target}}","target":"{{target}}","add":["k"],"matched":"title"}""")) + "]";

    [Fact]
    public async Task PreviewReadsTheReferenceThenEachTargetAndChangesNothing()
    {
        await _replicate.PreviewAsync();

        Assert.Equal([$"snapshot {Reference}", $"snapshot {First}", $"snapshot {Second}", $"replicate-plan {First}",
            $"replicate-plan {Second}"], _world.Commands);
        Assert.Equal(ReplicatePhase.Planned, Screen.Phase);
        Assert.True(Screen.CanReplicate);
        Assert.Equal(3, Screen.Reads.Count);
        // Planning is given no credential.
        Assert.All(_world.Requests.Where(request => request["command"]!.GetValue<string>() == "replicate-plan"),
            request => Assert.False(request.ContainsKey("auth_data")));
    }

    [Fact]
    public async Task ARunAppliesEachTargetWithNothingConfirmedThenReadsItAgain()
    {
        _world.Quota = 4096;
        await _replicate.PreviewAsync();
        _world.Commands.Clear();

        await _replicate.ReplicateAsync();

        Assert.Equal([$"replicate-apply {First}", $"replicate-apply {Second}", $"snapshot {First}",
            $"replicate-plan {First}", $"snapshot {Second}", $"replicate-plan {Second}"], _world.Commands);
        var apply = _world.Applies[0];
        Assert.False(apply["confirm_removals"]!.GetValue<bool>());
        Assert.False(apply["allow_title_fills"]!.GetValue<bool>());
        Assert.Equal("cred-" + First, apply["auth_data"]!.GetValue<string>());
        Assert.Equal("cred-" + Reference, apply["source_auth_data"]!.GetValue<string>());
        Assert.Equal(_store.PlanPath(First), apply["plan"]!.GetValue<string>());
        Assert.Equal(_store.LedgerPath(Reference, First), apply["ledger"]!.GetValue<string>());
        Assert.Equal(8, apply["threads"]!.GetValue<int>());
        Assert.Equal(ReplicatePhase.Finished, Screen.Phase);
        var result = Screen.Results[First];
        Assert.Equal(1, result.Totals.Copied);
        Assert.Equal(new ReplicateCharge(1, 1, 1, 4096, Complete: true), result.Charge);
        Assert.NotNull(result.Left);
        Assert.False(result.CountsAreLowerBound);
        Assert.False(_store.HasRunFiles);
    }

    [Theory]
    [InlineData("""{"items":{}}""", true)]
    [InlineData("""{"items":{"k1":{"q":0}}}""", false)]
    public async Task ACopyNotSeenInACompleteReadBackIsNotCalledFree(string snapshot, bool complete)
    {
        var applied = false;
        _world.OnApply = (_, _) => { applied = true; return null; };
        _world.OnSnapshot = (_, onEvent) => applied ? _world.Read(snapshot, complete, onEvent) : null;
        await _replicate.PreviewAsync();
        await _replicate.ReplicateAsync();

        var charge = Screen.Results[First].Charge!;
        Assert.False(charge.Known);
        Assert.DoesNotContain("Nothing the copies added", ReplicateText.Storage(charge));
    }

    /// <summary>A backup writes to the accounts, so a plan made before it may create an album a second time.
    /// </summary>
    [Fact]
    public async Task APlanDoesNotOutliveABackup()
    {
        const string ran = "A backup ran since the preview. Preview again.";
        _replicate.DiscardPlan(ran);
        Assert.Null(Screen.Notice);

        _world.Plans[First] = Plan(trash: ["a"]);
        await _replicate.PreviewAsync();
        var old = PlanOf(First);
        _replicate.DiscardPlan(ran);

        Assert.Equal(ReplicatePhase.Idle, Screen.Phase);
        Assert.Equal(ran, Screen.Notice);
        Assert.Empty(Screen.Plans);
        Assert.False(Screen.CanReplicate);
        Assert.False(_store.HasRunFiles);
        _replicate.ConfirmRemovals(First, old);
        Assert.Empty(Screen.ConfirmedRemovals);
        await _replicate.ReplicateAsync();
        Assert.Empty(_world.Applies);

        // A finished run's result stays on the page.
        await _replicate.PreviewAsync();
        await _replicate.ReplicateAsync();
        _replicate.DiscardPlan(ran);
        Assert.Equal(ReplicatePhase.Finished, Screen.Phase);
        Assert.NotEmpty(Screen.Results);
    }

    [Fact]
    public async Task RemovingAnAccountKeepsItsPairingAndDeletesItsSnapshots()
    {
        _store.Prepare();
        var path = _store.LedgerPath(Reference, First);
        File.WriteAllText(path, """{"v":1,"albums":{"s":{"target":"t","title":"Private trip","members":[]}}}""");
        await _replicate.PreviewAsync();
        Assert.True(_store.HasRunFiles);
        _host.List.RemoveAll(account => account.Id == First);

        Assert.Equal(ReplicateLedgerFate.Kept, _replicate.ForgetAccount(First));

        Assert.DoesNotContain("Private", File.ReadAllText(path));
        Assert.False(_store.HasRunFiles);
        Assert.Empty(Screen.Plans);
    }

    [Fact]
    public async Task ARemovalRunsOnlyForTheTargetItWasConfirmedFor()
    {
        _world.Plans[First] = Plan(trash: ["a", "b"]);
        _world.Plans[Second] = Plan(trash: ["c"]);
        await _replicate.PreviewAsync();
        Assert.Equal(2, PlanOf(First).RemovalCount);
        Assert.Empty(Screen.ConfirmedRemovals);

        _replicate.ConfirmRemovals(First, PlanOf(First));
        Assert.Equal([First], Screen.ConfirmedRemovals);
        await _replicate.ReplicateAsync();

        Assert.Equal([true, false], _world.Applies.Select(apply => apply["confirm_removals"]!.GetValue<bool>()));
        Assert.True(Screen.Results[First].RemovalsConfirmed);
    }

    [Fact]
    public async Task AConfirmationDoesNotOutliveItsPlan()
    {
        _world.Plans[First] = Plan(trash: ["a"]);
        await _replicate.PreviewAsync();
        var old = PlanOf(First);
        _replicate.ConfirmRemovals(First, old);

        await _replicate.PreviewAsync();
        Assert.Empty(Screen.ConfirmedRemovals);
        // A sheet still holding the earlier plan confirms nothing.
        _replicate.ConfirmRemovals(First, old);
        Assert.Empty(Screen.ConfirmedRemovals);

        _replicate.ConfirmRemovals(First, PlanOf(First));
        _replicate.ChooseReference(First);
        Assert.Equal(ReplicatePhase.Idle, Screen.Phase);
        Assert.Empty(Screen.Plans);
        Assert.False(_store.HasRunFiles);
    }

    [Fact]
    public async Task APlanForAnotherReferenceIsNeverApplied()
    {
        await _replicate.PreviewAsync();
        _host.ReferenceChoice = First;
        _world.Commands.Clear();

        await _replicate.ReplicateAsync();

        Assert.Empty(_world.Commands);
        Assert.Empty(Screen.Plans);
        Assert.Contains("Preview again", Screen.Notice);
    }

    [Theory]
    [InlineData(2)]
    [InlineData(0)]
    public async Task RemovalsThatCannotBeListedAreNeverConfirmable(int listed)
    {
        _world.Plans[First] = Plan(trash: listed == 0 ? [] : ["a", "b"], trashCount: 3);
        await _replicate.PreviewAsync();

        Assert.True(PlanOf(First).RemovalsUnlisted);
        Assert.Equal(0, PlanOf(First).RemovalCount);
        _replicate.ConfirmRemovals(First, PlanOf(First));
        Assert.Empty(Screen.ConfirmedRemovals);
        await _replicate.ReplicateAsync();
        Assert.All(_world.Applies, apply => Assert.False(apply["confirm_removals"]!.GetValue<bool>()));
    }

    [Fact]
    public async Task AnUnreadablePlanFileConfirmsNothing()
    {
        _world.PlanFileText = "not json";
        _world.Plans[First] = Plan(trash: ["a"], titleFills: 1, albums: TitleAlbum("x"));
        await _replicate.PreviewAsync();

        _replicate.ConfirmRemovals(First, PlanOf(First));
        _replicate.ConfirmTitleFills(First, PlanOf(First));

        Assert.True(PlanOf(First).RemovalsUnlisted);
        Assert.True(PlanOf(First).AlbumsUnlisted);
        Assert.Empty(Screen.ConfirmedRemovals);
        Assert.Empty(Screen.ConfirmedTitleFills);
    }

    [Fact]
    public async Task ATitleFillNeedsItsOwnConfirmationForThatAccountAndRun()
    {
        _world.Plans[First] = Plan(titleFills: 1, albumsFill: 1, albums: TitleAlbum("x"));
        _world.Plans[Second] = Plan(titleFills: 1, albumsFill: 1, albums: TitleAlbum("x"));
        await _replicate.PreviewAsync();

        _replicate.ConfirmTitleFills(First, PlanOf(First));
        _replicate.ConfirmTitleFills(Second, PlanOf(Second));
        _replicate.WithdrawTitleFills(Second);
        Assert.Equal([First], Screen.ConfirmedTitleFills);
        await _replicate.ReplicateAsync();

        Assert.Equal([true, false], _world.Applies.Select(apply => apply["allow_title_fills"]!.GetValue<bool>()));
    }

    [Fact]
    public async Task AListOfAlbumsShorterThanItsCountIsNotConfirmable()
    {
        _world.Plans[First] = Plan(titleFills: 2, albums: TitleAlbum("x"));
        await _replicate.PreviewAsync();

        Assert.True(PlanOf(First).AlbumsUnlisted);
        _replicate.ConfirmTitleFills(First, PlanOf(First));
        Assert.Empty(Screen.ConfirmedTitleFills);
    }

    [Theory]
    [InlineData("albums_fill", "[]")]
    [InlineData("albums_create", "[]")]
    [InlineData("albums_held_shared", "[]")]
    [InlineData("albums_held_untitled", "[]")]
    // A list the file does not carry, or with one entry that cannot be read, is not a list of nothing.
    [InlineData("album_adds", "null")]
    [InlineData("album_adds", """[{"title":"Private","target":"t","add":["k"],"matched":"title"},7]""")]
    public async Task AlbumsThatCannotAllBeListedAreSaidToBe(string counted, string albums)
    {
        var plan = Plan(albums: albums);
        plan["summary"]![counted] = 2;
        _world.Plans[First] = plan;
        await _replicate.PreviewAsync();

        Assert.True(PlanOf(First).AlbumsUnlisted);
        Assert.Contains(ReplicateText.AlbumListUnreadable, ReplicateText.UnlistedAlbums(PlanOf(First)));
    }

    [Fact]
    public async Task HeldAlbumsThatCannotBeListedAreStillCounted()
    {
        _world.PlanFileText = "not json";
        var plan = Plan(copy: 0);
        plan["summary"]!["albums_held_shared"] = 2;
        plan["summary"]!["albums_held_untitled"] = 1;
        _world.Plans[First] = plan;
        await _replicate.PreviewAsync();

        var lines = ReplicateText.UnlistedAlbums(PlanOf(First));
        Assert.Contains(ReplicateText.AlbumListUnreadable, lines);
        Assert.Contains(ReplicateText.HeldSharedLine(2), lines);
        Assert.Contains(ReplicateText.HeldUntitledLine(1), lines);
        Assert.Contains(_host.Lines, line => line.Contains("2 shared albums left alone") && line.Contains("1 album not created"));
    }

    [Fact]
    public async Task AHeldSharedAlbumWithNothingToAddIsNotCounted()
    {
        // The bridge counts a held shared album only when it would have received something.
        var plan = Plan(albums: """[{"title":"Private","target":"t","add":[],"held":"target_shared","would_add":0,"matched":"ledger"}]""");
        _world.Plans[First] = plan;
        await _replicate.PreviewAsync();

        Assert.False(PlanOf(First).AlbumsUnlisted);
        Assert.Empty(ReplicateText.UnlistedAlbums(PlanOf(First)));
    }

    [Fact]
    public async Task HoldsAreKeptForThePageAndCountedInTheLogWithoutTitles()
    {
        var plan = Plan(albums: """
            [{"source":"1","title":"Private shared","target":"r","add":[],"matched":"ledger","held":"target_shared","would_add":2},
             {"source":"2","title":"Private twin","target":null,"add":[],"held":"target_untitled"}]
            """);
        _world.Plans[First] = plan;
        _world.Held = new JsonObject { ["removals"] = "source_incomplete", ["album_create"] = "target_incomplete" };
        await _replicate.PreviewAsync();

        Assert.Equal(ReplicateHeldRemovals.SourceIncomplete, PlanOf(First).Held.Removals);
        Assert.Equal(ReplicateHeldAlbumCreate.TargetIncomplete, PlanOf(First).Held.AlbumCreate);
        Assert.Single(PlanOf(First).AlbumsHeldShared);
        Assert.Single(PlanOf(First).AlbumsHeldUntitled);
        Assert.Contains(_host.Lines, line => line.Contains("removals held back, album creation held back, 1 shared album left alone, 1 album not created"));
        Assert.DoesNotContain(_host.Lines, line => line.Contains("Private"));
    }

    [Fact]
    public async Task ATargetWithNothingToDoIsNotApplied()
    {
        _world.Plans[First] = Plan(copy: 0);
        await _replicate.PreviewAsync();
        await _replicate.ReplicateAsync();

        Assert.Equal([Second], _world.Applies.Select(World.AccountOf));
        Assert.False(Screen.Results.ContainsKey(First));
    }

    [Fact]
    public async Task ASwitchedOffOrLeftOutTargetIsNeverRead()
    {
        _replicate.SetTarget(First, on: false);
        _host.LeftOut.Add(Second);
        await _replicate.PreviewAsync();
        Assert.Empty(_world.Commands);
        Assert.Equal(ReplicateBlock.AllSwitchedOff, Screen.Eligibility.Blocked);
        Assert.False(Screen.CanPreview);

        _replicate.SetTarget(First, on: true);
        await _replicate.PreviewAsync();
        Assert.DoesNotContain(_world.Commands, command => command.EndsWith(Second));
    }

    [Fact]
    public async Task FewerThanTwoAccountsReadNothing()
    {
        _host.List.RemoveRange(1, 2);
        await _replicate.PreviewAsync();

        Assert.Empty(_world.Commands);
        Assert.Equal("Sign in a second Google account to use Replicate.", Screen.Notice);
    }

    [Fact]
    public void ForgettingAnAccountTouchesOnlyItsLedgers()
    {
        const string ledger = """{"v":1,"albums":{"s":{"target":"t","title":"Private trip","members":[]}}}""";
        _store.Prepare();
        var untouched = _store.LedgerPath(Reference, Second);
        string[] its = [_store.LedgerPath(Reference, First), _store.LedgerPath(First, Reference), _store.LedgerPath(Second, First)];
        foreach (var path in its.Append(untouched)) File.WriteAllText(path, ledger);

        _replicate.ForgetAccount(First);

        Assert.All(its, path => Assert.DoesNotContain("Private", File.ReadAllText(path)));
        Assert.Equal(ledger, File.ReadAllText(untouched));
    }

    [Fact]
    public async Task LeftoversGoAtLaunchAndAPlanOnScreenStaysUntilTheAppCloses()
    {
        _store.Prepare();
        File.WriteAllText(_store.SnapshotPath(Reference), "{}");
        _replicate.DiscardLeftovers();
        Assert.False(_store.HasRunFiles);

        await _replicate.PreviewAsync();
        _replicate.DiscardLeftovers();
        Assert.True(File.Exists(_store.PlanPath(First)));
        _replicate.DiscardLeftovers(atQuit: true);
        Assert.False(_store.HasRunFiles);
    }

    [Fact]
    public async Task WhileItRunsTheSwitchesAndTheReferenceAreFrozen()
    {
        _world.OnApply = (_, _) =>
        {
            Assert.True(_replicate.IsRunning);
            Assert.False(Screen.CanPreview);
            _replicate.SetTarget(First, on: false);
            _replicate.ChooseReference(Second);
            _replicate.ForgetAccount(First);
            return null;
        };
        await _replicate.PreviewAsync();
        await _replicate.ReplicateAsync();

        Assert.Empty(_host.SwitchedOff);
        Assert.Null(_host.ReferenceChoice);
        Assert.Equal(2, _world.Applies.Count);
    }

    [Fact]
    public async Task SomethingElseUsingTheAccountsHoldsPreviewAndReplicateBack()
    {
        _host.BusyWith = "A backup";
        await _replicate.PreviewAsync();
        Assert.Empty(_world.Commands);
        Assert.Equal("A backup is running. Replicate can start when it ends.", Screen.Notice);
        Assert.False(Screen.CanPreview);

        _host.BusyWith = null;
        await _replicate.PreviewAsync();
        _world.Commands.Clear();
        _host.BusyWith = "An iCloud import";
        await _replicate.ReplicateAsync();

        Assert.Empty(_world.Commands);
        Assert.False(Screen.CanReplicate);
        Assert.Equal(ReplicatePhase.Planned, Screen.Phase);
    }

    [Fact]
    public async Task ATargetUntickedDuringTheRunIsLeftAlone()
    {
        _world.OnApply = (account, _) =>
        {
            if (account == First) _host.LeftOut.Add(Second);
            return null;
        };
        await _replicate.PreviewAsync();
        _world.Commands.Clear();
        await _replicate.ReplicateAsync();

        Assert.DoesNotContain(_world.Commands, command => command.EndsWith(Second));
        Assert.True(Screen.Results[Second].LeftOutDuringRun);
        Assert.Equal(ReplicatePhase.Finished, Screen.Phase);
    }

    private static int Emit(Action<JsonObject> onEvent, int code, params string[] events)
    {
        foreach (var line in events) onEvent((JsonObject)JsonNode.Parse(line)!);
        return code;
    }

    private const string Copied = """{"type":"replicate_item","dedup":"k1","status":"uploaded"}""";
    private const string Limited = """{"type":"fatal","kind":"rate_limit","message":"429"}""";

    [Fact]
    public async Task StopEndsTheRunAndNothingFollows()
    {
        _world.OnApply = (_, onEvent) =>
        {
            Emit(onEvent, 0, Copied);
            _replicate.Stop();
            return Emit(onEvent, 5, """{"type":"stopped"}""");
        };
        await _replicate.PreviewAsync();
        _world.Commands.Clear();
        await _replicate.ReplicateAsync();

        Assert.Equal([$"replicate-apply {First}"], _world.Commands);
        Assert.Equal(ReplicatePhase.Stopped, Screen.Phase);
        Assert.Equal(ReplicateText.Stopped, Screen.Notice);
        Assert.Equal(1, Screen.Results[First].Totals.Copied);
        Assert.True(Screen.Results[First].CountsAreLowerBound);
        Assert.False(_store.HasRunFiles);
    }

    [Fact]
    public async Task AStopDuringConfirmedRemovalsDoesNotSayNoneWereMade()
    {
        _world.Plans[First] = Plan(trash: ["a"]);
        _world.OnApply = (_, onEvent) =>
        {
            _replicate.Stop();
            return Emit(onEvent, 5, """{"type":"stopped"}""");
        };
        await _replicate.PreviewAsync();
        _replicate.ConfirmRemovals(First, PlanOf(First));
        await _replicate.ReplicateAsync();

        var result = Screen.Results[First];
        Assert.True(result.RemovalsAttempted);
        Assert.Equal("Stopped", ReplicateText.ResultStatus(result, Screen.Phase));
        Assert.Contains(("Moved to the trash", "not known"), ReplicateText.ResultRows(result));
        Assert.Contains(_host.Recorded, line => line.Contains("how many were moved to the trash is not known"));
    }

    [Fact]
    public async Task TheLineAfterARetryDoesNotUnderReportRemovals()
    {
        _world.Plans[First] = Plan(trash: ["a", "b"]);
        var tries = 0;
        _world.OnApply = (account, onEvent) =>
        {
            if (account != First || tries++ > 0) return null;
            // The retry's plan lists something unseen, so it goes on without removals.
            _world.Plans[First] = Plan(trash: ["z"]);
            return Emit(onEvent, 6, Limited);
        };
        await _replicate.PreviewAsync();
        _replicate.ConfirmRemovals(First, PlanOf(First));
        await _replicate.ReplicateAsync();

        var result = Screen.Results[First];
        Assert.False(result.RemovalsConfirmed);
        Assert.True(result.RemovalsAttempted);
        Assert.Contains(("Moved to the trash", "not known"), ReplicateText.ResultRows(result));
        var line = Assert.Single(_host.Recorded, line => line.StartsWith("Replicate to f***@example.com: copied "));
        Assert.Contains("an unknown number moved to the trash", line);
        Assert.Contains("counts may be short", line);
    }

    [Fact]
    public async Task ARateLimitWaitsAndCarriesOnWithHalfTheThreads()
    {
        var tries = 0;
        _world.OnApply = (account, onEvent) => account == First && tries++ == 0 ? Emit(onEvent, 6, Copied, Limited) : null;
        await _replicate.PreviewAsync();
        var began = _now;
        await _replicate.ReplicateAsync();

        Assert.Equal([8, 4, 8], _world.Applies.Select(apply => apply["threads"]!.GetValue<int>()));
        Assert.Equal(TimeSpan.FromSeconds(60), _now - began);
        var result = Screen.Results[First];
        Assert.Equal(2, result.Totals.Copied);
        Assert.True(result.CountsAreLowerBound);
        Assert.Equal(ReplicatePhase.Finished, Screen.Phase);
    }

    [Fact]
    public async Task AfterThreeRetriesTheRunFailsAndThreadsNeverGoBelowOne()
    {
        _host.Threads = 2;
        _world.OnApply = (_, onEvent) => Emit(onEvent, 6, Limited);
        await _replicate.PreviewAsync();
        var began = _now;
        await _replicate.ReplicateAsync();

        Assert.Equal([2, 1, 1, 1], _world.Applies.Select(apply => apply["threads"]!.GetValue<int>()));
        Assert.Equal(TimeSpan.FromSeconds(60 + 120 + 240), _now - began);
        Assert.Equal(ReplicatePhase.Failed, Screen.Phase);
        Assert.Contains("slow down", Screen.Notice);
    }

    [Fact]
    public async Task StopIsHeardDuringAHoldAndKeepsTheCounts()
    {
        _world.OnApply = (_, onEvent) => Emit(onEvent, 6, Copied, Limited);
        await _replicate.PreviewAsync();
        var began = _now;
        _whileWaiting = _replicate.Stop;
        await _replicate.ReplicateAsync();

        Assert.Single(_world.Applies);
        Assert.Equal(TimeSpan.FromSeconds(1), _now - began);
        Assert.Equal(ReplicatePhase.Stopped, Screen.Phase);
        Assert.Equal(1, Screen.Results[First].Totals.Copied);
        Assert.Null(Screen.Applying);
    }

    [Fact]
    public async Task AHoldIsShownWhileItLasts()
    {
        var tries = 0;
        ReplicateHold? shown = null;
        _world.OnApply = (_, onEvent) => tries++ == 0 ? Emit(onEvent, 6, Limited) : null;
        _whileWaiting = () => shown ??= Screen.Applying?.Hold;
        await _replicate.PreviewAsync();
        await _replicate.ReplicateAsync();

        Assert.Equal((1, 3, 4), (shown!.Retry, shown.Of, shown.Threads));
    }

    [Theory]
    [InlineData(new[] { "a", "z" }, true)]
    [InlineData(new[] { "a" }, false)]
    public async Task APlanMadeAgainKeepsAConfirmationOnlyForRemovalsThatWereSeen(string[] after, bool lapses)
    {
        _world.Plans[First] = Plan(trash: ["a", "b"]);
        var tries = 0;
        _world.OnApply = (account, onEvent) =>
        {
            if (account != First || tries++ > 0) return null;
            _world.Plans[First] = Plan(trash: after);
            return Emit(onEvent, 6, Limited);
        };
        await _replicate.PreviewAsync();
        _replicate.ConfirmRemovals(First, PlanOf(First));
        await _replicate.ReplicateAsync();

        Assert.Equal(!lapses, _world.Applies[1]["confirm_removals"]!.GetValue<bool>());
        Assert.Equal(lapses, Screen.Results[First].ConfirmationLapsed);
    }

    /// <summary>With the second plan unreadable its lists are empty, which is a subset of anything: only "it could
    /// not be listed" keeps the confirmations from carrying over.</summary>
    [Fact]
    public async Task APlanMadeAgainThatCannotBeReadKeepsNoConfirmation()
    {
        _world.Plans[First] = Plan(trash: ["a"], titleFills: 1, albumsFill: 1, albums: TitleAlbum("x"));
        var tries = 0;
        _world.OnApply = (account, onEvent) =>
        {
            if (account != First || tries++ > 0) return null;
            _world.PlanFileText = "not json";
            return Emit(onEvent, 6, Limited);
        };
        await _replicate.PreviewAsync();
        _replicate.ConfirmRemovals(First, PlanOf(First));
        _replicate.ConfirmTitleFills(First, PlanOf(First));
        await _replicate.ReplicateAsync();

        var retry = _world.Applies[1];
        Assert.False(retry["confirm_removals"]!.GetValue<bool>());
        Assert.False(retry["allow_title_fills"]!.GetValue<bool>());
        Assert.True(Screen.Results[First].ConfirmationLapsed);
        Assert.True(Screen.Results[First].TitleFillsLapsed);
    }

    [Theory]
    [InlineData(true, false)]
    [InlineData(false, true)]
    public async Task AnAlarmFromEitherThePlanOrItsFileReachesThePage(bool fromEvent, bool fromFile)
    {
        var plan = Plan(trash: ["a"]);
        plan["removals"]!["alarm"] = fromFile;
        _world.Plans[First] = plan;
        _world.Alarm = fromEvent;
        await _replicate.PreviewAsync();

        Assert.True(PlanOf(First).Alarm);
        Assert.Contains(_host.Lines, line => line.Contains("alarm raised"));
    }

    /// <summary>A Stop must not end the bridge while the request it is waiting on may still answer: an album Google
    /// has just made is written to the ledger only then.</summary>
    [Fact]
    public async Task TheStopGraceOutlastsEveryRequestTimeout()
    {
        await _replicate.PreviewAsync();
        await _replicate.ReplicateAsync();

        var timeouts = _world.Requests.Where(request => request["timeout"] is not null)
            .Select(request => TimeSpan.FromSeconds(request["timeout"]!.GetValue<int>())).ToList();
        Assert.NotEmpty(timeouts);
        Assert.All(timeouts, timeout => Assert.True(ReplicateCoordinator.StopGrace >= timeout + TimeSpan.FromSeconds(30)));
    }

    [Fact]
    public async Task APlanMadeAgainThatMatchesAnotherAlbumByTitleFillsNothing()
    {
        _world.Plans[First] = Plan(titleFills: 1, albumsFill: 1, albums: TitleAlbum("x"));
        var tries = 0;
        _world.OnApply = (account, onEvent) =>
        {
            if (account != First || tries++ > 0) return null;
            // The same title under another id is another album.
            _world.Plans[First] = Plan(titleFills: 1, albumsFill: 1, albums: TitleAlbum("y"));
            return Emit(onEvent, 6, Limited);
        };
        await _replicate.PreviewAsync();
        _replicate.ConfirmTitleFills(First, PlanOf(First));
        await _replicate.ReplicateAsync();

        Assert.False(_world.Applies[1]["allow_title_fills"]!.GetValue<bool>());
        Assert.True(Screen.Results[First].TitleFillsLapsed);
    }

    [Fact]
    public async Task ARateLimitedReadIsHeldAndAskedAgain()
    {
        var limited = 1;
        _world.OnSnapshot = (_, onEvent) => limited-- > 0 ? Emit(onEvent, 6, Limited) : null;
        await _replicate.PreviewAsync();

        Assert.Equal(ReplicatePhase.Planned, Screen.Phase);
        Assert.Equal(2, _world.Commands.Count(command => command == $"snapshot {Reference}"));

        _world.Commands.Clear();
        limited = 100;
        await _replicate.PreviewAsync();
        Assert.Equal(4, _world.Commands.Count);
        Assert.Equal(ReplicatePhase.Failed, Screen.Phase);
    }

    [Fact]
    public async Task AnApplyThatEndsWithoutItsResultIsAFailure()
    {
        _world.OnApply = (_, _) => 0;
        await _replicate.PreviewAsync();
        await _replicate.ReplicateAsync();

        Assert.Equal(ReplicatePhase.Failed, Screen.Phase);
        Assert.Contains("ended without a result", Screen.Notice);
        Assert.Single(_world.Applies);
    }

    [Theory]
    [InlineData(2, "Google refused an account")]
    [InlineData(3, "could not be reached")]
    [InlineData(4, "no longer matches the accounts")]
    [InlineData(1, "The uploader failed.")]
    [InlineData(9, "exit 9")]
    public async Task AnExitStatusWithNoFatalLineStillSaysWhatHappened(int code, string said)
    {
        _world.OnApply = (_, _) => code;
        await _replicate.PreviewAsync();
        await _replicate.ReplicateAsync();

        Assert.Contains(said, Screen.Notice);
        Assert.Contains(_host.Problems, line => line.StartsWith("Replicate failed: "));
    }

    [Fact]
    public async Task WhatTheBridgeSaidAboutAFailureIsNotRepeated()
    {
        _world.OnSnapshot = (_, onEvent) => Emit(onEvent, 2, """{"type":"fatal","kind":"auth","message":"aas_et/secret"}""");
        await _replicate.PreviewAsync();
        Assert.DoesNotContain("secret", Screen.Notice);

        _world.OnSnapshot = (_, _) => throw new IOException("cred-first@example.com");
        await _replicate.PreviewAsync();
        Assert.Equal("The uploader could not complete.", Screen.Notice);

        _world.OnSnapshot = (_, _) => throw new InvalidOperationException("The uploader could not be started.");
        await _replicate.PreviewAsync();
        Assert.Equal("The uploader could not be started.", Screen.Notice);
        Assert.Equal(ReplicatePhase.Failed, Screen.Phase);
    }

    [Fact]
    public async Task AFailedReadBackKeepsWhatTheCopyDid()
    {
        var applied = false;
        _world.OnApply = (_, _) => { applied = true; return null; };
        _world.OnSnapshot = (_, _) => applied ? 3 : null;
        await _replicate.PreviewAsync();
        await _replicate.ReplicateAsync();

        Assert.Equal(ReplicatePhase.Failed, Screen.Phase);
        Assert.Equal(1, Screen.Results[First].Totals.Copied);
        Assert.Null(Screen.Results[First].Left);
    }

    [Fact]
    public async Task FailedFilesAndAlbumsReachThePageAndNotTheLog()
    {
        _world.OnApply = (_, onEvent) => Emit(onEvent, 0,
            """{"type":"replicate_item_failed","dedup":"k","name":"secret-face.jpg","message":"copy failed"}""",
            """{"type":"replicate_album_failed","source":"1","title":"Private trip","message":"refused"}""",
            """{"type":"replicate_done","failed":1,"albums_failed":1}""");
        await _replicate.PreviewAsync();
        await _replicate.ReplicateAsync();

        Assert.Equal("secret-face.jpg", Screen.Results[First].Failures[0].Name);
        Assert.Equal("Private trip", Screen.Results[First].FailedAlbums[0].Title);
        Assert.Contains(_host.Lines, line => line.Contains("1 failed") && line.EndsWith("1 album failed"));
    }

    [Fact]
    public async Task TheLogCarriesNoAddressCredentialTitleOrName()
    {
        _world.Plans[First] = Plan(trash: ["a"], titleFills: 1, albums: TitleAlbum("x"));
        var tries = 0;
        _world.OnApply = (_, onEvent) => tries++ == 0 ? Emit(onEvent, 6, Limited) : null;
        await _replicate.PreviewAsync();
        _replicate.ConfirmRemovals(First, PlanOf(First));
        await _replicate.ReplicateAsync();

        Assert.NotEmpty(_host.Lines);
        foreach (var secret in new[] { "cred-", Reference, First, Second, "secret-", "Private" })
            Assert.DoesNotContain(_host.Lines, line => line.Contains(secret));
        Assert.Contains(_host.Lines, line => line.Contains("f***@example.com"));
        // The preview only reads, so only the run is kept in the activity history.
        Assert.DoesNotContain(_host.Recorded, line => line.Contains("preview") || line.Contains("planned"));
        Assert.Contains("Replicate finished", _host.Recorded);
    }

    private sealed class Host : IReplicateHost
    {
        public List<BackupAccount> List { get; } =
            [new(Reference, Reference), new(First, First), new(Second, Second)];
        public HashSet<string> LeftOut { get; } = [];
        private readonly HashSet<string> _off = [];
        public List<string> Lines { get; } = [];
        public List<string> Problems { get; } = [];
        public List<string> Recorded { get; } = [];

        public IReadOnlyList<BackupAccount> Accounts => List;
        public bool HasCredential(string account) => true;
        public string? Credential(string account) => "cred-" + account;
        public bool IsIncluded(string account) => !LeftOut.Contains(account);
        public string? ReferenceChoice { get; set; }
        public IReadOnlySet<string> SwitchedOff => _off;
        public void SetSwitchedOff(string account, bool off)
        {
            if (off) _off.Add(account);
            else _off.Remove(account);
        }
        public int Threads { get; set; } = 8;
        public string? BusyWith { get; set; }
        public void Log(string message, bool problem, bool record)
        {
            Lines.Add(message);
            if (problem) Problems.Add(message);
            if (record) Recorded.Add(message);
        }
    }

    /// <summary>Snapshot and plan files where the request says, and the events of the bridge contract.</summary>
    private sealed class World
    {
        public List<string> Commands { get; } = [];
        public List<JsonObject> Requests { get; } = [];
        public List<JsonObject> Applies { get; } = [];
        public Dictionary<string, JsonObject> Plans { get; } = [];
        public JsonObject Held { get; set; } = [];
        public bool Alarm { get; set; }
        public string? PlanFileText { get; set; }
        public int Quota { get; set; }
        /// <summary>Null: answer as usual.</summary>
        public Func<string, Action<JsonObject>, int?>? OnApply { get; set; }
        public Func<string, Action<JsonObject>, int?>? OnSnapshot { get; set; }

        private static readonly Dictionary<string, string> Accounts =
            new[] { Reference, First, Second }.ToDictionary(AccountStore.Reference);

        /// <summary>Whose files a request names.</summary>
        public static string AccountOf(JsonObject request)
        {
            var path = (request["command"]!.GetValue<string>() == "snapshot" ? request["out"] : request["target"])!.GetValue<string>();
            return Accounts[Path.GetFileNameWithoutExtension(path)["snapshot-".Length..]];
        }

        /// <summary>A read that wrote <paramref name="snapshot"/>.</summary>
        public int Read(string snapshot, bool complete, Action<JsonObject> onEvent)
        {
            File.WriteAllText(Requests[^1]["out"]!.GetValue<string>(), snapshot);
            return Emit(onEvent, 0, $$"""{"type":"snapshot","items":1,"albums":0,"complete":{{(complete ? "true" : "false")}}}""",
                """{"type":"done"}""");
        }

        public Task<int> Answer(JsonObject request, Action<JsonObject> onEvent, CancellationToken token)
        {
            var command = request["command"]!.GetValue<string>();
            var account = AccountOf(request);
            var copy = (JsonObject)request.DeepClone();
            Commands.Add($"{command} {account}");
            Requests.Add(copy);
            switch (command)
            {
                case "snapshot":
                    if (OnSnapshot?.Invoke(account, onEvent) is { } failed) return Task.FromResult(failed);
                    File.WriteAllText(request["out"]!.GetValue<string>(),
                        new JsonObject { ["items"] = new JsonObject { ["k1"] = new JsonObject { ["q"] = Quota } } }.ToJsonString());
                    Emit(onEvent, 0, """{"type":"snapshot_progress","pages":1,"items":1}""",
                        """{"type":"snapshot","items":1,"albums":0,"complete":true}""", """{"type":"done"}""");
                    break;
                case "replicate-plan":
                    var plan = Plans.TryGetValue(account, out var scripted) ? scripted : Plan();
                    File.WriteAllText(request["out"]!.GetValue<string>(), PlanFileText ?? plan.ToJsonString());
                    onEvent(new JsonObject
                    {
                        ["type"] = "plan", ["summary"] = plan["summary"]!.DeepClone(), ["held"] = Held.DeepClone(),
                        ["alarm"] = Alarm && account == First
                    });
                    break;
                default:
                    Applies.Add(copy);
                    if (OnApply?.Invoke(account, onEvent) is { } code) return Task.FromResult(code);
                    Emit(onEvent, 0, Copied, """{"type":"replicate_done","copied":1}""", """{"type":"done"}""");
                    break;
            }
            return Task.FromResult(0);
        }
    }
}
