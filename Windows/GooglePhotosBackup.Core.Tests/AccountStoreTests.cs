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
    public void AllAccountsTakesInAnAddedOneAndAChoiceMakesItWaitForItsTick()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "a"));
        Assert.False(store.ShowsChoice);
        store.Connect(Credential("two@example.com", "b"));
        Assert.True(store.ShowsChoice);
        Assert.Equal(AccountsChoice.All, store.Choice);
        Assert.Equal(2, store.Included.Count);

        // Unticking one switches to choosing, with the others kept.
        store.Include("two@example.com", false);
        store.Connect(Credential("three@example.com", "c"));
        var reopened = Open();
        Assert.Equal(AccountsChoice.Chosen, reopened.Choice);
        Assert.Equal(["one@example.com"], reopened.Included.Select(account => account.Id));

        reopened.Choose(AccountsChoice.All);
        Assert.Equal(3, reopened.Included.Count);
        // Choosing starts with every signed-in account ticked.
        reopened.Choose(AccountsChoice.Chosen);
        Assert.Equal(3, reopened.Included.Count);
    }

    [Fact]
    public void ADamagedListIsReadFromItsCopy()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "a"));
        store.Connect(Credential("two@example.com", "b"));
        store.Include("two@example.com", false);
        File.WriteAllText(Path.Combine(_root, "accounts.json"), "{ not json");

        var reopened = Open();

        Assert.Equal(["one@example.com"], reopened.Included.Select(account => account.Id));
        Assert.Equal(2, reopened.Accounts.Count);
        Assert.Null(reopened.LoadNotice);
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

        Assert.Equal(["one@example.com"], Open().Included.Select(account => account.Id));
    }

    [Fact]
    public void EachIncludedAccountTakesTheFoldersAndOnlyThePrimaryTakesDeviceImports()
    {
        var store = Open();
        store.Connect(Credential("one@example.com", "a"));
        store.Connect(Credential("two@example.com", "b"));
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
        File.Delete(Path.Combine(_root, "account-" + AccountStore.Reference("one@example.com") + ".bin"));

        Assert.Null(store.Credential("one@example.com"));
        // Its imports wait for it rather than going to an account nobody chose for them.
        var turn = Assert.Single(store.Turns(["photos", "staging/phone"], folder => folder.StartsWith("staging/", StringComparison.Ordinal)));
        Assert.Equal("two@example.com", turn.AccountId);
        Assert.Equal(["photos"], turn.Folders);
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

        public static byte[] Seal(byte[] clear) => [.. Mark, .. clear.Select(value => (byte)(value ^ 0x5a))];

        public byte[] Protect(byte[] clear) =>
            FailProtect ? throw new System.Security.Cryptography.CryptographicException("fixture") : Seal(clear);

        public byte[] Unprotect(byte[] sealedBytes) => sealedBytes.AsSpan().StartsWith(Mark)
            ? sealedBytes.Skip(Mark.Length).Select(value => (byte)(value ^ 0x5a)).ToArray()
            : throw new System.Security.Cryptography.CryptographicException("fixture");
    }
}
