import PhotosBackupCore
import SwiftUI

/// Settings: the accounts up top, then one page per group, the way iOS
/// Settings reads. The groups are the Mac's Settings tabs, in iPhone words.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    // What a page holds until it is confirmed lives here, above the two
    // layouts: a window resized from one to the other builds the page anew.
    @State private var schedule = ScheduleDraft()
    @State private var accountConfirmation: AccountDetailView.Confirmation?
    @State private var confirmingClear = false

    var body: some View {
        WidthReader { wide in
            if wide { split } else { stack }
        }
        // Leaving a page drops what it had not confirmed.
        .onChange(of: model.settingsPath) { _, path in
            if !path.contains(.backup) { schedule = ScheduleDraft() }
            if !path.contains(.advanced) { confirmingClear = false }
            if case .account = path.first {} else { accountConfirmation = nil }
        }
        // Beside the list, Backup is open without being on the path; a time
        // waiting to be saved puts it there, so a narrower window keeps it open.
        .onChange(of: schedule.pending) { _, pending in
            if pending != nil, model.settingsPath.isEmpty { model.settingsPath = [.backup] }
        }
    }

    private var stack: some View {
        @Bindable var model = model
        return NavigationStack(path: $model.settingsPath) {
            Form { sections }
                .navigationTitle("Settings")
                .navigationDestination(for: SettingsPage.self) { destination($0) }
        }
    }

    /// The list and the chosen page beside it, as in the Settings app. The
    /// model's one path is read both ways (SplitPath), so turning or resizing
    /// the window keeps the page that was open.
    private var split: some View {
        let shown = SplitPath.selection(model.settingsPath, fallback: SettingsPage.backup, exists: exists)
        return NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: Binding<SettingsPage?>(get: { shown }, set: { page in
                if let page { model.settingsPath = [page] }
            })) { sections }
                .listStyle(.insetGrouped)
                .navigationTitle("Settings")
                .toolbar(removing: .sidebarToggle)
                // 340 points cut a 26-character address in the middle.
                .navigationSplitViewColumnWidth(min: 320, ideal: 370, max: 400)
        } detail: {
            NavigationStack(path: Binding<[SettingsPage]>(
                get: { SplitPath.detail(model.settingsPath, exists: exists) },
                set: { pushed in
                    // Not a late write from the stack of a page just left.
                    guard SplitPath.selection(model.settingsPath, fallback: .backup, exists: exists) == shown else { return }
                    model.settingsPath = [shown] + pushed
                })) {
                destination(shown)
                    .navigationDestination(for: SettingsPage.self) { destination($0) }
            }
            // A page's own state starts afresh with each row.
            .id(shown)
        }
        .navigationSplitViewStyle(.balanced)
    }

    /// An account's page goes with the account.
    private func exists(_ page: SettingsPage) -> Bool {
        if case let .account(id) = page { return model.accounts.contains { $0.id == id } }
        return true
    }

    @ViewBuilder
    private var sections: some View {
        AccountsSection()
        Section {
            link(.backup, "Backup", "photo.on.rectangle.angled", .accentColor)
            link(.whenToBackUp, "When to Back Up", "wifi", .green)
            link(.notifications, "Notifications", "bell.badge", .red)
        }
        WhatsAppSection()
        Section {
            link(.advanced, "Advanced", "wrench.and.screwdriver", .gray)
            link(.about, "About", "info.circle", .gray)
        }
    }

    @ViewBuilder
    private func destination(_ page: SettingsPage) -> some View {
        switch page {
        case let .account(id): AccountDetailView(accountID: id, confirming: $accountConfirmation)
        case .backup: BackupSettingsView(draft: $schedule)
        case .exactTime: ExactTimeView()
        case .whenToBackUp: WhenToBackUpView()
        case .notifications: NotificationSettingsView()
        case .advanced: AdvancedSettingsView(confirmingClear: $confirmingClear)
        case .about: AboutView()
        case .whatsAppChats: WhatsAppChatsView()
        }
    }

    private func link(_ page: SettingsPage, _ title: String, _ symbol: String, _ tint: Color) -> some View {
        NavigationLink(value: page) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 29, height: 29)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
    }
}

/// Every signed-in account, "Back up to", and Add Account.
private struct AccountsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            ForEach(model.accounts) { account in
                NavigationLink(value: SettingsPage.account(account.id)) {
                    AccountRow(account: account)
                }
            }
            if model.showsAccountChoice {
                Picker("Back up to", selection: Binding(get: { model.accountsChoice }, set: { model.chooseAccounts($0) })) {
                    Text("All accounts").tag(AccountsChoice.all)
                    Text("Only the accounts I choose").tag(AccountsChoice.chosen)
                }
            }
            Button {
                model.beginSignIn()
            } label: {
                Label(model.accounts.isEmpty ? "Sign In with Google" : "Add Account", systemImage: "person.crop.circle.badge.plus")
            }
            .disabled(model.connectState == .connecting)
        } header: {
            Text(model.accounts.count > 1 ? "Google Accounts" : "Google Account")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        if model.accounts.isEmpty { return "Sign in on Google's own page. The account is kept in the Keychain on this device." }
        if model.accounts.count == 1 { return "Each backup goes to this account. Add another to back up to several at the same time." }
        return model.accountsChoice == .all
            ? "Each backup goes to every account at the same time."
            : "Each backup goes only to the accounts with Include in Backups on."
    }
}

private struct AccountRow: View {
    @Environment(AppModel.self) private var model
    let account: BackupAccount

