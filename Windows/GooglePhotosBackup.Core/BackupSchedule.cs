using System.Text.Json.Serialization;

namespace GooglePhotosBackup.Core;

/// <summary>The choices under "When", in the order shown.</summary>
[JsonConverter(typeof(JsonStringEnumConverter<BackupEvery>))]
public enum BackupEvery { ThroughTheDay, ThreeHours, SixHours, TwelveHours, Daily }

/// <summary>
/// When automatic backups may start. The Android app carries the same rule (domain/BackupSchedule.kt, read
/// 2026-12-28), so a change here is a change there.
/// <para>A timed choice keeps one time a run is waited for, the slot. It is set when the choice is made and moved on
/// by each automatic run's start: to that start plus the interval, or to the next time it is T. Once it has passed it
/// stands until a run starts, also after midnight, so a PC that was off or asleep loses nothing, and missed times do
/// not add up. A last start later than now means the clock was set back and counts as none, and a slot still to come
/// is worked out again, so neither holds runs longer than the schedule would.</para>
/// </summary>
/// <param name="MinuteOfDay">Local time, kept while another choice is shown.</param>
public sealed record BackupSchedule(BackupEvery Every = BackupEvery.ThroughTheDay,
    int MinuteOfDay = BackupSchedule.DefaultMinuteOfDay)
{
    public const int DefaultMinuteOfDay = 22 * 60;

    /// <summary>Runs wait for a time of their own; new photos do not start one.</summary>
    public bool Timed => Every != BackupEvery.ThroughTheDay;

    /// <summary>Null but for the intervals.</summary>
    public TimeSpan? Interval => Every switch
    {
        BackupEvery.ThreeHours => TimeSpan.FromHours(3),
        BackupEvery.SixHours => TimeSpan.FromHours(6),
        BackupEvery.TwelveHours => TimeSpan.FromHours(12),
        _ => null
    };

    /// <summary>The time to keep; null through the day, which waits for none.</summary>
    public DateTimeOffset? Slot(DateTimeOffset now, DateTimeOffset? lastRun, DateTimeOffset? aimedAt,
        TimeZoneInfo zone)
    {
        if (!Timed) return null;
        var last = lastRun <= now ? lastRun : null;
        if (aimedAt is { } aimed && aimed <= now && !(last > aimed)) return aimed;
        if (Interval is { } interval) return last is { } start && start + interval > now ? start + interval : now;
        var today = DayTime(now, zone, 0);
        return today > now ? today : DayTime(now, zone, 1);
    }

    public bool IsDue(DateTimeOffset now, DateTimeOffset? lastRun, DateTimeOffset? aimedAt, TimeZoneInfo zone) =>
        !(Slot(now, lastRun, aimedAt, zone) > now);

    /// <summary>The earliest moment, <paramref name="now"/> or later, at which a run is due.</summary>
    public DateTimeOffset NextRun(DateTimeOffset now, DateTimeOffset? lastRun, DateTimeOffset? aimedAt,
        TimeZoneInfo zone) => Slot(now, lastRun, aimedAt, zone) is { } slot && slot > now ? slot : now;

    /// <summary>The time to keep once a run has started at <paramref name="start"/>.</summary>
    public DateTimeOffset? After(DateTimeOffset start, TimeZoneInfo zone) => Slot(start, start, null, zone);

    /// <summary>T on the local day <paramref name="days"/> after <paramref name="now"/>'s. A time the clocks skip
    /// comes out as far past the gap as it was into it, and one they repeat as its first occurrence, as java.time does
    /// for the Android app.</summary>
    private DateTimeOffset DayTime(DateTimeOffset now, TimeZoneInfo zone, int days)
    {
        var local = DateTime.SpecifyKind(
            TimeZoneInfo.ConvertTime(now, zone).Date.AddDays(days).AddMinutes(MinuteOfDay), DateTimeKind.Unspecified);
        var offset = zone.IsInvalidTime(local) ? zone.GetUtcOffset(local.AddDays(-1))
            : zone.IsAmbiguousTime(local) ? zone.GetAmbiguousTimeOffsets(local).Max()
            : zone.GetUtcOffset(local);
        return new DateTimeOffset(local, offset).ToUniversalTime();
    }
}
