using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace GooglePhotosBackup.Core;

/// <summary>Encrypts a credential for the current user. The app's is DPAPI; tests pass their own.</summary>
public interface ICredentialProtector
{
    byte[] Protect(byte[] clear);
    /// <summary>Throws <see cref="CryptographicException"/> for bytes this user cannot open.</summary>
    byte[] Unprotect(byte[] protectedBytes);
}

/// <summary>Which accounts a backup goes to: every signed-in one, an account added later included, or the ticked
/// ones.</summary>
public enum AccountsChoice { All, Chosen }

/// <param name="Id">The address in the one spelling all its aliases share: the key of its credential, of its state
/// file and of its history lines.</param>
/// <param name="Email">As Google spelt it when the account was first added.</param>
/// <param name="Removed">Signed out with Remove. Kept, so signing in again finds its place and its tick, and
/// Activity can still name its runs.</param>
/// <param name="Chosen">Its "Include in backups" tick, read only while the choice is
/// <see cref="AccountsChoice.Chosen"/>.</param>
public sealed record BackupAccount(string Id, string Email, bool Removed = false, bool Chosen = false);

public sealed record AccountConnection(BackupAccount Account, bool IsNew);

/// <summary>One account's part of a folder backup.</summary>
public sealed record AccountTurn(string AccountId, string Email, string Credential, IReadOnlyList<string> Folders);

/// <summary>
/// The Google accounts of this Windows user: <c>accounts.json</c> lists them (addresses, no secrets) and each
/// credential is a protected file of its own. The rules are the Mac's (Sources/PhotosBackupCore/Accounts.swift and
/// AccountsStore.swift). Each account's backup state is a file the coordinator already names after the account, so
/// nothing about it moves here.
/// </summary>
public sealed class AccountStore
{
    private const string IndexFile = "accounts.json";
    private const string IndexCopyFile = "accounts.json.bak";
    /// <summary>The one credential of the app before it had accounts.</summary>
    private const string LegacyFile = "credential.bin";

    private readonly string _root;
    private readonly ICredentialProtector _protector;
    private List<BackupAccount> _accounts = [];

    public AccountStore(string root, ICredentialProtector protector)
    {
        _root = root;
        _protector = protector;
        Load();
    }

    public AccountsChoice Choice { get; private set; }

    /// <summary>Signed-in accounts, in the order they were first added.</summary>
    public IReadOnlyList<BackupAccount> Accounts => _accounts.Where(account => !account.Removed).ToList();

    /// <summary>The first signed-in account. It takes what only one account can: device imports and iCloud.</summary>
    public BackupAccount? Primary => _accounts.FirstOrDefault(account => !account.Removed);

    public IReadOnlyList<BackupAccount> Included => _accounts.Where(Includes).ToList();

    /// <summary>"Back up to" and the ticks matter: several accounts, or one that is left out.</summary>
    public bool ShowsChoice => Accounts.Count > 1 || Included.Count < Accounts.Count;

    /// <summary>What went wrong while loading, for the person to read; never holds a credential.</summary>
    public string? LoadNotice { get; private set; }

    public bool IsIncluded(string id) => _accounts.Any(account => account.Id == id && Includes(account));

