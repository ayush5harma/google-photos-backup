using System.Text;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

public sealed class AccountStoreTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "photos-accounts-" + Guid.NewGuid().ToString("N"));
    private readonly FakeProtector _protector = new();

    public void Dispose()
    {
        if (Directory.Exists(_root)) Directory.Delete(_root, recursive: true);
    }

    [Fact]
    public void AccountsAreKeyedByAddressAndKeptAcrossLaunchesWithEveryCredentialProtected()
    {
        var store = Open();
        Assert.Empty(store.Accounts);
        Assert.True(store.Connect(Credential("Person.One@gmail.com", "secret-one")).IsNew);
        Assert.True(store.Connect(Credential("two@example.com", "secret-two")).IsNew);
        // The same account under another spelling gets the new credential, not a second entry.
        Assert.False(store.Connect(Credential("personone@googlemail.com", "secret-one-again")).IsNew);

        var reopened = Open();
        Assert.Equal(["personone@gmail.com", "two@example.com"], reopened.Accounts.Select(account => account.Id));
        Assert.Equal("Person.One@gmail.com", reopened.Primary!.Email);
        Assert.Equal(Credential("personone@googlemail.com", "secret-one-again"), reopened.Credential("personone@gmail.com"));
        Assert.Equal(Credential("two@example.com", "secret-two"), reopened.Credential("two@example.com"));
        AssertNoFileContains("secret-");
    }

    [Fact]
    public async Task UpgradeKeepsTheSingleAccountAndUploadsNothingAgain()
    {
        var photos = Directory.CreateDirectory(Path.Combine(_root, "photos")).FullName;
        File.WriteAllText(Path.Combine(photos, "a.jpg"), "a");
        var state = Path.Combine(_root, "State");
        var credential = Credential("person@example.com", "secret-legacy");
        var uploads = 0;
        var bridge = new ScriptedBridge((request, emit) =>
        {
            if (ScriptedBridge.Command(request) == "upload") uploads++;
            ScriptedBridge.Succeed(request, emit);
            return 0;
        });
        var options = new BackupOptions([photos], MirrorFolders: false);
        // What the single-account app left behind: one protected credential.bin and the account's state file.
        await new BackupCoordinator(bridge, state).RunAsync(options, credential, CancellationToken.None);
        WriteLegacy(credential);
        // The name released versions gave it, spelled out: under another one a whole library uploads again.
        Assert.True(File.Exists(Path.Combine(state,
            "state-542d240129883c019e106e3b1b2d3f3cb3537c43c425364de8e951d5a3083345.json")));

        var store = Open();

        Assert.Equal("person@example.com", Assert.Single(store.Accounts).Id);
        Assert.True(store.IsIncluded("person@example.com"));
        Assert.Equal(credential, store.Credential("person@example.com"));
        Assert.False(File.Exists(Path.Combine(_root, "credential.bin")));
        AssertNoFileContains("secret-legacy");
        var again = await new BackupCoordinator(bridge, state)
            .RunAsync(options, store.Credential("person@example.com")!, CancellationToken.None);
        Assert.Equal(0, again.Uploaded);
        Assert.Equal(1, uploads);
        Assert.Equal("person@example.com", Assert.Single(Open().Accounts).Id);
    }

    [Fact]
    public void ALegacyCredentialThatCannotBeReadIsLeftWhereItIs()
    {
        Directory.CreateDirectory(_root);
        var legacy = Path.Combine(_root, "credential.bin");
        File.WriteAllBytes(legacy, Encoding.UTF8.GetBytes("protected for another user"));

        var store = Open();

        Assert.Empty(store.Accounts);
        Assert.NotNull(store.LoadNotice);
        Assert.True(File.Exists(legacy));
    }

    [Fact]
    public void ALegacyCredentialStaysUntilItsCopyCanBeWritten()
    {
        WriteLegacy(Credential("person@example.com", "secret-legacy"));
        _protector.FailProtect = true;

        var store = Open();

        Assert.True(File.Exists(Path.Combine(_root, "credential.bin")));
        Assert.NotNull(store.LoadNotice);
        // Still signed in for this launch, and filed at the next one.
        Assert.Equal(Credential("person@example.com", "secret-legacy"), store.Credential(Assert.Single(store.Accounts).Id));
        _protector.FailProtect = false;
        Assert.Single(Open().Accounts);
        Assert.False(File.Exists(Path.Combine(_root, "credential.bin")));
    }

    [Fact]
    public void RemoveDeletesOnlyThatSignInAndSigningInAgainKeepsItsPlaceAndTick()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "secret-one"));
        store.Connect(Credential("two@example.com", "secret-two"));
        store.Include("two@example.com", true);
        store.Include("one@example.com", false);

        store.Remove("one@example.com");

        var reopened = Open();
        Assert.Equal("two@example.com", Assert.Single(reopened.Accounts).Id);
        Assert.Null(reopened.Credential("one@example.com"));
        Assert.NotNull(reopened.Credential("two@example.com"));
        // Activity can still name the runs it made.
        Assert.Equal("one@example.com", reopened.Title(AccountStore.Reference("one@example.com")));
        Assert.False(reopened.Connect(Credential("one@example.com", "secret-one")).IsNew);
        Assert.Equal(["one@example.com", "two@example.com"], reopened.Accounts.Select(account => account.Id));
        Assert.False(reopened.IsIncluded("one@example.com"));
    }

    [Fact]
    public void AnAccountThatJoinsOthersIsNotSentTheLibraryUntilItIsTicked()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "a"));
        Assert.Equal(AccountsChoice.All, store.Choice);
        Assert.True(store.IsIncluded("one@example.com"));
        Assert.False(store.ShowsChoice);

        store.Connect(Credential("two@example.com", "b"));

        var reopened = Open();
        Assert.Equal(AccountsChoice.Chosen, reopened.Choice);
        Assert.Equal(["one@example.com"], reopened.Included.Select(account => account.Id));
        Assert.True(reopened.ShowsChoice);
        Assert.Equal(["one@example.com"], reopened.Turns(["photos"], _ => false).Select(turn => turn.AccountId));

        // Signing in again to either changes nothing about who is sent what.
        reopened.Connect(Credential("two@example.com", "b2"));
        reopened.Connect(Credential("one@example.com", "a2"));
        Assert.Equal(["one@example.com"], reopened.Included.Select(account => account.Id));

        // "All accounts" is the person's word for the ones there are now; the next one added still waits.
        reopened.Choose(AccountsChoice.All);
        Assert.Equal(2, reopened.Included.Count);
        // "Sign in again" that picks another address is an account joining, not a new sign-in for the old one.
        reopened.Connect(Credential("three@example.com", "c"));
        Assert.Equal(["one@example.com", "two@example.com"], reopened.Included.Select(account => account.Id));
        Assert.Equal(AccountsChoice.Chosen, reopened.Choice);
    }

    [Fact]
    public void ARemovedAccountComesBackAsItWasWhenItWasRemoved()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "a"));
        store.Connect(Credential("two@example.com", "b"));
        store.Choose(AccountsChoice.All);
        // Two was being sent everything when it was removed; three never was.
        store.Remove("two@example.com");
        store.Connect(Credential("three@example.com", "c"));
        store.Remove("three@example.com");
        store.Choose(AccountsChoice.All);

        store.Connect(Credential("two@example.com", "b"));
        Assert.True(store.IsIncluded("two@example.com"));
        store.Connect(Credential("three@example.com", "c"));
        Assert.False(store.IsIncluded("three@example.com"));
        Assert.True(store.IsIncluded("one@example.com"));
        Assert.True(store.IsIncluded("two@example.com"));
    }

    [Fact]
    public void TheOnlySignedInAccountIsIncludedAfterTheOthersWereRemoved()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "a"));
        store.Remove("one@example.com");

        store.Connect(Credential("two@example.com", "b"));

        Assert.Equal(["two@example.com"], store.Included.Select(account => account.Id));
    }

    [Fact]
    public void ADamagedListIsReadFromItsCopy()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "a"));
        store.Connect(Credential("two@example.com", "b"));
        File.WriteAllText(Path.Combine(_root, "accounts.json"), "{ not json");

        var reopened = Open();

        Assert.Equal(["one@example.com"], reopened.Included.Select(account => account.Id));
        Assert.Equal(2, reopened.Accounts.Count);
        Assert.Null(reopened.LoadNotice);
        // The list is written again, so losing the copy next costs nothing.
        File.Delete(Path.Combine(_root, "accounts.json.bak"));
        Assert.Equal(["one@example.com"], Open().Included.Select(account => account.Id));
        Assert.Equal(2, Open().Accounts.Count);
    }

    [Fact]
    public void ALostListIsRebuiltFromTheCredentialsWithNobodyChosenWhenThereAreSeveral()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "a"));
        store.Connect(Credential("two@example.com", "b"));
        File.Delete(Path.Combine(_root, "accounts.json"));
        File.Delete(Path.Combine(_root, "accounts.json.bak"));

        var reopened = Open();

        // Nothing says which accounts backups went to, so none is guessed.
        Assert.Equal(2, reopened.Accounts.Count);
        Assert.Empty(reopened.Included);
        Assert.NotNull(reopened.LoadNotice);
    }

    [Fact]
    public void ALostListWithOneCredentialKeepsThatAccountInBackups()
    {
        Open().Connect(Credential("one@example.com", "a"));
        File.WriteAllText(Path.Combine(_root, "accounts.json"), "[]");
        File.Delete(Path.Combine(_root, "accounts.json.bak"));

        var reopened = Open();
        Assert.Equal(["one@example.com"], reopened.Included.Select(account => account.Id));
        Assert.Equal(AccountsChoice.All, reopened.Choice);
    }

    [Fact]
    public void EachIncludedAccountTakesTheFoldersAndOnlyThePrimaryTakesDeviceImports()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "a"));
        store.Connect(Credential("two@example.com", "b"));
        store.Include("two@example.com", true);
        string[] folders = ["photos", "staging/phone"];
        bool Imported(string folder) => folder.StartsWith("staging/", StringComparison.Ordinal);

        var both = store.Turns(folders, Imported);
        Assert.Equal(["one@example.com", "two@example.com"], both.Select(turn => turn.AccountId));
        Assert.Equal(folders, both[0].Folders);
        Assert.Equal(["photos"], both[1].Folders);
        Assert.Equal(Credential("two@example.com", "b"), both[1].Credential);

        // Left out of backups, the primary still takes what was imported, and only that.
        store.Include("one@example.com", false);
        var turns = store.Turns(folders, Imported);
        Assert.Equal(["staging/phone"], turns[0].Folders);
        Assert.Equal(["photos"], turns[1].Folders);

        Assert.Equal(["two@example.com"], store.Turns(["photos"], Imported).Select(turn => turn.AccountId));
        store.Include("two@example.com", false);
        Assert.Empty(store.Turns(["photos"], Imported));
    }

    [Fact]
    public void AnAccountWithoutAReadableCredentialIsNotBackedUpTo()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "a"));
        store.Connect(Credential("two@example.com", "b"));
        store.Include("two@example.com", true);
        File.Delete(AccountFile("one@example.com"));

        Assert.Null(store.Credential("one@example.com"));
        // Its imports wait for it rather than going to an account nobody chose for them.
        var turn = Assert.Single(store.Turns(["photos", "staging/phone"], folder => folder.StartsWith("staging/", StringComparison.Ordinal)));
        Assert.Equal("two@example.com", turn.AccountId);
        Assert.Equal(["photos"], turn.Folders);
    }

    [Fact]
    public void TheCopyOfAnOldSignInMustReadBackBeforeTheOldOneIsDeleted()
    {
        WriteLegacy(Credential("person@example.com", "secret-legacy"));
        _protector.SpoilProtect = true;

        var store = Open();

        Assert.True(File.Exists(LegacyPath));
        Assert.NotNull(store.LoadNotice);
        Assert.Equal(Credential("person@example.com", "secret-legacy"), store.Credential("person@example.com"));
        _protector.SpoilProtect = false;
        Assert.Equal(Credential("person@example.com", "secret-legacy"), Open().Credential("person@example.com"));
        Assert.False(File.Exists(LegacyPath));
    }

    [Theory]
    [InlineData(-1, "secret-copy")]
    [InlineData(1, "secret-old-app")]
    public void TheNewerOfTheTwoSignInsIsKept(int legacyMinutesLater, string kept)
    {
        Open().Connect(Credential("person@example.com", "secret-copy"));
        WriteLegacy(Credential("person@example.com", "secret-old-app"));
        var written = File.GetLastWriteTimeUtc(AccountFile("person@example.com"));
        File.SetLastWriteTimeUtc(LegacyPath, written.AddMinutes(legacyMinutesLater));

        var reopened = Open();

        Assert.Equal(Credential("person@example.com", kept), reopened.Credential("person@example.com"));
        Assert.False(File.Exists(LegacyPath));
    }

    [Fact]
    public void AMoveCutOffAfterTheCopyFinishesAtTheNextStart()
    {
        var credential = Credential("person@example.com", "secret-legacy");
        WriteLegacy(credential);
        WriteAccountFile("person@example.com", credential);

        var store = Open();

        Assert.Equal("person@example.com", Assert.Single(store.Accounts).Id);
        Assert.Equal(AccountsChoice.All, store.Choice);
        Assert.True(store.IsIncluded("person@example.com"));
        Assert.Equal(credential, store.Credential("person@example.com"));
        Assert.False(File.Exists(LegacyPath));
    }

    [Fact]
    public void AMoveCutOffAfterTheListFinishesAtTheNextStart()
    {
        var credential = Credential("person@example.com", "secret-legacy");
        Open().Connect(credential);
        WriteLegacy(credential);

        var store = Open();

        Assert.Equal("person@example.com", Assert.Single(store.Accounts).Id);
        Assert.Equal(credential, store.Credential("person@example.com"));
        Assert.False(File.Exists(LegacyPath));
    }

    [Fact]
    public void ASingleAccountWhoseListWasNeverWrittenStaysOnAllAccounts()
    {
        WriteAccountFile("one@example.com", Credential("one@example.com", "a"));

        var store = Open();

        Assert.Equal(AccountsChoice.All, store.Choice);
        Assert.True(store.IsIncluded("one@example.com"));
    }

    [Fact]
    public void AnAccountWrittenJustBeforeItsListJoinsNotIncluded()
    {
        Open().Connect(Credential("one@example.com", "a"));
        WriteAccountFile("two@example.com", Credential("two@example.com", "b"));

        var store = Open();

        Assert.Equal(2, store.Accounts.Count);
        Assert.Equal(["one@example.com"], store.Included.Select(account => account.Id));
        Assert.Contains("two@example.com", store.LoadNotice);
        Assert.Equal(["one@example.com"], Open().Included.Select(account => account.Id));
    }

    [Fact]
    public void AnotherSignInLeftByAnOlderVersionJoinsNotIncluded()
    {
        // Upgraded, then an older version signed in to a second address, then upgraded again.
        Open().Connect(Credential("one@example.com", "a"));
        WriteLegacy(Credential("two@example.com", "b"));

        var store = Open();

        Assert.Equal(["one@example.com", "two@example.com"], store.Accounts.Select(account => account.Id));
        Assert.Equal(["one@example.com"], store.Included.Select(account => account.Id));
        Assert.Contains("two@example.com", store.LoadNotice);
        Assert.False(File.Exists(LegacyPath));
    }

    [Fact]
    public void RemovingAnAccountNeverLeavesItsOldSignInBehind()
    {
        WriteLegacy(Credential("person@example.com", "secret-legacy"));
        _protector.FailProtect = true;
        var store = Open();

        store.Remove("person@example.com");

        Assert.False(File.Exists(LegacyPath));
        _protector.FailProtect = false;
        Assert.Empty(Open().Accounts);
    }

    [Fact]
    public void SigningInAgainNeverLeavesTheOldSignInBehind()
    {
        WriteLegacy(Credential("person@example.com", "secret-legacy"));
        _protector.FailProtect = true;
        var store = Open();
        _protector.FailProtect = false;

        store.Connect(Credential("person@example.com", "secret-new"));

        Assert.False(File.Exists(LegacyPath));
        Assert.Equal(Credential("person@example.com", "secret-new"), store.Credential("person@example.com"));
    }

    [Fact]
    public void OneAccountsSignInIsNeverHandedOutForAnother()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "a"));
        store.Connect(Credential("two@example.com", "b"));

        File.Copy(AccountFile("two@example.com"), AccountFile("one@example.com"), overwrite: true);
        Assert.Null(store.Credential("one@example.com"));

        File.Delete(AccountFile("one@example.com"));
        WriteLegacy(Credential("two@example.com", "b"));
        Assert.Null(store.Credential("one@example.com"));
    }

    [Fact]
    public void WaitingImportsGoWithTheirAccountInWhicheverOrderItIsReplaced()
    {
        var store = Open();
        var dropped = 0;
        void Step(Action change)
        {
            var before = store.Primary?.Id;
            change();
            if (AccountStore.DropsWaitingImports(before, store.Primary?.Id)) dropped++;
        }

        // Added first, then the old one removed.
        Step(() => store.Connect(Credential("one@example.com", "a")));
        Step(() => store.Connect(Credential("two@example.com", "b")));
        Assert.Equal(0, dropped);
        Assert.Equal("two@example.com", store.PrimaryWithout("one@example.com")!.Id);
        Assert.Equal("one@example.com", store.PrimaryWithout("two@example.com")!.Id);
        Step(() => store.Remove("one@example.com"));
        Assert.Equal(1, dropped);

        // Removed first, then the new one added.
        Assert.Null(store.PrimaryWithout("two@example.com"));
        Step(() => store.Remove("two@example.com"));
        Step(() => store.Connect(Credential("three@example.com", "c")));
        Assert.Equal(2, dropped);

        // An earlier account coming back takes its place again.
        Step(() => store.Connect(Credential("one@example.com", "a")));
        Assert.Equal(3, dropped);
    }

    [Fact]
    public void ATurnNeverPrintsItsCredential()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "secret-one"));

        var turn = Assert.Single(store.Turns(["photos"], _ => false));

        Assert.DoesNotContain("secret-one", $"{turn}", StringComparison.Ordinal);
    }

    private string LegacyPath => Path.Combine(_root, "credential.bin");

    private string AccountFile(string id) => Path.Combine(_root, "account-" + AccountStore.Reference(id) + ".bin");

    private void WriteAccountFile(string id, string credential)
    {
        Directory.CreateDirectory(_root);
        File.WriteAllBytes(AccountFile(id), FakeProtector.Seal(Encoding.UTF8.GetBytes(credential)));
    }

    private AccountStore Open() => new(_root, _protector);

    private void WriteLegacy(string credential)
    {
        Directory.CreateDirectory(_root);
        File.WriteAllBytes(Path.Combine(_root, "credential.bin"), FakeProtector.Seal(Encoding.UTF8.GetBytes(credential)));
    }

    private void AssertNoFileContains(string secret)
    {
        foreach (var file in Directory.GetFiles(_root, "*", SearchOption.AllDirectories))
            Assert.DoesNotContain(secret, Encoding.Latin1.GetString(File.ReadAllBytes(file)), StringComparison.Ordinal);
    }

    private static string Credential(string email, string token) =>
        $"Email={Uri.EscapeDataString(email)}&Token={token}&androidId=1234567890abcdef";

    /// <summary>Stands in for DPAPI: reversible, marked, and never the clear bytes.</summary>
    private sealed class FakeProtector : ICredentialProtector
    {
        private static readonly byte[] Mark = [0x7f, (byte)'S'];
        public bool FailProtect { get; set; }
        /// <summary>A write that cannot be read back.</summary>
        public bool SpoilProtect { get; set; }

        public static byte[] Seal(byte[] clear) => [.. Mark, .. clear.Select(value => (byte)(value ^ 0x5a))];

        public byte[] Protect(byte[] clear) =>
            FailProtect ? throw new System.Security.Cryptography.CryptographicException("fixture")
            : SpoilProtect ? [0] : Seal(clear);

        public byte[] Unprotect(byte[] sealedBytes) => sealedBytes.AsSpan().StartsWith(Mark)
            ? sealedBytes.Skip(Mark.Length).Select(value => (byte)(value ^ 0x5a)).ToArray()
            : throw new System.Security.Cryptography.CryptographicException("fixture");
    }
}
