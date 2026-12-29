import Foundation

/// Whether the system has been asked to let the app notify, and its answer.
public enum NotificationAccess: Equatable, Sendable {
    case notAsked, allowed, denied
}

/// The iPhone's notification question. It is put after something the person
/// did (the welcome guide ending, Back Up Now, a switch turned on), never at
/// launch and never by a run iOS started. Both switches start on, and until
/// 2026-12-29 only turning one on asked, so a new install never notified.
public enum NotificationAsk {
    public static func asks(access: NotificationAccess, anySwitchOn: Bool) -> Bool {
        anySwitchOn && access == .notAsked
    }

    /// What a switch shows: off while the system would show nothing anyway.
    /// The choice itself is kept for when it is allowed again.
    public static func shows(_ chosen: Bool, access: NotificationAccess) -> Bool {
        chosen && access != .denied
    }
}
