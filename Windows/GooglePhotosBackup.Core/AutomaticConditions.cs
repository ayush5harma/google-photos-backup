namespace GooglePhotosBackup.Core;

public enum NetworkLink { WiFi, Ethernet, Other }

/// <param name="Metered">Windows marks the connection's cost as fixed or variable.</param>
public sealed record NetworkConditions(bool Online = true, bool Metered = false, bool Roaming = false,
    NetworkLink Link = NetworkLink.WiFi);

/// <param name="BatterySaver">Windows' battery saver, the nearest thing to the Mac's Low Power Mode.</param>
public sealed record PowerConditions(bool OnBattery = false, bool BatterySaver = false);

/// <summary>The "pause when..." settings. The Mac's fourth, Low Data Mode, has no Windows equivalent.</summary>
public sealed record ConditionFlags(bool PauseOnMeteredNetwork, bool PauseOnBattery, bool PauseOnBatterySaver);

public enum WaitReason { Offline, MeteredNetwork, BatterySaver, OnBattery }

public static class ConditionsEvaluator
{
    /// <summary>The one reason uploads hold, in the Mac's order so the reason shown does not flicker between two that
    /// both apply: no network first, then the network the person chose to spare, then power, battery saver (a
    /// deliberate choice) before plain battery.</summary>
    public static WaitReason? Blocking(NetworkConditions network, PowerConditions power, ConditionFlags flags)
    {
        if (!network.Online) return WaitReason.Offline;
        if (flags.PauseOnMeteredNetwork && (network.Metered || network.Roaming)) return WaitReason.MeteredNetwork;
        if (flags.PauseOnBatterySaver && power.BatterySaver) return WaitReason.BatterySaver;
        if (flags.PauseOnBattery && power.OnBattery) return WaitReason.OnBattery;
        return null;
    }

    /// <summary>"Wi-Fi, on power" for the Settings page.</summary>
    public static string Summary(NetworkConditions network, PowerConditions power)
    {
        var link = network.Link switch { NetworkLink.WiFi => "Wi-Fi", NetworkLink.Ethernet => "Ethernet", _ => "Network" };
        if (network.Metered) link += " (metered)";
        if (network.Roaming) link += " (roaming)";
        var parts = new List<string> { network.Online ? link : "Offline", power.OnBattery ? "on battery" : "on power" };
        if (power.BatterySaver) parts.Add("battery saver");
        return string.Join(", ", parts);
    }
}
