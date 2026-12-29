import Foundation

/// How many uploads one account may have going on the network the phone is
/// on: the ceiling of its UploadParallelism, which finds the number under it.
/// The same shape as Android's Uplink.kt, with a phone's numbers. Chosen
/// 2026-12-29, when the iOS cap was 8 on every network; not measured yet.
public enum UplinkRule {
    /// Wi-Fi that iOS does not mark expensive.
    public static let wifiCap = 16
    /// Mobile data or a hotspot (iOS marks the path expensive).
    public static let expensiveCap = 4
    /// Low Data Mode, another kind of link and a network not yet reported:
    /// the cap every path had before.
    public static let otherCap = 8
    /// URLSession holds a request back once it has this many to one host
    /// (6 unless told, and it applies where HTTP/2 does not). The widest
    /// cap, and room beside it for a commit, an album call and a token.
    public static let connectionsPerHost = wifiCap + 4

    public static func uploadCap(for network: NetworkConditions?) -> Int {
        guard let network else { return otherCap }
        if network.expensive { return expensiveCap }
        return network.interface == .wifi && !network.constrained ? wifiCap : otherCap
    }
}
