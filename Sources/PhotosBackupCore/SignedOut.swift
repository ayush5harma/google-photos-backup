import Foundation

/// Overview with no account, the first screen a new person can reach: one
/// sentence that holds with nothing selected, and one way to sign in.
public enum SignedOut {
    public static func detail(items: Int, locale: Locale = .current) -> String {
        guard items > 0 else { return "Connect your Google account to start backing up your photos." }
        let count = "\(items.formatted(.number.locale(locale))) \(items == 1 ? "item" : "items")"
        return "Connect your Google account to back up \(count)."
    }

    /// The status card has its own Sign In button while nothing runs; the
    /// banner above it would be the same button twice.
    public static func showsSignInBanner(signedIn: Bool, idle: Bool) -> Bool { signedIn || !idle }
}
