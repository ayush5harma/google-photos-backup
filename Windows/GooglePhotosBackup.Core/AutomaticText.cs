namespace GooglePhotosBackup.Core;

/// <summary>A notification. It can show on the lock screen, so it names no account, album or file.</summary>
public sealed record Notice(string Title, string Body);

/// <summary>What finished automatic runs say, the Mac's RunNotification and ProblemThrottle.</summary>
public sealed class AutomaticNotices(TimeProvider time)
{
    private enum Problem { SignIn, Network, Run }

    private static readonly TimeSpan ProblemInterval = TimeSpan.FromHours(1);
    private readonly Dictionary<Problem, DateTimeOffset> _said = [];
    private int _failuresSaid;

    public const string FolderUnavailableMessage =
        "A selected folder is unavailable. Reconnect its drive or remove it before backing up.";
    private bool _folderSaid;

    public const string FolderLeftOutMessage =
        "A selected folder is unavailable, so it was left out. Reconnect its drive or remove it.";

    /// <summary>An automatic run left out a folder that is not there; null once said.</summary>
    public Notice? FolderUnavailable(bool aboutProblems)
    {
        if (!aboutProblems || _folderSaid) return null;
        _folderSaid = true;
        return new Notice("A folder was left out", FolderLeftOutMessage);
    }

    public void FoldersAvailable() => _folderSaid = false;

    public IReadOnlyList<Notice> After(IReadOnlyList<AccountResult> results, bool whenFinished, bool aboutProblems)
    {
        var notices = new List<Notice>();
        if (whenFinished && Finished(results) is { } finished) notices.Add(finished);
        if (!aboutProblems) return notices;
        foreach (var error in results.Select(result => result.Error).OfType<string>().Distinct())
        {
            var (kind, title) = error == BackupCoordinator.SignInNeedsAttention
                ? (Problem.SignIn, "Sign in to keep backing up")
                : error == BackupCoordinator.GoogleUnreachable
                    ? (Problem.Network, "Can't reach Google Photos")
                    : (Problem.Run, "Photos backup stopped");
            var now = time.GetUtcNow();
            if (_said.TryGetValue(kind, out var last) && now - last < ProblemInterval) continue;
            _said[kind] = now;
            // The coordinator's messages are fixed text; see AccountResult.
            notices.Add(new Notice(title, error));
        }
        return notices;
    }

    private Notice? Finished(IReadOnlyList<AccountResult> results)
    {
        // Every account gets the same folders, so the largest count is the number of photos; the sum would be the
        // number of uploads.
        var uploaded = results.Max(result => (int?)result.Summary?.Uploaded) ?? 0;
        var failed = results.Max(result => (int?)result.Summary?.Failed) ?? 0;
        var completed = results.All(result => result.Summary is { Canceled: false });
        if (failed == 0 && completed) _failuresSaid = 0;
        if (uploaded == 0)
        {
            if (failed == 0 || failed == _failuresSaid) return null;
            _failuresSaid = failed;
            return new Notice($"{failed:N0} {(failed == 1 ? "item" : "items")} couldn't be backed up",
                "Open Activity to see why and try again.");
        }
        var title = $"{uploaded:N0} {(uploaded == 1 ? "photo" : "photos")} backed up";
        if (failed > 0) return new Notice(title, $"{failed:N0} couldn't be backed up. Open Activity to try again.");
        return new Notice(title, completed ? "Everything you selected is in Google Photos."
            : "The rest continues with the next backup.");
    }
}

/// <summary>The words for <see cref="AutomaticStatus"/>, on the Settings page and in the tray.</summary>
public static class AutomaticText
{
    public static string Headline(AutomaticStatus status) => status switch
    {
        { Enabled: false } => "Automatic backups are off",
        { UserPaused: true } => "Paused",
        { Waiting: { } reason } => Title(reason),
        { Running: true } => "Backing up",
        { NeedsSignIn: true } => "Sign in again",
        { RetryAt: not null } => "Waiting to try again",
        _ => "Automatic backups are on"
    };

    public static string Detail(AutomaticStatus status) => status switch
    {
        { Enabled: false } => "",
        { UserPaused: true, Running: true, Waiting: { } reason } when reason != WaitReason.Offline =>
            "Automatic backups are paused until you resume them. Resume also goes on despite the network or battery settings.",
        { UserPaused: true } => "Automatic backups are paused until you resume them.",
        { Running: true, Waiting: { } reason } when reason != WaitReason.Offline =>
            Hint(reason) + " Resume or Back Up Now goes on anyway.",
        { Waiting: { } reason } => Hint(reason),
        { Running: true } => "",
        { NeedsSignIn: true } => "Sign in to that account in Settings. It is left out until then.",
        { RetryAt: { } at } => $"The last automatic backup did not finish. Trying again at {at.ToLocalTime():t}.",
        _ => "Chosen folders back up when they change, after your PC wakes and every 30 minutes."
    };

    public static string Title(WaitReason reason) => reason switch
    {
        WaitReason.Offline => "Waiting for a network connection",
        WaitReason.MeteredNetwork => "Paused on a metered network",
        WaitReason.BatterySaver => "Paused for battery saver",
        _ => "Paused on battery power"
    };

    public static string Hint(WaitReason reason) => reason switch
    {
        WaitReason.Offline => "Continues when your PC is back online.",
        WaitReason.MeteredNetwork => "Continues on a regular network.",
        WaitReason.BatterySaver => "Continues when battery saver is off.",
        _ => "Continues when your PC is plugged in."
    };
}
