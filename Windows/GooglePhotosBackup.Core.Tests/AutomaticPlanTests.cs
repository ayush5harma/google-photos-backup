using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>What an automatic run takes when folders are not there or accounts cannot take their turn.</summary>
public sealed class AutomaticPlanTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("plan-").FullName;

    public void Dispose() => Directory.Delete(_root, recursive: true);

    private string Folder(params string[] parts) => Directory.CreateDirectory(Path.Combine([_root, .. parts])).FullName;

    private AccountStore Accounts(params string[] emails)
    {
        var accounts = new AccountStore(Path.Combine(_root, "accounts"), new PlainProtector());
        foreach (var email in emails)
            accounts.Include(accounts.Connect($"Email={Uri.EscapeDataString(email)}&Token=fixture").Account.Id, true);
        return accounts;
    }

    [Fact]
    public void AMissingFolderIsLeftOutAndTheRestAreBackedUp()
    {
        var photos = Folder("photos");
        var unplugged = Path.Combine(_root, "unplugged");

        var plan = AutomaticPlan.Make(Accounts("one@example.com"), [photos, unplugged], _ => false, [], [unplugged]);

        Assert.Equal([photos], Assert.Single(plan.Turns).Folders);
        Assert.Equal((1, 0), (plan.FoldersLeftOut, plan.AccountsLeftOut));
    }

    [Fact]
    public void WithEveryFolderMissingThereIsNothingToRun()
    {
        var unplugged = Path.Combine(_root, "unplugged");

        var plan = AutomaticPlan.Make(Accounts("one@example.com"), [unplugged], _ => false, [], [unplugged]);

        Assert.Empty(plan.Turns);
        Assert.Equal(1, plan.FoldersLeftOut);
    }

    [Fact]
    public void AnAccountWaitingForItsSignInIsLeftOutAndCounted()
    {
        var accounts = Accounts("one@example.com", "two@example.com");
        var second = accounts.Accounts[1].Id;

        var plan = AutomaticPlan.Make(accounts, [Folder("photos")], _ => false,
            [AccountStore.Reference(second)], []);

        Assert.Equal(accounts.Primary!.Id, Assert.Single(plan.Turns).AccountId);
        Assert.Equal(1, plan.AccountsLeftOut);
    }

    /// <summary>An account that was never included is not missing from anything.</summary>
    [Fact]
    public void AnAccountThatIsNotIncludedIsNotCountedAsLeftOut()
    {
        var accounts = Accounts("one@example.com");
        var added = accounts.Connect("Email=two%40example.com&Token=fixture").Account;

        var plan = AutomaticPlan.Make(accounts, [Folder("photos")], _ => false, [AccountStore.Reference(added.Id)], []);

        Assert.Single(plan.Turns);
        Assert.Equal(0, plan.AccountsLeftOut);
    }

    [Theory]
    [InlineData(false, false, true)]
    // Waiting for its sign-in.
    [InlineData(true, false, false)]
    // Not included in backups.
    [InlineData(false, true, false)]
    public void WhetherAnyAccountCouldTakeARunDoesNotDependOnTheFolders(bool skipped, bool leftOut, bool expected)
    {
        var accounts = Accounts("one@example.com");
        var id = accounts.Primary!.Id;
        if (leftOut) accounts.Include(id, false);

        Assert.Equal(expected, AutomaticPlan.HasAccount(accounts, [], _ => false,
            skipped ? [AccountStore.Reference(id)] : []));
    }

    /// <summary>Device imports go to the primary account whether or not it is included.</summary>
    [Fact]
    public void ADeviceImportNeedsOnlyThePrimaryAccount()
    {
        var accounts = Accounts("one@example.com");
        accounts.Include(accounts.Primary!.Id, false);

        Assert.True(AutomaticPlan.HasAccount(accounts, ["import"], _ => true, []));
    }

    private sealed class PlainProtector : ICredentialProtector
    {
        public byte[] Protect(byte[] clear) => clear.ToArray();
        public byte[] Unprotect(byte[] protectedBytes) => protectedBytes.ToArray();
    }
}
