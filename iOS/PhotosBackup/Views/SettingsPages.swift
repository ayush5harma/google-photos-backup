import AppIntents
import PhotosBackupCore
import SwiftUI

struct BackupSettingsView: View {
    @Environment(AppModel.self) private var model
    /// "Once a day at" before its time is confirmed.
    @Binding var draft: ScheduleDraft

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Upload quality", selection: $model.settings.quality) {
                    ForEach(UploadQuality.allCases) { quality in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(quality.settingsTitle)
                            Text(quality.explanation)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .tag(quality)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Upload quality")
            }
            Section {
                Toggle("Back up automatically", isOn: $model.settings.automatic)
                if model.settings.automatic {
                    Picker("When", selection: pickedSchedule) {
                        ForEach(scheduleChoices, id: \.self) { Text($0.title).tag($0) }
                    }
                    if case let .daily(hour, minute) = shownSchedule {
                        DatePicker("Time", selection: dailyTime(hour, minute), displayedComponents: .hourAndMinute)
                    }
                    if draft.pending != nil {
                        Button("Save This Time") {
                            if let choice = draft.confirm() { model.settings.schedule = choice }
                        }
                    }
                    NavigationLink("Run at an exact time or when charging", value: SettingsPage.exactTime)
                }
            } footer: {
                Text(scheduleNote)
            }
            Section {
                Toggle("Recreate my albums in Google Photos", isOn: $model.settings.mirrorAlbums)
                Toggle("Back up edits again", isOn: $model.settings.reuploadEdits)
            } footer: {
                Text("Edited photos are uploaded again as edited, the way Google Photos would back them up.")
            }
        }
        .navigationTitle("Backup")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var shownSchedule: BackupSchedule { draft.shown(saved: model.settings.schedule) }

    private var pickedSchedule: Binding<BackupSchedule> {
        Binding { shownSchedule } set: { pick($0) }
    }

    private func pick(_ choice: BackupSchedule) {
        if let save = draft.pick(choice, saved: model.settings.schedule) { model.settings.schedule = save }
    }

    /// The daily choice carries its time, so the one shown is the one picked.
    private var scheduleChoices: [BackupSchedule] {
        let daily: BackupSchedule = if case .daily = shownSchedule { shownSchedule }
            else { .daily(hour: 22, minute: 0) }
        return [.throughTheDay] + BackupSchedule.intervals.map { .every(hours: $0) } + [daily]
    }

    private func dailyTime(_ hour: Int, _ minute: Int) -> Binding<Date> {
        Binding {
            Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date()
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            pick(.daily(hour: parts.hour ?? hour, minute: parts.minute ?? minute))
        }
    }

    /// What starts a backup, and what iOS does with a time it is asked for.
    private var scheduleNote: String {
        guard model.settings.automatic else { return "Photos Backup backs up only when you tap Back Up Now." }
        let due = switch shownSchedule {
        case .throughTheDay: "Backs up when Photos changes while the app is open, and when iOS gives it time in the background."
        case let .every(hours): "A backup is due \(hours) hours after the last automatic one started. It runs when iOS gives the app time or you open it; a new photo alone starts nothing."
        case .daily: "A backup is due at this time each day, and stays due until one runs, when iOS gives the app time or you open it; a new photo alone starts nothing."
        }
        let cutOff = shownSchedule == .throughTheDay ? ""
            : " A backup iOS cuts off carries on when iOS next gives the app time or you open it."
        return (draft.pending == nil ? "" : "The time is not saved until you tap Save This Time. ") + due + cutOff + " iOS picks that moment, usually later than the time asked and mostly while the \(AppEnvironment.deviceName) is not in use. It gives no time at all after you swipe Photos Backup away in the app switcher."
    }
}

/// How to have Shortcuts start a backup: the one thing about "When" that iOS
/// lets no app do for itself.
struct ExactTimeView: View {
    var body: some View {
        Form {
            Section {
                Text("Needed only for a backup at an exact time, or when the charger is connected. The schedule under Backup works without it. iOS lets no app set this up, so you make it in Shortcuts.")
            }
            Section("In the Shortcuts app") {
                step(1, "Open Shortcuts, go to Automation and add a new automation.")
                step(2, "Choose Time of Day and set the time, or Charger and Is Connected. Choose Run Immediately, so that it does not ask before running.")
                step(3, "Choose the action Back Up Photos, from Photos Backup.")
            }
            Section {
                ShortcutsLink()
                    .frame(maxWidth: .infinity)
            } footer: {
                Text("The action keeps to Back up automatically and When to Back Up, and says what it sent. iOS gives it about 30 seconds; a longer backup goes on only for as long as iOS allows.")
            }
        }
        .navigationTitle("Exact Time or Charging")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func step(_ number: Int, _ text: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "\(number).circle.fill")
        }
    }
}

