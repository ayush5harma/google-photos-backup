using System.Diagnostics;
using System.Text.Json.Nodes;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>
/// Replicate end to end, the Mac's ReplicateRealBridgeTests: the coordinator and the production
/// <see cref="BridgeProcessClient"/>, which starts the real Bridge/gpmc_bridge.py and Bridge/replicate.py as one
/// child per request, against Tests/E2E/fake_gpmc with two fake accounts. Not covered: the window and the Windows
/// credential store. Nothing here reaches Google.
/// </summary>
public sealed class ReplicateRealBridgeTests : IAsyncLifetime
{
    private const string Reference = "ref@example.com";
    private const string Target = "dst@example.com";
    private const string Other = "oth@example.com";

    private readonly string _root = Directory.CreateTempSubdirectory("replicate-bridge-").FullName;
    private readonly string _runtime;
    private readonly RecordingBridge _bridge;
    private readonly ReplicateStore _store;
    private readonly Host _host = new();
    private ReplicateCoordinator _replicate;
    private DateTimeOffset _now = DateTimeOffset.UnixEpoch;
    private Action? _whileWaiting;

    public ReplicateRealBridgeTests()
    {
        var repository = new DirectoryInfo(AppContext.BaseDirectory);
        while (!File.Exists(Path.Combine(repository.FullName, "Bridge", "gpmc_bridge.py")))
            repository = repository.Parent ?? throw new InvalidOperationException("The repository was not found.");
        _runtime = Path.Combine(_root, "runtime");
        CopyFolder(Path.Combine(repository.FullName, "Tests", "E2E", "fake_gpmc"), Path.Combine(_runtime, "site-packages"));
        foreach (var script in new[] { "gpmc_bridge.py", "replicate.py" })
            File.Copy(Path.Combine(repository.FullName, "Bridge", script), Path.Combine(_runtime, script));
        _bridge = new RecordingBridge(new BridgeProcessClient(TestPython.Path, Path.Combine(_runtime, "gpmc_bridge.py"))
        {
            StopGrace = TimeSpan.FromSeconds(30)
        });
        _store = new ReplicateStore(Path.Combine(_root, "data"));
        _replicate = new ReplicateCoordinator(_host, _store, _bridge);
    }

    /// <summary>Reference: a, b, c in the album Trip, b archived, c a favourite. Target: a only.</summary>
    public async Task InitializeAsync()
    {
        // Several pages, as a real account does.
        Given();
        await UploadAsync(Reference, ["a.jpg", "b.jpg", "c.jpg"], album: "Trip");
        await UploadAsync(Target, ["a.jpg"]);
        SetFlag(Reference, "b.jpg", "archived");
        SetFlag(Reference, "c.jpg", "favourite");
        _bridge.Clear();
    }

    public Task DisposeAsync()
    {
        Directory.Delete(_root, recursive: true);
        return Task.CompletedTask;
    }

    private ReplicateScreen Screen => _replicate.Screen;
    private ReplicateTargetPlan PlanOfTarget => Screen.Plans[Target];
    private ReplicateTargetResult ResultOfTarget => Screen.Results[Target];

    private async Task PreviewAsync()
    {
        await _replicate.PreviewAsync();
        Assert.True(Screen.Phase == ReplicatePhase.Planned, Screen.Notice);
    }

    private async Task ApplyAsync()
    {
        await _replicate.ReplicateAsync();
        Assert.True(Screen.Phase == ReplicatePhase.Finished, Screen.Notice);
    }

