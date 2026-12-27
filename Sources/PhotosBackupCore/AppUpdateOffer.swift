import Foundation

// 2026-12-27: the app looks for a newer release when it is opened and offers
// it in the main window. What is decided there lives here, with no network and
// no view. The Mac app alone uses it: the iOS app is updated by whatever
// installed it.

/// One release's notes, as GitHub serves them: remote text, in Markdown.
public struct AppReleaseNote: Equatable, Sendable, Identifiable {
    public var version: String
    public var date: Date?
    public var body: String
    /// The body as it is drawn: parsed once, and cut to AppReleaseNotes.blockLimit.
    public var blocks: [ReleaseMarkdown.Block]
    public var id: String { version }

    public init(version: String, date: Date?, body: String) {
        (self.version, self.date, self.body) = (version, date, body)
        blocks = ReleaseMarkdown.blocks(body)
    }
}

/// The notes of every release newer than the running one, newest first, so
/// someone who jumps two versions reads both.
public struct AppReleaseNotes: Equatable, Sendable {
    /// Unicode scalars, not characters: stacked combining marks make one
    /// character of any length.
    public static let limit = 20_000
    /// Across all releases: short lines make thousands of rows to lay out.
    public static let blockLimit = 2_000
    public var releases: [AppReleaseNote]
    public var wasCut: Bool

    public init(releases: [AppReleaseNote], wasCut: Bool) {
        (self.releases, self.wasCut) = (releases, wasCut)
    }
}

/// A newer release as a check found it, for the banner and the notes.
public struct AppUpdateOffer: Equatable, Sendable, Identifiable {
    public var id: String { version }
    public var version: String
    public var page: URL
    public var canInstall: Bool
    public var notes: AppReleaseNotes

    public init(version: String, page: URL, canInstall: Bool, notes: AppReleaseNotes) {
        (self.version, self.page, self.canInstall, self.notes) = (version, page, canInstall, notes)
    }

    /// Where the notes' page button leads: every release once some were cut.
    public var notesPage: URL { notes.wasCut ? AppUpdateFeed.releasesPage : page }

    /// Whether to put the offer in front of the person. "Skip This Version"
    /// gives way to a newer version or to their own check. `later` is the
    /// version "Later" was last clicked on; the app forgets it at its next start
    /// and at its next daily check.
    public func shows(running: String, skipped: String?, later: String?, askedByPerson: Bool) -> Bool {
        guard let version = AppVersion(version), let running = AppVersion(running), version > running else { return false }
        if let later = later.flatMap({ AppVersion($0) }), version <= later { return false }
        if !askedByPerson, let skipped = skipped.flatMap({ AppVersion($0) }), version <= skipped { return false }
        return true
    }
}

/// What the app remembers about updates, and when it may ask GitHub by itself.
public struct AppUpdatePreferences: Codable, Equatable, Sendable {
    public static let interval: TimeInterval = 24 * 60 * 60
    public static let retryAfterFailure: TimeInterval = 60 * 60

    /// "Check for updates automatically".
    public var automatic = true
    /// The last automatic check that got an answer, and the last that did not.
    public var lastCheck: Date?
    public var lastFailure: Date?
    public var skippedVersion: String?
    /// The newest version a check found above the one then running. While it
    /// is still above and not skipped, each start asks again, so that "Later"
    /// lasts only until the app is next started.
    public var newestFound: String?

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        automatic = try values.decodeIfPresent(Bool.self, forKey: .automatic) ?? true
        lastCheck = try values.decodeIfPresent(Date.self, forKey: .lastCheck)
        lastFailure = try values.decodeIfPresent(Date.self, forKey: .lastFailure)
        skippedVersion = try values.decodeIfPresent(String.self, forKey: .skippedVersion)
        newestFound = try values.decodeIfPresent(String.self, forKey: .newestFound)
    }

    /// `atStart` is the first look a new process takes; coming back to one
    /// that has been running keeps the plain day.
    ///
    /// A time later than now means the clock was set back since; waiting for
    /// it to catch up could stop checks for months, so it counts as due.
    public func isCheckDue(now: Date, atStart: Bool, running: String) -> Bool {
        guard automatic else { return false }
        if let lastFailure, lastFailure > lastCheck ?? .distantPast {
            let waited = now.timeIntervalSince(lastFailure)
            return waited < 0 || waited >= Self.retryAfterFailure
        }
        if atStart, isWaiting(running: running) { return true }
        guard let lastCheck else { return true }
        let waited = now.timeIntervalSince(lastCheck)
        return waited < 0 || waited > Self.interval
    }

    /// A version found before that is neither installed nor skipped.
    private func isWaiting(running: String) -> Bool {
        guard let found = newestFound.flatMap({ AppVersion($0) }), let running = AppVersion(running), found > running else { return false }
        guard let skipped = skippedVersion.flatMap({ AppVersion($0) }) else { return true }
        return found > skipped
    }

    public mutating func checked(at time: Date, succeeded: Bool) {
        if succeeded {
            (lastCheck, lastFailure) = (time, nil)
        } else {
            lastFailure = time
            if let lastCheck, lastCheck > time { self.lastCheck = nil }
        }
    }
}

