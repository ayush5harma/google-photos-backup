/// When a page has room for two things side by side, decided by the width it
/// was given and not by the device: an iPad window can be as narrow as a
/// phone.
public enum AdaptiveLayout {
    /// Two columns of at least a phone's narrow width each. Above the widest
    /// portrait iPhone (440 points) and half of an iPad in landscape (678),
    /// below a whole iPad in portrait (744 on the mini, 834 on the 11-inch).
    public static let wideWidth = 700.0

    public static func isWide(_ width: Double) -> Bool { width >= wideWidth }
}

/// One navigation path drawn two ways: a single stack where the space is
/// narrow, or a list of pages with the chosen one beside it where it is wide.
/// The path stays the only record, so turning or resizing the window keeps
/// the page that was open.
public enum SplitPath {
    /// The row chosen in the list: the head of the path, or `fallback` while
    /// nothing is chosen or the chosen page is gone.
    public static func selection<Page>(_ path: [Page], fallback: Page, exists: (Page) -> Bool) -> Page {
        guard let first = path.first, exists(first) else { return fallback }
        return first
    }

    /// What is pushed on top of the chosen page. Nothing pushed on a page
    /// that is gone outlives it.
    public static func detail<Page>(_ path: [Page], exists: (Page) -> Bool) -> [Page] {
        guard let first = path.first, exists(first) else { return [] }
        return Array(path.dropFirst())
    }
}
