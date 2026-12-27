import AppIntents

/// "Back Up Photos" in Shortcuts and Siri. It exists for what iOS gives an
/// app no way to ask for itself, a backup at an exact time or when the
/// charger is connected: a personal automation the person makes runs it.
/// The run and its answer are BackgroundCoordinator.runShortcut.
struct BackUpPhotosIntent: AppIntent {
    static let title: LocalizedStringResource = "Back Up Photos"
    static let description = IntentDescription("Backs up the albums you chose without opening Photos Backup, and says what it sent. It waits for Wi-Fi, charging and the other conditions, as an automatic backup does.")
    /// Deprecated from iOS 26 for supportedModes, whose default for an intent
    /// that does not open its app is the background; this app runs on 17.
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let answer = await BackgroundCoordinator.shared.runShortcut()
        return .result(value: answer, dialog: IntentDialog(stringLiteral: answer))
    }
}

/// Makes the action findable in Shortcuts, Spotlight and Siri with no setup.
struct PhotosBackupShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: BackUpPhotosIntent(),
                    phrases: ["Back up photos with \(.applicationName)", "Back up with \(.applicationName)"],
                    shortTitle: "Back Up Photos", systemImageName: "arrow.up.circle")
    }
}
