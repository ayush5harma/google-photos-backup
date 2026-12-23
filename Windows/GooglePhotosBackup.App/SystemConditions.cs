using GooglePhotosBackup.Core;
using Windows.Networking.Connectivity;
using static GooglePhotosBackup.App.NativeMethods;

namespace GooglePhotosBackup.App;

/// <summary>What Windows says about the network and power, read when it says they changed; nothing polls.</summary>
internal sealed class SystemConditions : IDisposable
{
    private const uint EthernetInterfaceType = 6;
    private readonly nint _acDc;
    private readonly nint _saver;
    private readonly nint _suspendResume;
    private readonly NetworkStatusChangedEventHandler _networkChanged;
    private bool _disposed;

    /// <param name="window">Receives WM_POWERBROADCAST.</param>
    /// <param name="networkChanged">Called on any thread.</param>
    public SystemConditions(nint window, Action networkChanged)
    {
        _acDc = RegisterPowerSettingNotification(window, in AcDcPowerSource, 0);
        _saver = RegisterPowerSettingNotification(window, in PowerSavingStatus, 0);
        // Modern Standby machines report waking only to those who ask.
        _suspendResume = RegisterSuspendResumeNotification(window, 0);
        _networkChanged = _ => networkChanged();
        NetworkInformation.NetworkStatusChanged += _networkChanged;
    }

    public bool Registered => _acDc != 0 && _saver != 0 && _suspendResume != 0;

    public static NetworkConditions Network()
    {
        try
        {
            var profile = NetworkInformation.GetInternetConnectionProfile();
            if (profile is null || profile.GetNetworkConnectivityLevel() == NetworkConnectivityLevel.None)
                return new NetworkConditions(Online: false, Link: NetworkLink.Other);
            var cost = profile.GetConnectionCost();
            var link = profile.IsWlanConnectionProfile ? NetworkLink.WiFi
                : profile.NetworkAdapter?.IanaInterfaceType == EthernetInterfaceType ? NetworkLink.Ethernet
                : NetworkLink.Other;
            return new NetworkConditions(Online: true,
                Metered: cost.NetworkCostType is NetworkCostType.Fixed or NetworkCostType.Variable,
                Roaming: cost.Roaming, Link: link);
        }
        // Windows could not say: try, and let a failed run wait its turn.
        catch (Exception) { return new NetworkConditions(Link: NetworkLink.Other); }
    }

    public static PowerConditions Power() => GetSystemPowerStatus(out var status)
        ? new PowerConditions(OnBattery: status.AcLineStatus == 0, BatterySaver: status.SystemStatusFlag == 1)
        : new PowerConditions();

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        NetworkInformation.NetworkStatusChanged -= _networkChanged;
        if (_acDc != 0) UnregisterPowerSettingNotification(_acDc);
        if (_saver != 0) UnregisterPowerSettingNotification(_saver);
        if (_suspendResume != 0) UnregisterSuspendResumeNotification(_suspendResume);
    }
}