    /// <summary>A name for the account that holds no address: state files, credential files and history use it.</summary>
    public static string Reference(string id) => Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(id)));

    /// <summary>The address a history line refers to, signed in or removed.</summary>
    public string? Title(string? reference) => _accounts.FirstOrDefault(account => Reference(account.Id) == reference)?.Email;

    public string? Credential(string id)
    {
        // The second is a sign-in from before accounts that could not be moved yet.
        foreach (var path in new[] { CredentialPath(id), FilePath(LegacyFile) })
            if (Read(path) is { } credential && AccountOf(credential) == id) return credential;
        return null;
    }

    /// <summary>Keeps a credential Google has accepted. The address decides the account: a known one, signed in or
    /// removed, gets the new credential and keeps its place; any other is added after them.</summary>
    public AccountConnection Connect(string credential)
    {
        var email = GoogleSignIn.Email(credential)
            ?? throw new InvalidOperationException("The credential has no valid account address.");
        var id = GoogleSignIn.AccountId(email);
        var accounts = _accounts.ToList();
        var isNew = !accounts.Any(account => account.Id == id);
        var position = SignIn(accounts, id, email);
        WriteCredential(id, credential);
        SaveIndex(Choice, accounts);
        try { DropLegacy(id); }
        // The next start keeps whichever of the two is newer.
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        return new AccountConnection(accounts[position], isNew);
    }

    /// <summary>Signs one account out. The others and every state file are not touched.</summary>
    public void Remove(string id)
    {
        var position = _accounts.FindIndex(account => account.Id == id && !account.Removed);
        if (position < 0) return;
        // First, and fatal if it fails: a sign-in left behind would bring the account back at the next start.
        DropLegacy(id);
        File.Delete(CredentialPath(id));
        var accounts = _accounts.ToList();
        accounts[position] = accounts[position] with { Removed = true };
        SaveIndex(Choice, accounts);
    }

    /// <summary>Choosing accounts starts with every signed-in one ticked, so switching alone changes nothing.</summary>
    public void Choose(AccountsChoice choice)
    {
        if (choice == Choice) return;
        SaveIndex(choice, choice == AccountsChoice.Chosen ? AllTicked() : _accounts);
    }

    /// <summary>One account's "Include in backups". Unticking while backups go to all of them switches to choosing,
    /// with the others kept.</summary>
    public void Include(string id, bool included)
    {
        var position = _accounts.FindIndex(account => account.Id == id && !account.Removed);
        if (position < 0 || (Choice == AccountsChoice.All && included)) return;
        var accounts = Choice == AccountsChoice.All ? AllTicked() : _accounts.ToList();
        accounts[position] = accounts[position] with { Chosen = included };
        SaveIndex(AccountsChoice.Chosen, accounts);
    }

    /// <summary>
    /// Who a folder backup goes to, and with which folders: the chosen folders go to every included account, device
    /// imports to the primary alone, whether or not it is included (the Mac's AccountRunner.plan). An account with
    /// nothing to take, or without a readable credential, has no turn; its imports wait for it.
    /// </summary>
    public IReadOnlyList<AccountTurn> Turns(IReadOnlyList<string> folders, Func<string, bool> isDeviceImport)
    {
        var turns = new List<AccountTurn>();
        var primary = Primary?.Id;
        foreach (var account in Accounts)
        {
            var mine = folders.Where(folder => isDeviceImport(folder) ? account.Id == primary : Includes(account)).ToList();
            if (mine.Count > 0 && Credential(account.Id) is { } credential)
                turns.Add(new AccountTurn(account.Id, account.Email, credential, mine));
        }
        return turns;
    }

    private void Load()
    {
        var index = ReadIndex(IndexFile) ?? ReadIndex(IndexCopyFile);
        _accounts = index?.Accounts.ToList() ?? [];
        // A choice only a newer version knows: the ticked accounts, never more.
        Choice = index is null || index.BackUpTo == "all" ? AccountsChoice.All : AccountsChoice.Chosen;

        // Credentials the list does not show signed in: written just before the list was, or the list is gone.
        var strays = 0;
        if (Directory.Exists(_root))
            foreach (var path in Directory.EnumerateFiles(_root, "account-*.bin").OrderBy(File.GetLastWriteTimeUtc))
            {
                if (Read(path) is not { } credential || GoogleSignIn.Email(credential) is not { } email) continue;
                var id = GoogleSignIn.AccountId(email);
                if (CredentialPath(id) != path || _accounts.Any(account => account.Id == id && !account.Removed)) continue;
                SignIn(_accounts, id, email);
                strays++;
            }
        if (index is null && strays > 0)
        {
            // Nothing says which accounts backups went to (one may have been left out on purpose), so with several
            // none is chosen again for the person.
            Choice = AccountsChoice.Chosen;
            _accounts = _accounts.Select(account => account with { Chosen = strays == 1 }).ToList();
            if (strays > 1)
                LoadNotice = "The list of accounts could not be read and was rebuilt. No account is included in backups "
                    + "until you choose them again in Settings.";
        }
        if (strays > 0) TrySaveIndex();
        if (File.Exists(FilePath(LegacyFile))) MigrateLegacyCredential();
    }

    /// <summary>Files the single-account credential under its account. It is deleted only once the new copy reads
    /// back and the list is written; until then it keeps being used and the move is tried again at the next start.
    /// </summary>
    private void MigrateLegacyCredential()
    {
        var legacyPath = FilePath(LegacyFile);
        if (Read(legacyPath) is not { } credential || GoogleSignIn.Email(credential) is not { } email)
        {
            if (Primary is null) LoadNotice = "The saved Google sign-in could not be read. Sign in again.";
            return;
        }
        var id = GoogleSignIn.AccountId(email);
        SignIn(_accounts, id, email);
        try
        {
            var path = CredentialPath(id);
            // A newer copy is a later sign-in; an older version of the app writes a newer credential.bin.
            if (Read(path) is null || File.GetLastWriteTimeUtc(legacyPath) > File.GetLastWriteTimeUtc(path))
                WriteCredential(id, credential);
            if (Read(path) is null) throw new IOException("The copy does not read back.");
            SaveIndex(Choice, _accounts);
            File.Delete(legacyPath);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or CryptographicException)
        {
            LoadNotice = "The saved sign-in could not be moved to the account list yet. It is tried again at the next start.";
        }
    }

    /// <summary>Makes the address a signed-in account in <paramref name="accounts"/> and returns its position.
    /// A new account is ticked only as the sole one; a known one keeps its tick.</summary>
    private static int SignIn(List<BackupAccount> accounts, string id, string email)
    {
        var position = accounts.FindIndex(account => account.Id == id);
        if (position >= 0)
        {
            accounts[position] = accounts[position] with { Removed = false };
            return position;
        }
        accounts.Add(new BackupAccount(id, email, Chosen: accounts.All(account => account.Removed)));
        return accounts.Count - 1;
    }

    private bool Includes(BackupAccount account) =>
        !account.Removed && (Choice == AccountsChoice.All || account.Chosen);

    private List<BackupAccount> AllTicked() =>
        _accounts.Select(account => account.Removed ? account : account with { Chosen = true }).ToList();

    private static string? AccountOf(string credential) =>
        GoogleSignIn.Email(credential) is { } email ? GoogleSignIn.AccountId(email) : null;

    private void DropLegacy(string id)
    {
        var legacy = FilePath(LegacyFile);
        if (Read(legacy) is { } credential && AccountOf(credential) == id) File.Delete(legacy);
    }

    private string FilePath(string name) => Path.Combine(_root, name);

    private string CredentialPath(string id) => FilePath("account-" + Reference(id) + ".bin");

    private string? Read(string path)
    {
        try
        {
            if (!File.Exists(path)) return null;
            var clear = _protector.Unprotect(File.ReadAllBytes(path));
            try { return Encoding.UTF8.GetString(clear); }
            finally { CryptographicOperations.ZeroMemory(clear); }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or CryptographicException)
        {
            return null;
        }
    }

    private void WriteCredential(string id, string credential)
    {
        var clear = Encoding.UTF8.GetBytes(credential);
        try { Replace(CredentialPath(id), _protector.Protect(clear)); }
        finally { CryptographicOperations.ZeroMemory(clear); }
    }

    private void Replace(string path, byte[] contents)
    {
        Directory.CreateDirectory(_root);
        var temporary = path + ".tmp";
        File.WriteAllBytes(temporary, contents);
        File.Move(temporary, path, overwrite: true);
    }

    /// <summary>The fields only change once the list is on disk, so a failed write leaves them as they were.</summary>
    private void SaveIndex(AccountsChoice choice, List<BackupAccount> accounts)
    {
        var json = JsonSerializer.SerializeToUtf8Bytes(
            new Index(1, choice == AccountsChoice.All ? "all" : "chosen", accounts));
        Replace(FilePath(IndexFile), json);
        try { Replace(FilePath(IndexCopyFile), json); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            // An older copy left behind would bring back an older choice.
            try { File.Delete(FilePath(IndexCopyFile)); }
            catch (Exception inner) when (inner is IOException or UnauthorizedAccessException) { }
        }
        Choice = choice;
        _accounts = accounts;
    }

    private void TrySaveIndex()
    {
        try { SaveIndex(Choice, _accounts); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private Index? ReadIndex(string name)
    {
        var path = FilePath(name);
        try
        {
            if (!File.Exists(path)) return null;
            var index = JsonSerializer.Deserialize<Index>(File.ReadAllBytes(path));
            if (index?.Accounts is null || index.Accounts.Any(account => account?.Id is null || account.Email is null))
                throw new JsonException();
            return index;
        }
        catch (Exception error) when (error is JsonException or IOException or UnauthorizedAccessException)
        {
            // Set aside for inspection rather than overwritten.
            try { File.Move(path, $"{path}.{DateTime.UtcNow:yyyyMMddHHmmssfff}.unreadable"); }
            catch (Exception move) when (move is IOException or UnauthorizedAccessException) { }
            return null;
        }
    }

    private sealed record Index(int Version, string BackUpTo, List<BackupAccount> Accounts);
}
