using System.Text.Json.Nodes;
using System.Security.Cryptography;
using System.Text;

namespace GooglePhotosBackup.Core;

public enum ICloudAuthStatus { SignedOut, NeedsTwoFactor, SignedIn }

public sealed record ICloudTrustedPhone(int Id, string Label);

public sealed record ICloudBackupResult(int Uploaded, int Existing, int Failed, int Pending);

/// <summary>BytesPerSecond is what Google is being sent, null until the bridge
/// has measured five seconds of sending; Threads is uploads at once (issue #60).</summary>
public sealed record ICloudBackupProgress(int Completed, int Total, int Uploaded, int Existing, int Failed,
    long BytesSent = 0, double? BytesPerSecond = null, int Threads = 0)
{
    /// <summary>"12.3 MB/s" (decimal megabytes, as Explorer and Finder count them), or null.</summary>
    public string? Speed => BytesPerSecond is { } rate ? FormatSpeed(rate) : null;

    public static string FormatSpeed(double bytesPerSecond) =>
        (bytesPerSecond / 1_000_000).ToString("0.0", System.Globalization.CultureInfo.InvariantCulture) + " MB/s";
}
public sealed record ICloudSourceAsset(string Id, string Filename);
public sealed record ICloudReclaimPreview(string Token, int Count, long Bytes, int ExpiresIn);
public sealed record ICloudReclaimResult(int SoftDeleted, int Retained, int Uncertain);

/// <summary>A sign-in or backup failure whose message is written for the user and safe to show as it is.</summary>
public sealed class ICloudNoticeException(string message) : InvalidOperationException(message);

public sealed class ICloudCoordinator(IBridgeClient bridge, string stateDirectory, string stagingDirectory)
{
    /// <summary>The bridge's range of uploads at once for an iCloud backup.</summary>
    public const int MinThreads = 1, MaxThreads = 32;
    private string? reclaimPreviewAccount;
    private string? reclaimPreviewCredentialHash;
    public event Action<ICloudBackupProgress>? ProgressChanged;
    public IReadOnlyList<ICloudTrustedPhone> TrustedPhones { get; private set; } = [];
    public bool DeviceCodeAvailable { get; private set; }
    public IReadOnlyList<ICloudSourceAsset> ReclaimCandidates { get; private set; } = [];

    public Task<ICloudAuthStatus> StatusAsync(string account, CancellationToken cancellationToken) =>
        AuthenticateAsync("status", account, null, null, cancellationToken);

    public Task<ICloudAuthStatus> SignInAsync(string account, string password, CancellationToken cancellationToken) =>
        AuthenticateAsync("sign-in", account, password, null, cancellationToken);

    public Task<ICloudAuthStatus> VerifyTwoFactorAsync(string account, string password, string code, CancellationToken cancellationToken) =>
        AuthenticateAsync("verify-2fa", account, password, code, cancellationToken);

    public Task<ICloudAuthStatus> VerifyTwoFactorAsync(string account, string password, string code,
        int? phoneId, CancellationToken cancellationToken) =>
        AuthenticateAsync("verify-2fa", account, password, code, cancellationToken, phoneId);

    public Task<ICloudAuthStatus> SendCodeAsync(string account, string password, int phoneId,
        CancellationToken cancellationToken)
    {
        if (phoneId < 0) throw new ArgumentException("Choose a trusted phone.", nameof(phoneId));
        return AuthenticateAsync("send-code", account, password, null, cancellationToken, phoneId);
    }