    var body: some View {
        HStack(spacing: 12) {
            AccountAvatar(size: 36, email: account.email)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.title).lineLimit(1).truncationMode(.middle)
                // "Primary" leads the second line: beside the address it
                // cut a long address short on a phone.
                Text(primary ? "Primary · " + line : line).font(.footnote).foregroundStyle(statusColor)
            }
        }
        .padding(.vertical, 2)
    }

    private var primary: Bool { account.id == model.primaryAccount?.id && model.accounts.count > 1 }

    private var line: String {
        if !account.storageChecked { return "Waiting for its storage check" }
        if model.showsAccountChoice, !model.isIncluded(account.id) { return "Not included in backups" }
        switch model.status(of: account.id) {
        case .missing: return "Signed out"
        case .checking: return "Checking with Google…"
        case .failed: return "Needs attention"
        case .connected:
            let summary = model.summary(of: account.id)
            return "\(summary.backedUp.formatted()) of \(summary.total.formatted()) backed up"
        }
    }

    private var statusColor: Color {
        switch model.status(of: account.id) {
        case .missing, .failed: .orange
        default: .secondary
        }
    }
}

/// One account: its state, its storage check, and what can be done to it.
struct AccountDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let accountID: String
    @Binding var confirming: Confirmation?

    enum Confirmation: Identifiable {
        case remove, recheck, forget
        var id: Self { self }
    }

    var body: some View {
        if let account = model.accounts.first(where: { $0.id == accountID }) {
            form(account)
        } else {
            ContentUnavailableView("Signed Out", systemImage: "person.crop.circle.badge.xmark")
        }
    }

    private func form(_ account: BackupAccount) -> some View {
        let summary = model.summary(of: account.id)
        let albums = model.record(of: account.id)?.mirrors.values.filter { $0.googleAlbumID != nil }.count ?? 0
        return Form {
            Section {
                HStack(spacing: 14) {
                    AccountAvatar(size: 48, email: account.email)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.title).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text("\(summary.backedUp.formatted()) of \(summary.total.formatted()) backed up · \(albums.formatted()) album\(albums == 1 ? "" : "s") linked")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                if model.showsAccountChoice {
                    Toggle("Include in Backups", isOn: Binding(get: { model.isIncluded(account.id) },
                                                               set: { model.setIncluded(account.id, $0) }))
                }
            }
            if !account.storageChecked {
                Section("Before the first backup to this account") {
                    StorageCheckView(account: account)
                }
            }
            Section {
                Button("Sign In Again") { model.beginSignIn() }
                Button("Check Backups Again…") { confirming = .recheck }
                Button("Forget Album Links…") { confirming = .forget }
            } footer: {
                Text("Checking again asks Google about every selected item and uploads anything missing. Forgetting album links makes the next backup create new albums, after you deleted them in Google Photos.")
            }
            Section {
                Button("Remove Account…", role: .destructive) { confirming = .remove }
                    .disabled(model.isReplicating)
            } footer: {
                Text(model.isReplicating ? "Replicate is running. Stop it first, then remove the account."
                    : "Backups to this account stop and its sign-in leaves the Keychain. Photos already in this Google account stay there.")
            }
        }
        .navigationTitle(model.accounts.count > 1 ? "Account" : "Google Account")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(dialogTitle, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible, presenting: confirming) { confirmation in
            switch confirmation {
            case .remove:
                Button("Remove", role: .destructive) {
                    Task {
                        await model.removeAccount(account.id)
                        dismiss()
                    }
                }
            case .recheck:
                Button("Check Again") { model.resetHistory(of: account.id) }
            case .forget:
                Button("Forget", role: .destructive) { model.forgetAlbumLinks(of: account.id) }
            }
        }
    }

    private var dialogTitle: String {
        switch confirming {
        case .remove: "Remove this account?"
        case .recheck: "Check every backup again?"
        case .forget: "Forget the links to Google albums?"
        case nil: ""
        }
    }
}

/// What the selection asks of an added account's storage before its first
/// run. Google does not tell the app an account's free storage, so Google
/// One is a tap away instead. The Mac's StorageCheckCard.
private struct StorageCheckView: View {
    @Environment(AppModel.self) private var model
    let account: BackupAccount

    var body: some View {
        let check = model.storageCheck(for: account.id)
        VStack(alignment: .leading, spacing: 8) {
            Text(sizeLine(check))
            Text(storageLine(check))
                .foregroundStyle(check.countsAgainstStorage ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        }
        .font(.subheadline)
        if let email = account.email {
            Link("Check Storage in Google One", destination: StorageCheck.storagePage(for: email))
        }
        Button("Start Backing Up") { model.confirmStorage(for: account.id) }
            .disabled(!model.credentialAccounts.contains(account.id))
    }

    private func sizeLine(_ check: StorageCheck) -> String {
        let items = "\(check.items.formatted()) selected item\(check.items == 1 ? "" : "s") to upload"
        guard let bytes = check.estimatedBytes, check.items > 0 else { return items + "." }
        return items + ", about \(bytes.formatted(.byteCount(style: .file)))."
    }

    private func storageLine(_ check: StorageCheck) -> String {
        if check.countsAgainstStorage {
            let need = check.estimatedBytes.map { "about \($0.formatted(.byteCount(style: .file)))" } ?? "the whole selection's size"
            return "\(check.quality.title): this needs \(need) free in this account. A free Google account has 15 GB, shared with Gmail and Drive."
        }
        return "\(check.quality.title) does not count against this account's storage, so the upload does not fill it."
    }
}
