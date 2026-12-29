import Foundation

/// The folder the person picked, kept across launches as a bookmark in the
/// app's defaults. A bookmark is no secret, and it stays out of logs: it
/// holds a path.
public struct WhatsAppFolderBookmark {
    static let key = "whatsAppFolderBookmark"

    private let defaults: UserDefaults
    private let make: (URL) throws -> Data
    private let open: (Data) throws -> (URL, Bool)

    public init(defaults: UserDefaults) {
        // No options: on iOS a bookmark of a picked folder carries its
        // security scope, and `.withSecurityScope` exists only on the Mac.
        self.init(defaults: defaults, make: { try $0.bookmarkData() }, open: { data in
            var stale = false
            #if os(macOS)
            // Finding the folder mounts nothing and shows no login window:
            // measured 2026-12-29, with no options a detached disk image was
            // attached again by resolving alone.
            let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            let url = try URL(resolvingBookmarkData: data, options: options, bookmarkDataIsStale: &stale)
            return (url, stale)
        })
    }

    init(defaults: UserDefaults, make: @escaping (URL) throws -> Data, open: @escaping (Data) throws -> (URL, Bool)) {
        self.defaults = defaults
        self.make = make
        self.open = open
    }

    public var isSet: Bool { defaults.data(forKey: Self.key) != nil }

    /// Call while access to `url` is started.
    public func save(_ url: URL) throws {
        defaults.set(try make(url), forKey: Self.key)
    }

    /// The folder, or nil when none was picked. A stale bookmark is made
    /// again; one that no longer resolves throws and is kept, so the person
    /// can see that and forget it.
    public func resolve() throws -> URL? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        let (url, stale) = try open(data)
        if stale {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            // The old bookmark still opened it: keep that if this fails.
            try? save(url)
        }
        return url
    }

    public func forget() {
        defaults.removeObject(forKey: Self.key)
    }
}
