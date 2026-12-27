namespace GooglePhotosBackup.Core;

/// <summary><c>settings.json</c>. Here rather than in the app so what a hand-edited file does is tested.</summary>
public sealed class AppPreferences
{
    public List<string> Folders { get; set; } = [];
    public string Quality { get; set; } = "original";
    public bool MirrorFolders { get; set; } = true;
    /// <summary>The parallel uploads Manual uses. Settings before issue #58 saved 2 here without showing it;
    /// that only matters once automatic is turned off.</summary>
    public int Threads { get; set; } = UploadParallelism.Initial;
    /// <summary>Absent from settings saved before issue #58, so those users get automatic.</summary>
    public bool ThreadsAutomatic { get; set; } = true;
    public int BatchSize { get; set; } = BackupOptions.DefaultBatchSize;
    public string? ICloudAccount { get; set; }
    /// <summary>The account Replicate copies from; null is the first one.</summary>
    public string? ReplicateReference { get; set; }
    /// <summary>Accounts whose "Replicate to this account" switch is off.</summary>
    public List<string> ReplicateTargetsOff { get; set; } = [];
    public bool AutomaticBackups { get; set; }
    /// <summary>Only acted on while <see cref="AutomaticBackups"/> is on: without them the app does nothing by
    /// itself.</summary>
    public bool StartAtSignIn { get; set; }
    public bool PauseOnMeteredNetwork { get; set; } = true;
    public bool PauseOnBattery { get; set; }
    public bool PauseOnBatterySaver { get; set; } = true;
    public bool NotifyWhenFinished { get; set; } = true;
    public bool NotifyAboutProblems { get; set; } = true;
    /// <summary>"When" under automatic backups. Absent from older settings, which is through the day.</summary>
    public BackupEvery BackupEvery { get; set; }
    /// <summary>The time for "Once a day at", in minutes after local midnight.</summary>
    public int BackupMinuteOfDay { get; set; } = BackupSchedule.DefaultMinuteOfDay;
    /// <summary>When the last automatic run started, and the time a timed schedule waits for
    /// (<see cref="BackupSchedule.Slot"/>): kept so that a restart neither loses a passed time nor repeats a run.
    /// </summary>
    public DateTimeOffset? LastAutomaticStart { get; set; }
    public DateTimeOffset? NextScheduledRun { get; set; }
    /// <summary>References (never addresses) of the accounts automatic runs leave alone until they are signed in
    /// again, so a restart does not ask Google with the refused sign-in again.</summary>
    public List<string> AccountsNeedingSignIn { get; set; } = [];

    /// <summary>2026-12-27: off, nothing contacts GitHub until Check for Updates is pressed.</summary>
    public bool CheckForUpdatesAutomatically { get; set; } = true;
    /// <summary>The last automatic check, not a press of the button.</summary>
    public DateTimeOffset? LastUpdateCheck { get; set; }
    public bool LastUpdateCheckFailed { get; set; }
    public string? SkippedUpdateVersion { get; set; }
    /// <summary>The newer version the last check found, so the next opening can offer it again.</summary>
    public string? FoundUpdateVersion { get; set; }

    /// <summary>The file exists but could not be read, so what is here is defaults, not what was chosen.</summary>
    [System.Text.Json.Serialization.JsonIgnore]
    public bool LoadFailed { get; set; }

    /// <summary>The person has since changed a setting, so the file now holds what is here.</summary>
    [System.Text.Json.Serialization.JsonIgnore]
    public bool SavedSinceFailedLoad { get; set; }

    /// <summary>Not after a failed load: the file may well have said no.</summary>
    [System.Text.Json.Serialization.JsonIgnore]
    public bool ChecksAutomatically => CheckForUpdatesAutomatically && !LoadFailed;

    [System.Text.Json.Serialization.JsonIgnore]
    public BackupSchedule Schedule => new(BackupEvery, BackupMinuteOfDay);

    [System.Text.Json.Serialization.JsonIgnore]
    public ConditionFlags ConditionFlags => new(PauseOnMeteredNetwork, PauseOnBattery, PauseOnBatterySaver);

    /// <summary>A hand-edited or older settings file cannot start a run the coordinator would refuse.</summary>
    public AppPreferences Normalized()
    {
        Threads = Math.Clamp(Threads, 1, UploadParallelism.MaximumThreads);
        BatchSize = Math.Clamp(BatchSize, BackupOptions.MinimumChosenBatchSize, BackupOptions.MaximumBatchSize);
        ReplicateTargetsOff ??= [];
        AccountsNeedingSignIn ??= [];
        if (!Enum.IsDefined(BackupEvery)) BackupEvery = BackupEvery.ThroughTheDay;
        if (BackupMinuteOfDay is < 0 or >= 24 * 60) BackupMinuteOfDay = BackupSchedule.DefaultMinuteOfDay;
        return this;
    }
}
