namespace GooglePhotosBackup.Core;

/// <summary>
/// What an automatic run takes. It is a manual run's turns, except that a folder that is not there is left out
/// instead of stopping the rest: nobody is there to reconnect a drive, and the others still need backing up.
/// </summary>
public sealed record AutomaticPlan(IReadOnlyList<AccountTurn> Turns, int FoldersLeftOut, int AccountsLeftOut)
{
    /// <summary>Whether there is anyone to back up to, whatever the folders hold.</summary>
    public static bool HasAccount(AccountStore accounts, IReadOnlyList<string> folders,
        Func<string, bool> isDeviceImport, IReadOnlyCollection<string> skippedAccounts)
    {
        var primary = accounts.Primary?.Id;
        return accounts.Accounts.Any(account =>
            (accounts.IsIncluded(account.Id) || (account.Id == primary && folders.Any(isDeviceImport)))
            && !skippedAccounts.Contains(AccountStore.Reference(account.Id))
            && accounts.Credential(account.Id) is not null);
    }

    /// <param name="skippedAccounts">Accounts waiting for a sign-in (<see cref="AccountStore.Reference"/>).</param>
    /// <param name="missingFolders">Chosen folders that are not there now.</param>
    public static AutomaticPlan Make(AccountStore accounts, IReadOnlyList<string> folders,
        Func<string, bool> isDeviceImport, IReadOnlyCollection<string> skippedAccounts,
        IReadOnlyCollection<string> missingFolders)
    {
        var there = folders.Where(folder => !missingFolders.Contains(folder)).ToList();
        bool Skipped(string id) => skippedAccounts.Contains(AccountStore.Reference(id));
        var turns = accounts.Turns(there, isDeviceImport).Where(turn => !Skipped(turn.AccountId)).ToList();
        var primary = accounts.Primary?.Id;
        // Signed out counts too: its photos are not going either.
        var left = accounts.Accounts.Count(account =>
            (accounts.IsIncluded(account.Id) || (account.Id == primary && there.Any(isDeviceImport)))
            && (Skipped(account.Id) || accounts.Credential(account.Id) is null));
        return new(turns, folders.Count - there.Count, left);
    }
}
