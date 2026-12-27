import Foundation
import Network
import Observation
import PhotosBackupCore
import UIKit

/// The network path and the power state, for the "When to back up"
/// settings. Core's ConditionsEvaluator turns them and the four switches
/// into the one reason an automatic backup waits, as on the Mac.
@MainActor
@Observable
final class ConditionsMonitor {
    /// nil until NWPathMonitor's first update: on a cold background launch
    /// the network is not known yet, and an automatic run must not take it
    /// for Wi-Fi (review finding 6).
    private(set) var network: NetworkConditions?
    private(set) var power = PowerConditions()

    @ObservationIgnored var onChange: (() -> Void)?
    /// Reports asked for by refreshNetwork that have arrived.
    @ObservationIgnored private var probeAnswers = 0
    #if DEBUG
    /// The E2E hook's "the path now is", for a wake with a stale memory.
    @ObservationIgnored var reportForTesting: NetworkConditions?
    #endif
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    func start() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let conditions = Self.conditions(of: path)
            Task { @MainActor in self?.update(network: conditions) }
        }
        monitor.start(queue: DispatchQueue(label: AppEnvironment.bundleID + ".conditions"))
        self.monitor = monitor

        // Battery state is only reported once monitoring is on.
        UIDevice.current.isBatteryMonitoringEnabled = true
        let center = NotificationCenter.default
        for name in [UIDevice.batteryStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.readPower() }
            })
        }
        readPower()
    }

    /// For a background task as it arrives, before its first await: the
    /// network and the charger last heard of may be from before a suspension,
    /// and a notification queued behind the wake (a battery change) would
    /// otherwise start a run on them (review, 2026-12-28). The network is
    /// unknown from here, which holds an automatic run, until refreshNetwork
    /// answers. Dropped before the charger is read, since that read can
    /// itself report a change.
    func distrustMemory() {
        network = nil
        readPower()
    }

    /// Reads the path afresh before a start in the background: what was last
    /// heard may be from before a suspension, and a remembered "Wi-Fi" must
    /// not be believed on mobile data. The cached value is dropped first, so
    /// a report that comes after `bound` is still a change, which starts a
    /// held run.
    func refreshNetwork(within bound: Duration = .seconds(5)) async {
        network = nil
        #if DEBUG
        if let reportForTesting { return update(network: reportForTesting) }
        #endif
        let answers = probeAnswers
        let probe = NWPathMonitor()
        probe.pathUpdateHandler = { [weak self] path in
            let conditions = Self.conditions(of: path)
            probe.cancel()
            Task { @MainActor in
                self?.probeAnswers += 1
                self?.update(network: conditions)
            }
        }
        probe.start(queue: DispatchQueue(label: AppEnvironment.bundleID + ".conditions.now"))
        let deadline = ContinuousClock.now + bound
        while probeAnswers == answers, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        // Only the other monitor spoke, maybe with what it had queued: not
        // to be believed either.
        if probeAnswers == answers { network = nil }
    }

    nonisolated private static func conditions(of path: NWPath) -> NetworkConditions {
        let interface: NetworkInterface = path.usesInterfaceType(.wifi) ? .wifi
            : path.usesInterfaceType(.cellular) ? .cellular
            : path.usesInterfaceType(.wiredEthernet) ? .ethernet : .other
        return NetworkConditions(online: path.status == .satisfied, expensive: path.isExpensive,
                                 constrained: path.isConstrained, interface: interface)
    }

    /// Fixture mode: fixed conditions, no monitors.
    func use(network: NetworkConditions, power: PowerConditions) {
        self.network = network
        self.power = power
    }

    func blocking(for settings: BackupSettings, startedByPerson: Bool = false) -> WaitReason? {
        ConditionsEvaluator.blocking(network: network, power: power, flags: settings.conditionFlags, startedByPerson: startedByPerson)
    }

    var summary: String {
        guard let network else { return "Network not reported yet" }
        return ConditionsEvaluator.summary(network: network, power: power)
    }

    func readPower() {
        let state = UIDevice.current.batteryState
        // .unknown is the simulator (and monitoring off): treated as plugged
        // in, so a simulator never waits for a charger.
        let conditions = PowerConditions(onBattery: state == .unplugged,
                                         lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
        guard conditions != power else { return }
        power = conditions
        onChange?()
    }

    private func update(network conditions: NetworkConditions) {
        guard conditions != network else { return }
        network = conditions
        onChange?()
    }
}