    [Fact]
    public async Task PreviewReplicateAndTheReadBack()
    {
        await PreviewAsync();

        var plan = PlanOfTarget;
        Assert.Equal((2, 1, 3, 1, 1, 0), (plan.Summary.Copy, plan.Summary.AlbumsCreate, plan.Summary.AlbumAdds,
            plan.Summary.Archive, plan.Summary.Favourite, plan.Summary.Trash));
        var album = Assert.Single(plan.AlbumsToCreate);
        Assert.Equal(("Trip", 3), (album.Title, album.Adds));
        Assert.False(plan.AlbumsUnlisted);
        Assert.False(plan.RemovalsUnlisted);
        Assert.Equal(new ReplicatePlanHeld(), plan.Held);
        Assert.Equal((3, true), (Screen.Reads[Reference].Items, Screen.Reads[Reference].Complete));
        Assert.Equal(1, Screen.Reads[Target].Items);

        await ApplyAsync();

        Assert.Equal(["snapshot", "snapshot", "replicate-plan", "replicate-apply", "snapshot", "replicate-plan"],
            _bridge.Commands);
        Assert.Equal((2, 0, 1, 1, 1), (ResultOfTarget.Totals.Copied, ResultOfTarget.Totals.Failed,
            ResultOfTarget.Totals.AlbumsCreated, ResultOfTarget.Totals.Archived, ResultOfTarget.Totals.Favourited));
        Assert.True(ResultOfTarget.Left!.IsEmpty);
        // Nothing the copies added counts against storage.
        Assert.Equal(new ReplicateCharge(2, 2, 0, 0, Complete: true), ResultOfTarget.Charge);
        Assert.Equal(["a.jpg", "b.jpg", "c.jpg"], Names(Target));
        Assert.True(Flag(Target, "b.jpg", "archived"));
        Assert.True(Flag(Target, "c.jpg", "favourite"));
        Assert.False(Flag(Target, "a.jpg", "archived"));
        Assert.Equal(["a.jpg", "b.jpg", "c.jpg"], AlbumNames(Target, "Trip"));
        var uploads = Ledger()["uploads"]!.AsArray().Where(upload => upload!["status"]?.GetValue<string>() == "uploaded"
            && upload["account"]?.GetValue<string>() == Target).ToList();
        Assert.Equal(3, uploads.Count);
        Assert.All(uploads, upload =>
        {
            Assert.False(upload!["use_quota"]!.GetValue<bool>());
            Assert.Equal("original", upload["quality"]!.GetValue<string>());
        });
        Assert.False(_store.HasRunFiles);
        Assert.NotEmpty(_host.Lines);
        foreach (var secret in new[] { "fake-ref", "fake-dst", "Token=", "a.jpg", "Trip", Reference, Target })
            Assert.DoesNotContain(_host.Lines, line => line.Contains(secret));

        // The one file that stays names no account and holds no credential.
        var ledger = File.ReadAllText(_store.LedgerPath(Reference, Target));
        Assert.DoesNotContain("fake-ref", ledger);
        Assert.DoesNotContain("fake-dst", ledger);
        if (!OperatingSystem.IsWindows())
            Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite,
                File.GetUnixFileMode(_store.LedgerPath(Reference, Target)));
    }

    [Fact]
    public async Task ARateLimitedDownloadIsHeldAndRetriedWithHalfTheThreads()
    {
        _replicate = new ReplicateCoordinator(_host, _store, _bridge, () => _now, (wait, _) =>
        {
            _now += wait;
            _whileWaiting?.Invoke();
            return Task.CompletedTask;
        });
        _host.Threads = 4;
        await PreviewAsync();
        Given(("download_error", "429"));
        // Google lets the downloads through again while the app waits.
        _whileWaiting = () => Given();

        await ApplyAsync();

        Assert.Equal([4, 2], _bridge.Applies.Select(apply => apply["threads"]!.GetValue<int>()));
        Assert.Equal(TimeSpan.FromSeconds(60), _now - DateTimeOffset.UnixEpoch);
        Assert.Equal(2, ResultOfTarget.Totals.Copied);
        Assert.True(ResultOfTarget.Left!.IsEmpty);
        Assert.Equal(["a.jpg", "b.jpg", "c.jpg"], AlbumNames(Target, "Trip"));
    }

    /// <summary>One Stop through the real child, by the signal the platform has: the bridge says <c>stopped</c> and
    /// nothing is sent after it.</summary>
    [Fact]
    public async Task AStopEndsTheRealBridgeAndNothingFollowsIt()
    {
        await PreviewAsync();
        // Each file takes eight seconds, so the copy is certainly still going when Stop arrives.
        Given(("delay", 8.0));
        var run = _replicate.ReplicateAsync();
        var asked = new Stopwatch();
        // Stop is pressed from a thread of its own: on a Windows runner the other tests' children can hold every
        // shared thread for longer than the upload takes, and a timer would then press it after the copy had ended.
        var person = new Thread(() =>
        {
            while (_bridge.Applies.Count == 0) Thread.Sleep(25);
            Thread.Sleep(1_500);
            asked.Start();
            _replicate.Stop();
        }) { IsBackground = true };
        person.Start();
        await run;
        person.Join();

        Assert.True(asked.Elapsed < TimeSpan.FromSeconds(10), "the bridge ended on the signal, not after the copy");
        Assert.Equal(ReplicatePhase.Stopped, Screen.Phase);
        Assert.Equal("replicate-apply", _bridge.Commands[^1]);
        Assert.Contains("stopped", _bridge.Events("replicate-apply"));
        Assert.False(_store.HasRunFiles);
    }

    [Fact]
    public async Task AnAlbumGoogleRefusesIsCountedAndTheRunGoesOn()
    {
        await PreviewAsync();
        Given(("album_error", "400 Client Error: Bad Request for url: https://photos.example/albums"));

        await ApplyAsync();

        Assert.Equal((1, 2), (ResultOfTarget.Totals.AlbumsFailed, ResultOfTarget.Totals.Copied));
        Assert.Equal("Trip", Assert.Single(ResultOfTarget.FailedAlbums).Title);
        Assert.Equal(1, ResultOfTarget.Left!.AlbumsCreate);
        Assert.True(Flag(Target, "b.jpg", "archived"));
        Assert.DoesNotContain(_host.Lines, line => line.Contains("Trip"));
    }

    [Fact]
    public async Task ALockedItemOfTheReferenceIsCountedAndNeverCopied()
    {
        SetFlag(Reference, "b.jpg", "locked");

        await PreviewAsync();
        Assert.Equal(1, Screen.Reads[Reference].Locked);
        Assert.Equal(1, PlanOfTarget.Summary.Copy);
        await ApplyAsync();

        Assert.Equal(["a.jpg", "c.jpg"], Names(Target));
    }

    [Fact]
    public async Task AnUnconfirmedRemovalLeavesTheItemAndAConfirmedOneTrashesIt()
    {
        await PreviewAsync();
        await ApplyAsync();
        SetFlag(Reference, "c.jpg", "trash");

        await PreviewAsync();
        Assert.Equal("c.jpg", Assert.Single(PlanOfTarget.Removals.Trash).Name);
        await ApplyAsync();
        Assert.Equal(0, ResultOfTarget.Totals.Trashed);
        Assert.False(Flag(Target, "c.jpg", "trash"));
        Assert.Equal(1, ResultOfTarget.Left!.Trash);

        await PreviewAsync();
        _replicate.ConfirmRemovals(Target, PlanOfTarget);
        await ApplyAsync();
        Assert.Equal(1, ResultOfTarget.Totals.Trashed);
        Assert.True(Flag(Target, "c.jpg", "trash"));
        Assert.False(Flag(Target, "a.jpg", "trash"));
        Assert.Equal([false, false, true], _bridge.Applies.Select(apply => apply["confirm_removals"]!.GetValue<bool>()));
    }

    [Fact]
    public async Task AnAlbumMatchedByTitleIsLeftAloneUntilConfirmed()
    {
        MakeTargetAlbum("Trip");

        await PreviewAsync();
        Assert.Equal("Trip", Assert.Single(PlanOfTarget.AlbumsTitleMatched).Title);
        await ApplyAsync();
        Assert.Equal(1, ResultOfTarget.Totals.TitleFillsUnconfirmed);
        Assert.Equal(["a.jpg"], AlbumNames(Target, "Trip"));

        await PreviewAsync();
        _replicate.ConfirmTitleFills(Target, PlanOfTarget);
        await ApplyAsync();
        Assert.Equal(["a.jpg", "b.jpg", "c.jpg"], AlbumNames(Target, "Trip"));
        Assert.Equal([false, true], _bridge.Applies.Select(apply => apply["allow_title_fills"]!.GetValue<bool>()));
    }

    [Fact]
    public async Task APlanMadeForAnotherTargetIsRefusedAndNothingChanges()
    {
        await UploadAsync(Other, ["z.jpg"]);
        _host.List.Add(new(Other, Other));
        await PreviewAsync();
        // The two plan files swap places: the first apply is for dst with the plan made for oth.
        var first = File.ReadAllBytes(_store.PlanPath(Target));
        File.WriteAllBytes(_store.PlanPath(Target), File.ReadAllBytes(_store.PlanPath(Other)));
        File.WriteAllBytes(_store.PlanPath(Other), first);
        _bridge.Clear();

        await _replicate.ReplicateAsync();

        Assert.Equal(ReplicatePhase.Failed, Screen.Phase);
        Assert.Contains("Preview again", Screen.Notice);
        Assert.Equal(["replicate-apply"], _bridge.Commands);
        Assert.Equal(["a.jpg"], Names(Target));
        Assert.Equal(["z.jpg"], Names(Other));
    }

    /// <summary>The pairing is what keeps a renamed or since-shared album from getting a second one, so it has to
    /// survive the account being removed and added again, without its titles.</summary>
    [Fact]
    public async Task APairingWithItsTitlesStrippedStillFillsARenamedAlbumAndStillHoldsASharedOne()
    {
        await PreviewAsync();
        await ApplyAsync();
        var path = _store.LedgerPath(Reference, Target);
        Assert.Contains("Trip", File.ReadAllText(path));

        Assert.Equal(ReplicateLedgerFate.Kept, _replicate.ForgetAccount(Target));
        var stripped = File.ReadAllText(path);
        Assert.DoesNotContain("Trip", stripped);
        Assert.DoesNotContain("title", stripped);

        // Renamed on the target, and one photo short.
        EditTargetAlbum("Trip", album =>
        {
            album["name"] = "Holiday";
            album["media_keys"]!.AsArray().RemoveAt(0);
        });
        await PreviewAsync();
        Assert.Empty(PlanOfTarget.AlbumsToCreate);
        Assert.Equal(1, Assert.Single(PlanOfTarget.AlbumsPaired).Adds);
        // Without the record the same account gets a second album, so the check above means something.
        File.Delete(path);
        await PreviewAsync();
        Assert.Single(PlanOfTarget.AlbumsToCreate);
        File.WriteAllText(path, stripped);

        // The apply checks the plan against the same stripped record.
        await PreviewAsync();
        await ApplyAsync();
        Assert.Equal(["a.jpg", "b.jpg", "c.jpg"], AlbumNames(Target, "Holiday"));

        // Somebody else's photo in it is how the fake marks a shared album.
        _replicate.ForgetAccount(Target);
        EditAccount(Target, account => account["only"] = new JsonObject
        {
            ["theirs"] = new JsonObject
            {
                ["sha1"] = new string('0', 40), ["name"] = "theirs.jpg", ["size"] = 1, ["time"] = 1, ["data"] = "eA=="
            }
        });
        EditTargetAlbum("Holiday", album => album["only"] = new JsonArray("theirs"));
        await PreviewAsync();
        Assert.Empty(PlanOfTarget.AlbumsToCreate);
        Assert.Single(PlanOfTarget.AlbumsHeldShared);
    }

    private void EditTargetAlbum(string name, Action<JsonObject> change) => EditAccount(Target, account =>
        change(account["albums"]!.AsObject().Select(entry => entry.Value!.AsObject())
            .Single(album => album["name"]!.GetValue<string>() == name)));

    // The fake's scenario and ledger.

    private void Given(params (string Key, JsonNode? Value)[] scenario)
    {
        var values = new JsonObject { ["per_account"] = true, ["page_size"] = 3 };
        foreach (var (key, value) in scenario) values[key] = value;
        File.WriteAllText(Path.Combine(_runtime, "fake_gpmc_scenario.json"), values.ToJsonString());
    }

    private static string Auth(string email) =>
        $"androidId=abc&Email={Uri.EscapeDataString(email)}&lang=en_US&Token=aas_et%2Ffake-{email[..3]}";

    private async Task UploadAsync(string email, string[] names, string? album = null)
    {
        var folder = Directory.CreateDirectory(Path.Combine(_root, "staging")).FullName;
        var items = new JsonArray();
        foreach (var name in names)
        {
            var path = Path.Combine(folder, name);
            File.WriteAllText(path, $"pixels of {name}\n");
            items.Add(new JsonObject { ["id"] = name, ["path"] = path, ["filename"] = name });
        }
        var request = new JsonObject
        {
            ["command"] = "upload", ["auth_data"] = Auth(email), ["quality"] = "original", ["threads"] = 2, ["items"] = items
        };
        if (album is not null) request["album"] = new JsonObject { ["name"] = album, ["split_missing"] = true };
        var failed = new List<string>();
        var code = await _bridge.ExecuteAsync(request, message =>
        {
            if (message["type"]?.GetValue<string>() is "item_failed" or "fatal") failed.Add(message.ToJsonString());
        });
        Assert.True(code == 0 && failed.Count == 0, $"seed upload: {code} {string.Join(' ', failed)}");
    }

    private JsonObject Ledger() =>
        JsonNode.Parse(File.ReadAllText(Path.Combine(_runtime, "fake_gpmc_ledger.json")))!.AsObject();

    private void EditAccount(string email, Action<JsonObject> change)
    {
        var ledger = Ledger();
        change(ledger["accounts"]![email]!.AsObject());
        File.WriteAllText(Path.Combine(_runtime, "fake_gpmc_ledger.json"), ledger.ToJsonString());
    }

    private static JsonObject ItemNamed(JsonObject account, string name) => account["items"]!.AsObject()
        .Select(entry => entry.Value!.AsObject()).Single(item => item["name"]!.GetValue<string>() == name);

    private void SetFlag(string email, string name, string flag) =>
        EditAccount(email, account => ItemNamed(account, name)[flag] = 1);

    private string[] Names(string email) => Ledger()["accounts"]![email]!["items"]!.AsObject()
        .Select(entry => entry.Value!["name"]!.GetValue<string>()).Order().ToArray();

    private bool Flag(string email, string name, string flag) =>
        ItemNamed(Ledger()["accounts"]![email]!.AsObject(), name)[flag] is { } value && value.GetValue<double>() != 0;

    private string[] AlbumNames(string email, string title)
    {
        var account = Ledger()["accounts"]![email]!.AsObject();
        var names = account["media"]!.AsObject().ToDictionary(entry => entry.Value!.GetValue<string>(),
            entry => account["items"]![entry.Key]!["name"]!.GetValue<string>());
        return account["albums"]!.AsObject().Where(album => album.Value!["name"]!.GetValue<string>() == title)
            .SelectMany(album => album.Value!["media_keys"]!.AsArray().Select(key => names[key!.GetValue<string>()]))
            .Distinct().Order().ToArray();
    }

    /// <summary>An album of the target's own, made outside Replicate, holding a.jpg.</summary>
    private void MakeTargetAlbum(string title) => EditAccount(Target, account =>
    {
        var sha1 = account["items"]!.AsObject().Single(entry => entry.Value!["name"]!.GetValue<string>() == "a.jpg").Key;
        if (account["albums"] is not JsonObject albums) account["albums"] = albums = [];
        albums["own-album"] = new JsonObject
        {
            ["name"] = title, ["media_keys"] = new JsonArray(account["media"]![sha1]!.GetValue<string>())
        };
    });

    private static void CopyFolder(string from, string to)
    {
        Directory.CreateDirectory(to);
        foreach (var file in Directory.EnumerateFiles(from)) File.Copy(file, Path.Combine(to, Path.GetFileName(file)));
        foreach (var folder in Directory.EnumerateDirectories(from))
            CopyFolder(folder, Path.Combine(to, Path.GetFileName(folder)));
    }

    /// <summary>The production client, with a record of every request and the kinds of its events.</summary>
    private sealed class RecordingBridge(IBridgeClient inner) : IBridgeClient
    {
        private readonly List<(JsonObject Request, List<string> Events)> _log = [];

        public List<string> Commands { get { lock (_log) return _log.Select(entry => Command(entry.Request)).ToList(); } }
        public List<JsonObject> Applies
        {
            get { lock (_log) return _log.Select(entry => entry.Request).Where(request => Command(request) == "replicate-apply").ToList(); }
        }
        public List<string> Events(string command)
        {
            lock (_log) return _log.Where(entry => Command(entry.Request) == command).SelectMany(entry => entry.Events).ToList();
        }
        public void Clear() { lock (_log) _log.Clear(); }

        private static string Command(JsonObject request) => request["command"]!.GetValue<string>();

        public Task<int> ExecuteAsync(JsonObject request, Action<JsonObject> onEvent, CancellationToken cancellationToken = default)
        {
            var seen = new List<string>();
            lock (_log) _log.Add(((JsonObject)request.DeepClone(), seen));
            return inner.ExecuteAsync(request, message =>
            {
                lock (_log) seen.Add(message["type"]!.GetValue<string>());
                onEvent(message);
            }, cancellationToken);
        }
    }

    private sealed class Host : IReplicateHost
    {
        public List<BackupAccount> List { get; } = [new(Reference, Reference), new(Target, Target)];
        public List<string> Lines { get; } = [];

        public IReadOnlyList<BackupAccount> Accounts => List;
        public bool HasCredential(string account) => true;
        public string? Credential(string account) => Auth(account);
        public bool IsIncluded(string account) => true;
        public string? ReferenceChoice { get; set; }
        public IReadOnlySet<string> SwitchedOff { get; } = new HashSet<string>();
        public void SetSwitchedOff(string account, bool off) { }
        public int Threads { get; set; } = 3;
        public string? BusyWith => null;
        public void Log(string message, bool problem, bool record) => Lines.Add(message);
    }
}
