import AppKit
import PhotosBackupCore
import SwiftUI

struct GeneralSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var loginItem = LoginItem.shared
    @State private var agent = ScheduleAgent.shared
    /// "Once a day at" and its time, picked and not yet saved.
    @State private var draft = ScheduleDraft()

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Open at login", isOn: Binding(get: { loginItem.state == .enabled || loginItem.state == .requiresApproval },
                                                      set: { loginItem.setEnabled($0) }))
                    .disabled(loginItem.state == .unavailable)
                if loginItem.state == .requiresApproval {
                    LabeledContent {
                        Button("Open Login Items") { loginItem.openSystemSettings() }
                    } label: {
                        Label("Turned off in Login Items", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                if let error = loginItem.error {
                    Text(error).font(.callout).foregroundStyle(.orange)
                }
                Toggle("Show in Dock", isOn: Binding(get: { model.settings.showInDock }, set: { setShowInDock($0) }))
                Toggle("Show progress in the menu bar", isOn: $model.settings.menuBarShowsProgress)
            } header: {
                Text("Startup and menu bar")
            } footer: {
                FormNote(loginItem.state == .unavailable
                         ? "Open at login is available once Photos Backup is installed as an app."
                         : "Photos Backup always stays in the menu bar. Without the Dock icon it starts there quietly; open the window from the menu bar.")
            }

            Section {
                Toggle("Back up automatically", isOn: $model.settings.automatic)
                Group {
                    Picker("When", selection: Binding(get: { shownSchedule }, set: { pick($0) })) {
                        ForEach(scheduleChoices, id: \.self) { Text($0.title).tag($0) }
                    }
                    if case let .daily(hour, minute) = shownSchedule {
                        DatePicker("Time", selection: dailyTime(hour, minute), displayedComponents: .hourAndMinute)
                    }
                    if draft.pending != nil {
                        LabeledContent("The time is not saved yet") {
                            Button("Save This Time") {
                                if let choice = draft.confirm() { model.settings.schedule = choice }
                            }
                        }
                    }
                }
                .disabled(!model.settings.automatic)
                agentState
            } footer: {
                FormNote(shownSchedule.settingsNote)
            }

            Section("Notifications") {
                Toggle("When an automatic backup finishes", isOn: notificationBinding(\.notifyWhenFinished))
                Toggle("About problems that need you", isOn: notificationBinding(\.notifyAboutProblems))
                notificationState
            }

            Section {
                LabeledContent("Welcome guide") {
                    Button("Show Welcome Guide…") { AppRouter.shared.showWelcome() }
                }
            }
        }
        .settingsForm(height: 600)
        .task {
            loginItem.refresh()
            agent.refresh()
            await model.notifier.refresh()
        }
    }

    private var shownSchedule: BackupSchedule { draft.shown(saved: model.settings.schedule) }

    /// The daily choice carries its time, so the one shown is the one picked.
    private var scheduleChoices: [BackupSchedule] {
        let daily: BackupSchedule = if case .daily = shownSchedule { shownSchedule } else { .daily(hour: 22, minute: 0) }
        return [.throughTheDay] + BackupSchedule.intervals.map { .every(hours: $0) } + [daily]
    }

    private func pick(_ choice: BackupSchedule) {
        if let save = draft.pick(choice, saved: model.settings.schedule) { model.settings.schedule = save }
    }

    private func dailyTime(_ hour: Int, _ minute: Int) -> Binding<Date> {
        Binding {
            BackupSchedule.clock(hour: hour, minute: minute)
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            pick(.daily(hour: parts.hour ?? hour, minute: parts.minute ?? minute))
        }
    }

    /// What macOS does with the agent that opens the app for a due backup.
    @ViewBuilder
    private var agentState: some View {
        if model.settings.automatic, model.settings.schedule.waitsForATime {
            switch agent.state {
            case .registered:
                note("macOS lists Photos Backup under Login Items & Extensions > App Background Activity, so a due backup can start after you quit.")
            case .requiresApproval:
                LabeledContent {
                    Button("Open Login Items") { loginItem.openSystemSettings() }
                } label: {
                    Label("Turned off in Login Items: a backup due while Photos Backup is closed does not start.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            case .notInstalled:
                note("Move Photos Backup to Applications so a due backup can start after you quit.")
            case let .failed(reason):
                Text("macOS did not accept the scheduled start: \(reason). Due backups still start while Photos Backup is open.")
                    .font(.callout).foregroundStyle(.orange)
            case .unavailable:
                note("A due backup starts while Photos Backup is running. After you quit, it starts when you next open the app.")
            case .off:
                EmptyView()
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var notificationState: some View {
        switch model.notifier.authorization {
        case .denied:
            LabeledContent {
                Button("Open Settings") { model.notifier.openSystemSettings() }
            } label: {
                Label("Notifications are off for Photos Backup", systemImage: "bell.slash")
                    .foregroundStyle(.secondary)
            }
        case .notDetermined:
            LabeledContent {
                Button("Allow Notifications") { model.notifier.requestAuthorization() }
            } label: {
                Text("macOS asks once before Photos Backup can notify you.")
                    .foregroundStyle(.secondary)
            }
        case .unavailable:
            Text("Notifications are available once Photos Backup is installed as an app.")
                .foregroundStyle(.secondary)
        case .allowed:
            EmptyView()
        }
    }

    /// Turning a notification on is the moment to ask macOS for permission.
    private func notificationBinding(_ key: WritableKeyPath<BackupSettings, Bool>) -> Binding<Bool> {
        Binding(get: { model.settings[keyPath: key] }, set: { on in
            model.settings[keyPath: key] = on
            if on, model.notifier.authorization == .notDetermined { model.notifier.requestAuthorization() }
        })
    }

    /// Changing the policy deactivates the app, which would drop the
    /// Settings window behind other apps' windows.
    private func setShowInDock(_ show: Bool) {
        model.settings.showInDock = show
        let window = NSApp.keyWindow
        NSApp.setActivationPolicy(show ? .regular : .accessory)
        DispatchQueue.main.async {
            NSApp.activate()
            window?.makeKeyAndOrderFront(nil)
        }
    }
}

/// The "When" choice in the Mac app's words.
extension BackupSchedule {
    static func clock(hour: Int, minute: Int) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date()
    }

    /// The footer under the picker.
    var settingsNote: String {
        switch self {
        case .throughTheDay:
            "Selected albums back up when Photos changes, after your Mac wakes and every 30 minutes. Back Up Now always works."
        case let .every(hours):
            "A backup is due \(hours) hours after the last automatic one started; new photos wait for it. Back Up Now always works."
        case .daily:
            "A backup is due at this time each day and stays due until one starts; new photos wait for it. Back Up Now always works."
        }
    }

    /// Beside "Back up automatically" on Overview and Albums.
    var albumsLine: String {
        switch self {
        case .throughTheDay: "Selected albums back up when Photos changes, and every 30 minutes."
        case let .every(hours): "Selected albums back up every \(hours) hours."
        case let .daily(hour, minute):
            "Selected albums back up once a day at \(Self.clock(hour: hour, minute: minute).formatted(date: .omitted, time: .shortened))."
        }
    }

    /// For the diagnostic report.
    var reportValue: String {
        guard case let .daily(hour, minute) = self else { return title }
        return "\(title) \(String(format: "%02d:%02d", hour, minute))"
    }
}
