import Foundation

/// What a phone allows Replicate: it has a fraction of a Mac's disk, and the
/// photo library the files would compete with is on the same disk.
public enum ReplicatePhoneLimits {
    /// What the iOS backup also leaves free (NativeBackupEngine).
    public static let freeSpaceFloor: Int64 = 1_000_000_000
    /// Room for a few dozen photos in flight between download and upload. A
    /// single larger video still goes, alone (Bridge/replicate.py).
    public static let tempBytesCeiling: Int64 = 512 << 20
    /// Below this the downloads would go one at a time for ordinary photos.
    public static let tempBytesMinimum: Int64 = 64 << 20

    /// `max_temp_bytes` for a run started with `free` bytes available; nil
    /// when the system would not say.
    public static func tempBytes(free: Int64?) -> Int64 {
        guard let free else { return tempBytesCeiling }
        return min(tempBytesCeiling, max(tempBytesMinimum, free - freeSpaceFloor))
    }
}