/// The little Markdown that release notes use: headings, lists, bold and
/// inline code. The result is plain text with those two marks, so nothing in
/// a release's notes can become a link, an image or HTML on screen.
public enum ReleaseMarkdown {
    public struct Span: Equatable, Sendable {
        public var text: String
        public var bold: Bool
        public var code: Bool

        public init(_ text: String, bold: Bool = false, code: Bool = false) {
            (self.text, self.bold, self.code) = (text, bold, code)
        }
    }

    public enum Block: Equatable, Sendable {
        case heading(level: Int, [Span])
        /// `marker` is a bullet, or a numbered item's own number.
        case item(marker: String, depth: Int, [Span])
        case paragraph([Span])
        case code(String)
    }

    public static func blocks(_ markdown: String) -> [Block] {
        let text = withoutComments(markdown.replacingOccurrences(of: "\r\n", with: "\n"))
        var blocks: [Block] = []
        // The paragraph or list item whose later lines may still be coming.
        var open: (item: (marker: String, depth: Int)?, text: String)?
        var fence: [Substring]?
        // Three or more backticks; with another one later on the line, it is
        // inline code, as in "```code``` is new".
        func opensFence(_ line: String) -> Bool { line.hasPrefix("```") && !line.drop { $0 == "`" }.contains("`") }
        func closesFence(_ line: String) -> Bool { line.count >= 3 && line.allSatisfy { $0 == "`" } }
        func close() {
            guard let block = open else { return }
            open = nil
            if let item = block.item {
                blocks.append(.item(marker: item.marker, depth: item.depth, spans(block.text)))
            } else {
                blocks.append(.paragraph(spans(block.text)))
            }
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = line.prefix { $0 == " " || $0 == "\t" }.count
            if let lines = fence {
                if closesFence(trimmed) {
                    blocks.append(.code(lines.joined(separator: "\n")))
                    fence = nil
                } else {
                    fence?.append(line)
                }
            } else if opensFence(trimmed) {
                close()
                fence = []
            } else if trimmed.isEmpty || ["---", "***", "___"].contains(trimmed) {
                close()
            } else if let heading = heading(trimmed) {
                close()
                blocks.append(.heading(level: heading.level, spans(heading.text)))
            } else if let item = item(trimmed) {
                close()
                open = ((item.marker, min(indent / 2, 4)), item.text)
            } else if let block = open, block.item == nil ? !trimmed.hasPrefix("|") : indent > 0 {
                open?.text += " " + trimmed
            } else {
                close()
                open = (nil, trimmed)
            }
        }
        close()
        // A cut can end the notes inside a fence.
        if let fence { blocks.append(.code(fence.joined(separator: "\n"))) }
        return blocks
    }

    /// HTML comments are not shown; one that is never closed stays as text.
    private static func withoutComments(_ text: String) -> String {
        var kept = ""
        var rest = text[...]
        while let start = rest.range(of: "<!--"), let end = rest.range(of: "-->", range: start.upperBound..<rest.endIndex) {
            kept += rest[..<start.lowerBound]
            rest = rest[end.upperBound...]
        }
        return kept + rest
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        let level = line.prefix { $0 == "#" }.count
        var rest = line.dropFirst(level)
        guard (1...6).contains(level), rest.first == " " else { return nil }
        // "## Title ##" closes itself; "C#" does not.
        let closed = rest.reversed().drop { $0 == "#" }
        if closed.first == " " { rest = rest.prefix(closed.count) }
        return (level, rest.trimmingCharacters(in: .whitespaces))
    }

