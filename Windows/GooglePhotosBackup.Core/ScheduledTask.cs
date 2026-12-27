using System.Globalization;
using System.Xml.Linq;

namespace GooglePhotosBackup.Core;

public enum ScheduledTaskAction { Register, Remove, LeaveAlone }

/// <summary>
/// The Task Scheduler task that starts the app, with <see cref="StartupCommand.BackgroundSwitch"/>, when a timed backup
/// comes due and the app is not running. Registered from XML rather than with <c>schtasks /create /sc</c>: its
/// <c>/tr</c> takes one string of at most 262 characters to be quoted and split, and it cannot say what battery, a
/// missed time or a long-running program should do (the schtasks create and Task Scheduler Schema pages on
/// learn.microsoft.com, read 2026-12-28).
/// </summary>
public static class ScheduledTask
{
    private static readonly XNamespace Ns = "http://schemas.microsoft.com/windows/2004/02/mit/task";

    /// <summary>Under one folder, and named after the user, because task names are one list for the whole PC.
    /// scripts/windows-installer.iss names it again, to remove it.</summary>
    public static string NameFor(string userName) => $@"Photos Backup\Scheduled backup for {userName}";

    /// <param name="executable">The running copy; one that <see cref="CanStart"/> refuses leaves no task, not even one
    /// another copy made.</param>
    public static ScheduledTaskAction ActionFor(AppPreferences preferences, string? executable = null) =>
        preferences.LoadFailed ? ScheduledTaskAction.LeaveAlone
        : preferences.AutomaticBackups && preferences.Schedule.Timed && (executable is null || CanStart(executable))
            ? ScheduledTaskAction.Register
        : ScheduledTaskAction.Remove;

    /// <summary>Task Scheduler replaces environment variables in an action's command (Microsoft's ExecAction
    /// documentation), and neither its schema nor ExpandEnvironmentStrings documents a way to escape a percent sign
    /// (read 2026-12-28). One alone names no variable.</summary>
    public static bool CanStart(string executable) => executable.Count(character => character == '%') < 2;

    /// <param name="slot">The time the app is waiting for (<see cref="BackupSchedule.Slot"/>), which an interval is
    /// counted from.</param>
    /// <returns>Null when there is nothing to register.</returns>
    public static string? Xml(BackupSchedule schedule, DateTimeOffset? slot, DateTimeOffset now, TimeZoneInfo zone,
        string executable, string userSid)
    {
        if (!schedule.Timed || executable.Length == 0 || executable.Contains('"') || !CanStart(executable))
            return null;
        var daily = schedule.Interval is null;
        var start = daily
            ? schedule.NextRun(now, null, null, zone)
            : slot ?? now + schedule.Interval!.Value;
        // Not in the past: Windows may take that for a missed start and open the app again just after Quit.
        while (!daily && start <= now) start += schedule.Interval!.Value;
        var local = TimeZoneInfo.ConvertTime(start, zone).ToString("yyyy-MM-dd'T'HH:mm:ss", CultureInfo.InvariantCulture);

        var trigger = daily
            ? new XElement(Ns + "CalendarTrigger",
                new XElement(Ns + "StartBoundary", local),
                new XElement(Ns + "ScheduleByDay", new XElement(Ns + "DaysInterval", 1)))
            // No Duration: it repeats with no end.
            : new XElement(Ns + "TimeTrigger",
                new XElement(Ns + "StartBoundary", local),
                new XElement(Ns + "Repetition",
                    new XElement(Ns + "Interval", $"PT{(int)schedule.Interval!.Value.TotalHours}H")));

        var task = new XElement(Ns + "Task", new XAttribute("version", "1.2"),
            new XElement(Ns + "RegistrationInfo",
                new XElement(Ns + "Description",
                    "Starts Google Photos Backup next to the clock when a scheduled backup is due.")),
            new XElement(Ns + "Triggers", trigger),
            new XElement(Ns + "Principals",
                new XElement(Ns + "Principal", new XAttribute("id", "Author"),
                    new XElement(Ns + "UserId", userSid),
                    // Only while that user is signed in, so no password is stored.
                    new XElement(Ns + "LogonType", "InteractiveToken"),
                    new XElement(Ns + "RunLevel", "LeastPrivilege"))),
            new XElement(Ns + "Settings",
                new XElement(Ns + "MultipleInstancesPolicy", "IgnoreNew"),
                // The app's own pause settings decide about battery; both of these default to true.
                new XElement(Ns + "DisallowStartIfOnBatteries", false),
                new XElement(Ns + "StopIfGoingOnBatteries", false),
                new XElement(Ns + "StartWhenAvailable", true),
                // The default ends a task after 72 hours, and this one is the app in the notification area.
                new XElement(Ns + "ExecutionTimeLimit", "PT0S"),
                // The default, 7, is below-normal CPU and low I/O priority for as long as the app then runs.
                new XElement(Ns + "Priority", 5)),
            new XElement(Ns + "Actions", new XAttribute("Context", "Author"),
                new XElement(Ns + "Exec",
                    new XElement(Ns + "Command", executable),
                    new XElement(Ns + "Arguments", StartupCommand.BackgroundSwitch))));
        // schtasks reads the file as UTF-16; the caller writes it so.
        return "<?xml version=\"1.0\" encoding=\"UTF-16\"?>\n" + task;
    }

    public static IReadOnlyList<string> CreateArguments(string name, string xmlFile) =>
        ["/create", "/tn", name, "/xml", xmlFile, "/f"];

    public static IReadOnlyList<string> DeleteArguments(string name) => ["/delete", "/tn", name, "/f"];
}
