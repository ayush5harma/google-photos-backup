public enum AppIconRule {
    /// Whether the running app sets its own Dock image.
    ///
    /// macOS 26 and later draw an app's icon from the catalog the bundle names
    /// (CFBundleIconName), in the icon style chosen in System Settings, and do
    /// so everywhere: Finder, Stage Manager, the Dock. An image set by the app
    /// replaces that in the Dock alone and follows the app's appearance, not
    /// the icon style, which is how the Dock came to disagree with Finder
    /// (reported 2026-12-27). Older systems read the ICNS, which has one
    /// appearance, so there the app still swaps in its dark tile.
    public static func appDrawsDockIcon(systemMajor: Int, bundleNamesCatalogIcon: Bool) -> Bool {
        !(systemMajor >= 26 && bundleNamesCatalogIcon)
    }
}