    private static func item(_ line: String) -> (marker: String, text: String)? {
        if let first = line.first, "-*+".contains(first), line.dropFirst().first == " " {
            return ("\u{2022}", line.dropFirst(2).trimmingCharacters(in: .whitespaces))
        }
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        let rest = line.dropFirst(digits.count)
        guard (1...3).contains(digits.count), rest.first == "." || rest.first == ")", rest.dropFirst().first == " " else { return nil }
        return ("\(digits).", rest.dropFirst(2).trimmingCharacters(in: .whitespaces))
    }

    /// Read scalar by scalar: comparing a whole character costs as much as it
    /// is long, and thousands of combining marks, out of order, made that
    /// seconds each time.
    public static func spans(_ text: String) -> [Span] {
        let scalars = Array(text.unicodeScalars)
        var spans: [Span] = []
        scan(scalars[...], closings: closings(scalars), bold: false, depth: 0, into: &spans)
        return spans
    }

    /// Where each "[" and "(" is closed, found in one pass: looking ahead from
    /// every opening one let a page of unclosed brackets stall the window.
    private static func closings(_ text: [Unicode.Scalar]) -> [Int: Int] {
        var closings: [Int: Int] = [:]
        var square: [Int] = [], round: [Int] = []
        for (position, scalar) in text.enumerated() {
            switch scalar {
            case "[": square.append(position)
            case "(": round.append(position)
            case "]": if let open = square.popLast() { closings[open] = position }
            case ")": if let open = round.popLast() { closings[open] = position }
            default: break
            }
        }
        return closings
    }

    /// How far any other closing mark is looked for.
    private static let reach = 2_000

    private static func scan(_ text: ArraySlice<Unicode.Scalar>, closings: [Int: Int], bold outer: Bool, depth: Int,
                             into spans: inout [Span]) {
        var opened = false
        var plain: [Unicode.Scalar] = []
        var index = text.startIndex
        func add(_ piece: some Sequence<Unicode.Scalar>, code: Bool = false) {
            var piece = piece.makeIterator()
            guard let first = piece.next() else { return }
            let bold = outer || opened
            if spans.last.map({ $0.bold != bold || $0.code != code }) ?? true { spans.append(Span("", bold: bold, code: code)) }
            spans[spans.count - 1].text.unicodeScalars.append(first)
            while let scalar = piece.next() { spans[spans.count - 1].text.unicodeScalars.append(scalar) }
        }
        func flush() {
            add(plain)
            plain.removeAll(keepingCapacity: true)
        }
        func at(_ position: Int) -> Unicode.Scalar? { position < text.endIndex ? text[position] : nil }
        func find(_ mark: Unicode.Scalar, after position: Int) -> Int? {
            text[position..<min(text.endIndex, position + reach)].dropFirst().firstIndex(of: mark)
        }
        while index < text.endIndex {
            let scalar = text[index]
            let next = at(index + 1)
            if scalar == "\\", let next, Character(next).isPunctuation || Character(next).isSymbol {
                plain.append(next)
                index += 2
            } else if scalar == "`", let end = find("`", after: index) {
                flush()
                add(text[(index + 1)..<end], code: true)
                index = end + 1
            } else if depth < 4, scalar == "[" || (scalar == "!" && next == "["),
                      let link = link(text, closings: closings, at: scalar == "[" ? index : index + 1) {
                // A link reads as its text and an image as its description.
                flush()
                scan(link.label, closings: closings, bold: outer || opened, depth: depth + 1, into: &spans)
                index = link.end
            } else if scalar == "<",
                      text[index...].starts(with: "<https://".unicodeScalars) || text[index...].starts(with: "<http://".unicodeScalars),
                      let end = find(">", after: index) {
                plain += text[(index + 1)..<end]
                index = end + 1
            } else if scalar == "*", next == "*" {
                if opened {
                    flush()
                    opened = false
                } else if let first = at(index + 2), !first.properties.isWhitespace,
                          (index + 3..<min(text.endIndex, index + reach)).contains(where: { text[$0] == "*" && at($0 + 1) == "*" }) {
                    flush()
                    opened = true
                } else {
                    plain += "**".unicodeScalars
                }
                index += 2
            } else {
                plain.append(scalar)
                index += 1
            }
        }
        flush()
    }

    /// `[label](address)` starting at `start`, brackets and parentheses matched.
    private static func link(_ text: ArraySlice<Unicode.Scalar>, closings: [Int: Int],
                             at start: Int) -> (label: ArraySlice<Unicode.Scalar>, end: Int)? {
        guard let label = closings[start], label + 1 < text.endIndex, text[label + 1] == "(",
              let address = closings[label + 1], address < text.endIndex else { return nil }
        return (text[(start + 1)..<label], address + 1)
    }
}
