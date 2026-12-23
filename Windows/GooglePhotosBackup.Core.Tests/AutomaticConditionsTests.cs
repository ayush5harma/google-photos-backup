using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>The Mac's ConditionsEvaluator, as far as Windows can tell.</summary>
public sealed class AutomaticConditionsTests
{
    private static readonly ConditionFlags All = new(PauseOnMeteredNetwork: true, PauseOnBattery: true, PauseOnBatterySaver: true);
    private static readonly ConditionFlags None = new(false, false, false);

    [Fact]
    public void NothingHoldsOnAnUnmeteredNetworkOnMainsPower()
    {
        Assert.Null(ConditionsEvaluator.Blocking(new NetworkConditions(), new PowerConditions(), All));
    }

    /// <summary>One reason at a time, in the Mac's order, so it does not flicker between two that both apply.</summary>
    [Theory]
    [InlineData(false, true, true, true, WaitReason.Offline)]
    [InlineData(true, true, true, true, WaitReason.MeteredNetwork)]
    [InlineData(true, false, true, true, WaitReason.BatterySaver)]
    [InlineData(true, false, false, true, WaitReason.OnBattery)]
    public void TheFirstReasonWins(bool online, bool metered, bool saver, bool battery, WaitReason expected)
    {
        Assert.Equal(expected, ConditionsEvaluator.Blocking(new NetworkConditions(online, metered),
            new PowerConditions(battery, saver), All));
    }

    [Fact]
    public void RoamingCountsAsAMeteredNetwork()
    {
        var roaming = new NetworkConditions(Online: true, Metered: false, Roaming: true);

        Assert.Equal(WaitReason.MeteredNetwork, ConditionsEvaluator.Blocking(roaming, new PowerConditions(), All));
        Assert.Null(ConditionsEvaluator.Blocking(roaming, new PowerConditions(), None));
    }

    [Fact]
    public void EachSettingSwitchesItsOwnReasonOffAndNoNetworkAlwaysHolds()
    {
        var metered = new NetworkConditions(Metered: true);
        var battery = new PowerConditions(OnBattery: true, BatterySaver: true);

        Assert.Null(ConditionsEvaluator.Blocking(metered, battery, None));
        Assert.Equal(WaitReason.Offline, ConditionsEvaluator.Blocking(new NetworkConditions(Online: false), battery, None));
    }

    [Fact]
    public void TheDefaultsAreTheMacs()
    {
        Assert.Equal(new ConditionFlags(PauseOnMeteredNetwork: true, PauseOnBattery: false, PauseOnBatterySaver: true),
            new AppPreferences().ConditionFlags);
    }

    [Theory]
    [InlineData(true, NetworkLink.WiFi, false, false, false, "Wi-Fi, on power")]
    [InlineData(true, NetworkLink.Ethernet, true, true, false, "Ethernet (metered), on battery")]
    [InlineData(true, NetworkLink.Other, false, false, true, "Network, on power, battery saver")]
    [InlineData(false, NetworkLink.Other, false, true, false, "Offline, on battery")]
    public void TheConditionsReadAsTheyDoOnTheMac(bool online, NetworkLink link, bool metered, bool battery, bool saver,
        string expected)
    {
        Assert.Equal(expected, ConditionsEvaluator.Summary(new NetworkConditions(online, metered, Link: link),
            new PowerConditions(battery, saver)));
    }
}
