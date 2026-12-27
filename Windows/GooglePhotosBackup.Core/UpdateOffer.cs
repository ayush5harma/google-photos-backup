namespace GooglePhotosBackup.Core;

// 2026-12-27: the app now also checks when it is opened; these are the decisions that go with that.

/// <summary>When the app may ask GitHub by itself.</summary>
public static class UpdateSchedule
{
    public static readonly TimeSpan Interval = TimeSpan.FromHours(24);
    public static readonly TimeSpan RetryAfterFailure = TimeSpan.FromHours(1);

    /// <param name="restoreOffer">The app has just started and an earlier check found a newer version. "Later" only
    /// hides the offer until the next start, so that start does not wait out the day.</param>
    public static bool IsDue(bool automatic, DateTimeOffset? lastCheck, bool lastCheckFailed, bool restoreOffer,
        DateTimeOffset now)
    {
        if (!automatic) return false;
        // A time in the future means the clock was wrong then or is now; waiting for it could take years.
        if (lastCheck is not { } last || last > now) return true;
        return lastCheckFailed ? now - last >= RetryAfterFailure : restoreOffer || now - last > Interval;
    }
}

/// <summary>Whether a newer version is put in front of the person, and what a check leaves behind.</summary>
public static class UpdateOffer
{
    public static bool IsSkipped(AppVersion latest, string? skipped) =>
        AppVersion.TryParse(skipped, out var version) && !(latest > version);

    public static bool ShouldRestore(string? found, string? skipped, AppVersion current) =>
        AppVersion.TryParse(found, out var version) && version > current && !IsSkipped(version, skipped);

    /// <param name="askedByPerson">A manual check shows a skipped version too.</param>
    public static bool ShowsBanner(AppVersion latest, string? skipped, bool askedByPerson, bool later) =>
        !later && (askedByPerson || !IsSkipped(latest, skipped));

    public static void Record(AppPreferences preferences, UpdateCheckResult result, DateTimeOffset now, bool automatic)
    {
        if (automatic)
        {
            preferences.LastUpdateCheck = now;
            preferences.LastUpdateCheckFailed = result is UpdateCheckFailed;
        }
        if (result is UpdateAvailable available) preferences.FoundUpdateVersion = available.Latest.ToString();
        else if (result is UpToDate) preferences.FoundUpdateVersion = null;
    }
}