/// The Mac's "Pause uploads when" in iPhone words. The keys are the Mac's:
/// Wi-Fi only is pauseOnExpensiveNetwork (cellular and hotspots are the
/// expensive paths), Only while charging is pauseOnBattery.
struct WhenToBackUpView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Wi-Fi only", isOn: $model.settings.pauseOnExpensiveNetwork)
                Toggle("Not in Low Data Mode", isOn: $model.settings.pauseInLowDataMode)
                Toggle("Only while charging", isOn: $model.settings.pauseOnBattery)
                Toggle("Not in Low Power Mode", isOn: $model.settings.pauseInLowPowerMode)
            } footer: {
                Text("Automatic backups wait while one of these holds and continue by themselves when it clears. Back Up Now runs anyway.")
            }
            Section("Right now") {
                LabeledContent("Conditions", value: model.conditions.summary)
                if let blocking = model.conditions.blocking(for: model.settings) {
                    Label(blocking.phoneTitle, systemImage: blocking.symbol)
                        .foregroundStyle(.orange)
                } else {
                    Label("Nothing holds automatic backups", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                }
            }
        }
        .navigationTitle("When to Back Up")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct NotificationSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    var body: some View {
        let access = model.notificationAccess
        let anyOn = model.settings.notifyWhenFinished || model.settings.notifyAboutProblems
        Form {
            Section {
                toggle("When an automatic backup finishes", \.notifyWhenFinished)
                toggle("About problems that need you", \.notifyAboutProblems)
            } footer: {
                if access == .denied {
                    Text("Notifications for Photos Backup are off in the Settings app, so it cannot show any. "
                         + "Allow them there and these switches count again.")
                } else if access == .notAsked {
                    Text("iOS has not asked you yet, so nothing is shown.")
                }
            }
            if access == .denied {
                Button("Open Notification Settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                }
            } else if NotificationAsk.asks(access: access, anySwitchOn: anyOn) {
                Button("Allow Notifications") { model.askForNotifications() }
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.refreshNotificationAccess() }
    }

    private func toggle(_ title: LocalizedStringKey, _ key: WritableKeyPath<BackupSettings, Bool>) -> some View {
        Toggle(title, isOn: Binding(
            get: { NotificationAsk.shows(model.settings[keyPath: key], access: model.notificationAccess) },
            set: { model.settings[keyPath: key] = $0 }))
            .disabled(model.notificationAccess == .denied)
    }
}

struct AdvancedSettingsView: View {
    @Environment(AppModel.self) private var model
    @Binding var confirmingClear: Bool

    var body: some View {
        Form {
            Section {
                ShareLink(item: model.report(), subject: Text("Photos Backup diagnostic report"),
                          preview: SharePreview("Photos Backup diagnostic report")) {
                    Label("Share Diagnostic Report", systemImage: "square.and.arrow.up")
                }
            } footer: {
                Text("The report lists versions, settings, recent runs and problems, with account addresses, file names and tokens removed, so it is safe to attach to a bug report.")
            }
            Section {
                Button("Clear Activity…", role: .destructive) { confirmingClear = true }
            } footer: {
                Text("Clears the run history and the timeline in Activity. Your backups and what has been uploaded are not affected.")
            }
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Clear the run history and timeline?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear Activity", role: .destructive) { model.clearActivity() }
        }
    }
}

struct AboutView: View {
    private static let repository = URL(string: "https://github.com/ayush5harma/google-photos-backup")!
    private static let acknowledgements = URL(string: "https://github.com/ayush5harma/google-photos-backup/blob/main/ACKNOWLEDGEMENTS.md")!
    private static let gpmc = URL(string: "https://github.com/xob0t/gpmc")!
    private static let gotohp = URL(string: "https://github.com/xob0t/gotohp")!

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    AppMark(size: 56)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Photos Backup").font(.headline)
                        Text("Version \(AppEnvironment.version)").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            Section("Credits") {
                Link("Upload engine: gpmc by xob0t", destination: Self.gpmc)
                Link("Sign-in flow: gotohp by xob0t", destination: Self.gotohp)
                Link("All acknowledgements", destination: Self.acknowledgements)
                Link("Source code", destination: Self.repository)
            }
            Section {
                Text("Photos Backup is not made by Google. It talks to Google Photos' unofficial mobile interface, as an Android phone would. Google can change or end that at any time; uploads would then count against your storage or stop, and nothing in Photos is touched either way.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}
