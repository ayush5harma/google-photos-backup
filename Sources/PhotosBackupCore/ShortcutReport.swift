import Foundation

/// What the iOS "Back Up Photos" action answers in Shortcuts.
public enum ShortcutReport {
    /// The answer for a run that ended: its record for each account.
    public static func finished(_ runs: [RunRecord]) -> String {
        let uploaded = runs.reduce(0) { $0 + $1.uploaded }
        let existing = runs.reduce(0) { $0 + $1.existing }
        let failed = runs.reduce(0) { $0 + $1.failed }
        let stopped = runs.lazy.compactMap { run -> String? in
            switch run.outcome {
            case let .failed(reason): "The backup stopped early: \(reason)"
            case .stopped, .paused: "The backup was stopped before it finished."
            case .completed, nil: nil
            }
        }.first
        var sentences: [String] = []
        let already = "\(existing) \(existing == 1 ? "was" : "were") already there."
        if uploaded > 0 {
            sentences.append("Sent \(uploaded) item\(uploaded == 1 ? "" : "s") to Google Photos.")
            if existing > 0 { sentences.append(already) }
        } else if existing > 0 {
            sentences += ["Nothing new to send.", already]
        } else if failed == 0, stopped == nil {
            sentences.append("Nothing new to back up.")
        }
        if failed > 0 { sentences.append("\(failed) failed; open Photos Backup to retry.") }
        if let stopped { sentences.append(stopped) }
        return sentences.joined(separator: " ")
    }

    /// The answer when the backlog cannot be sent in an action's time.
    public static func tooMuch(waiting: Int) -> String {
        "Nothing was sent yet: \(waiting) item\(waiting == 1 ? " is" : "s are") too much for the time Shortcuts gives. "
            + "iOS was asked for a longer turn."
    }

    /// The answer when the run outlasts the time an action has.
    public static func unfinished(done: Int, total: Int, waiting: WaitReason? = nil) -> String {
        let progress = total > 0 ? "\(done) of \(total) done so far. The rest carries on"
            : "Still checking. It carries on"
        let held = waiting.map { "\($0.title). " } ?? ""
        return held + progress + " while iOS allows, and iOS is asked for more time later."
    }
}