    private async Task<ICloudAuthStatus> AuthenticateAsync(string command, string account, string? password,
        string? code, CancellationToken cancellationToken, int? phoneId = null)
    {
        if (string.IsNullOrWhiteSpace(account)) throw new ArgumentException("Enter an Apple Account email address.", nameof(account));
        var request = new JsonObject { ["command"] = command, ["account"] = account.Trim(), ["state_dir"] = stateDirectory };
        if (password is not null) request["password"] = password;
        if (code is not null) request["code"] = code;
        if (phoneId is not null) request["phone_id"] = phoneId;
        ICloudAuthStatus? status = null;
        var error = false;
        var libraryUnavailable = false;
        var legacyTwoStep = false;
        var appleRefused = false;
        TrustedPhones = [];
        DeviceCodeAvailable = false;
        var exit = await bridge.ExecuteAsync(request, message =>
        {
            if (Text(message, "type") == "fatal") { error = true; libraryUnavailable = Text(message, "kind") == "icloud_unavailable"; legacyTwoStep = Text(message, "kind") == "unsupported_2sa"; appleRefused = Text(message, "kind") == "apple_refused"; }
            if (Text(message, "type") != "auth") return;
            if (Text(message, "account") is { } returnedAccount &&
                !string.Equals(returnedAccount, account.Trim(), StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("The iCloud session belongs to a different account.");
            status = Text(message, "status") switch
            {
                "signed_in" => ICloudAuthStatus.SignedIn,
                "needs_2fa" => ICloudAuthStatus.NeedsTwoFactor,
                "signed_out" => ICloudAuthStatus.SignedOut,
                _ => throw new InvalidOperationException("iCloud returned an unknown sign-in state.")
            };
            DeviceCodeAvailable = message["device_code_available"] is JsonValue deviceValue &&
                deviceValue.TryGetValue<bool>(out var deviceAvailable) && deviceAvailable;
            if (message["phones"] is JsonArray phones)
                TrustedPhones = phones.OfType<JsonObject>()
                    .Where(phone => phone["id"] is JsonValue id && id.TryGetValue<int>(out _))
                    .Select(phone => new ICloudTrustedPhone(phone["id"]!.GetValue<int>(), Text(phone, "label") ?? ""))
                    .Where(phone => phone.Id >= 0 && phone.Label.Length > 0)
                    .ToArray();
        }, cancellationToken).ConfigureAwait(false);
        if (libraryUnavailable) throw new ICloudNoticeException("iCloud Photos is unavailable or still indexing. Check Photos on iCloud.com and web access, then retry when the library is ready.");
        // 2026-12-23: Apple refuses some sign-in steps and rate-limits repeated ones; neither is a wrong password.
        if (appleRefused) throw new ICloudNoticeException("Apple is refusing sign-in attempts from this app right now. Wait a few minutes, then try again.");
        if (legacyTwoStep) throw new InvalidOperationException("Legacy Apple two-step verification is not supported. Use two-factor authentication or back up a local folder.");
        if (exit != 0 || error || status is null) throw new InvalidOperationException("iCloud sign-in could not be checked. Try again.");
        return status.Value;
    }

    /// <param name="threads">Uploads at once when <paramref name="threadsAutomatic"/> is off: exactly this many.</param>
    /// <param name="threadsAutomatic">The bridge starts at 4 and finds the fastest level itself (issue #60).</param>
    public async Task<ICloudBackupResult> BackupAsync(string account, string googleCredential, CancellationToken cancellationToken,
        bool reclaimAfterBackup = false, int threads = 4, bool threadsAutomatic = true)
    {
        if (string.IsNullOrWhiteSpace(account)) throw new ArgumentException("Connect iCloud first.", nameof(account));
        if (GoogleSignIn.Email(googleCredential) is null) throw new ArgumentException("Connect Google Photos first.", nameof(googleCredential));
        if (threads is < MinThreads or > MaxThreads)
            throw new ArgumentOutOfRangeException(nameof(threads), $"Uploads at once must be between {MinThreads} and {MaxThreads}.");
        var request = new JsonObject
        {
            ["command"] = "backup", ["account"] = account.Trim(), ["state_dir"] = stateDirectory,
            ["staging_dir"] = stagingDirectory, ["auth_data"] = googleCredential,
            ["threads"] = threads, ["threads_automatic"] = threadsAutomatic
        };
        if (reclaimAfterBackup)
        {
            request["reclaim_after_backup"] = true;
            request["confirm_recently_deleted"] = true;
            request["max_items"] = 100;
        }
        ICloudBackupResult? result = null;
        var candidates = new List<ICloudSourceAsset>();
        ReclaimCandidates = [];
        var error = false;
        var libraryUnavailable = false;
        var expired = false;
        var exit = await bridge.ExecuteAsync(request, message =>
        {
            switch (Text(message, "type"))
            {
                case "auth":
                    expired |= Text(message, "status") != "signed_in";
                    break;
                case "fatal":
                    error = true;
                    libraryUnavailable = Text(message, "kind") == "icloud_unavailable";
                    expired |= Text(message, "kind") is "auth_expired" or "session_expired";
                    break;
                case "progress":
                    ProgressChanged?.Invoke(new ICloudBackupProgress(
                        Number(message, "completed"), Number(message, "total"), Number(message, "uploaded"),
                        Number(message, "existing"), Number(message, "failed"), Long(message, "bytes_sent"),
                        Rate(message, "bytes_per_second"), Number(message, "threads")));
                    break;
                case "source_asset":
                    if (Text(message, "id") is { Length: > 0 } id && Text(message, "filename") is { Length: > 0 } filename)
                        candidates.Add(new ICloudSourceAsset(id, filename));
                    break;
                case "done":
                    result = new ICloudBackupResult(Number(message, "uploaded"), Number(message, "existing"),
                        Number(message, "failed"), Number(message, "pending"));
                    break;
            }
        }, cancellationToken).ConfigureAwait(false);
        if (libraryUnavailable) throw new InvalidOperationException("iCloud Photos is unavailable or still indexing. Check Photos on iCloud.com and web access, then retry when the library is ready.");
        if (expired) throw new InvalidOperationException("Your iCloud session expired. Sign in again and resume.");
        if (exit != 0 || error || result is null) throw new InvalidOperationException("iCloud backup stopped. Sign in again if needed, then resume.");
        ReclaimCandidates = candidates.DistinctBy(asset => asset.Id).Take(100).ToArray();
        return result;
    }

    public async Task<ICloudReclaimPreview> PreviewReclaimAsync(string account, string googleCredential,
        IReadOnlyList<ICloudSourceAsset> selected, CancellationToken cancellationToken)
    {
        if (selected.Count is < 1 or > 100) throw new ArgumentException("Select between 1 and 100 confirmed source items.", nameof(selected));
        var request = ReclaimRequest("reclaim-preview", account, googleCredential);
        request["asset_ids"] = new JsonArray(selected.Select(asset => (JsonNode?)JsonValue.Create(asset.Id)).ToArray());
        ICloudReclaimPreview? preview = null;
        var exit = await bridge.ExecuteAsync(request, message =>
        {
            if (Text(message, "type") == "reclaim_preview" && Text(message, "token") is { Length: > 0 } token)
                preview = new ICloudReclaimPreview(token, Number(message, "count"), Long(message, "bytes"), Number(message, "expires_in"));
        }, cancellationToken).ConfigureAwait(false);
        if (exit != 0 || preview is null || preview.Count != selected.Count) throw new InvalidOperationException("Reclaim preview could not be prepared. Nothing was deleted.");
        reclaimPreviewAccount = account.Trim();
        reclaimPreviewCredentialHash = CredentialHash(googleCredential);
        return preview;
    }

    public async Task<ICloudReclaimResult> ReclaimAsync(string account, string googleCredential, string previewToken, CancellationToken cancellationToken)
    {
        if (string.IsNullOrWhiteSpace(previewToken)) throw new ArgumentException("Preview again before reclaiming storage.", nameof(previewToken));
        if (!string.Equals(reclaimPreviewAccount, account.Trim(), StringComparison.OrdinalIgnoreCase) ||
            !CryptographicOperations.FixedTimeEquals(
                Encoding.UTF8.GetBytes(reclaimPreviewCredentialHash ?? string.Empty),
                Encoding.UTF8.GetBytes(CredentialHash(googleCredential))))
            throw new InvalidOperationException("Preview again before reclaiming storage.");
        // A confirmation is one-shot locally as well as in the bridge. Any retry must obtain a fresh preview.
        reclaimPreviewAccount = null;
        reclaimPreviewCredentialHash = null;
        var request = ReclaimRequest("reclaim", account, googleCredential);
        request["preview_token"] = previewToken;
        request["confirm_recently_deleted"] = true;
        ICloudReclaimResult? result = null;
        var exit = await bridge.ExecuteAsync(request, message =>
        {
            if (Text(message, "type") == "reclaim_done") result = new ICloudReclaimResult(Number(message, "soft_deleted"), Number(message, "retained"), Number(message, "uncertain"));
        }, cancellationToken).ConfigureAwait(false);
        if (result is null) throw new InvalidOperationException("Reclaim could not be confirmed. Source media was retained where confirmation was unavailable.");
        return result;
    }

    private JsonObject ReclaimRequest(string command, string account, string credential) => new()
    {
        ["command"] = command, ["account"] = account.Trim(), ["auth_data"] = credential,
        ["state_dir"] = stateDirectory, ["staging_dir"] = stagingDirectory
    };

    private static string? Text(JsonObject item, string key) =>
        item[key] is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;

    private static int Number(JsonObject item, string key) =>
        item[key] is JsonValue value && value.TryGetValue<int>(out var number) && number >= 0 ? number : 0;
    private static long Long(JsonObject item, string key) =>
        item[key] is JsonValue value && value.TryGetValue<long>(out var number) && number >= 0 ? number : 0;
    // Read from the number's JSON text: a JsonValue holding a CLR int or long
    // does not convert to double through TryGetValue, a parsed one does.
    private static double? Rate(JsonObject item, string key) =>
        item[key] is JsonValue value && value.GetValueKind() == System.Text.Json.JsonValueKind.Number &&
        double.TryParse(value.ToJsonString(), System.Globalization.NumberStyles.Float,
            System.Globalization.CultureInfo.InvariantCulture, out var rate) && rate >= 0 && double.IsFinite(rate)
            ? rate : null;

    private static string CredentialHash(string credential) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(credential)));
}
