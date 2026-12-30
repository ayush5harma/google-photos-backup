import PhotosBackupCore
import SwiftUI

struct MessagesSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var showingChats = false

    var body: some View {
        @Bindable var model = model
        let archive = model.archive
        Form {
            Section {
                Toggle("Back up photos and videos from Messages", isOn: Binding(get: { model.settings.messagesMedia },
                                                                                 set: { model.setMessagesMedia($0) }))
                LabeledContent("Status") {
                    Text(messagesMediaStatus).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }
                HStack {
                    Button("Back Up Messages Media Now") { model.backUpMessages() }
                        .disabled(!model.settings.backsUpMessages || !model.hasAuthData || model.engine.isActive || model.isMessagesScanning)
                    Spacer()
                    Button("Full Disk Access…") { model.openFullDiskAccess() }
                }
            } header: {
                Text("Messages media to Google Photos")
            } footer: {
                FormNote("Off unless you turn it on. Uploads copies of the images and videos on this Mac from your conversations; never message text, chat names or contacts, and it never changes Messages. macOS needs Full Disk Access for Photos Backup before it can read them.")
            }

            Section {
                LabeledContent(chosenText) {
                    Button("Conversations…") { showingChats = true }
                        .accessibilityIdentifier("messages.chats")
                }
                Toggle("Archive after adding to the album", isOn: $model.settings.messagesChatsArchive)
                    .disabled(model.settings.messagesChats.isEmpty)
            } header: {
                Text("Conversation albums")
            } footer: {
                FormNote("Off unless you choose conversations. The photos and videos of each one go into its own Google Photos album in "
                         + "your primary account, named after the conversation and dated by their messages. Archiving takes them out of "
                         + "the main Google Photos view once they are in the album; what Google already had, and what this app also "
                         + "backed up from your Photos library, stays where it is. The name is used only as the album's title. Message "
                         + "text is never read, and Messages is never changed.")
            }
            .sheet(isPresented: $showingChats) { MessagesChatsSheet() }

            Section {
                // 2026-10-15: Through the controller: off cancels a run in progress, on
                // starts the first one.
                Toggle("Keep an archive of my messages", isOn: Binding(get: { model.settings.messagesArchive },
                                                                       set: { $0 ? archive.turnOn() : archive.turnOff() }))
                Group {
                    LabeledContent("Folder") {
                        HStack(spacing: 8) {
                            Text(abbreviated(archive.folder.path))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(archive.folder.path)
                            Button("Choose…") { archive.chooseFolder() }
                        }
                    }
                    Toggle("Archive automatically every day", isOn: $model.settings.archiveAutomatically)
                    Toggle("Include attachments", isOn: $model.settings.archiveAttachments)
                    Toggle("Show contact names", isOn: $model.settings.archiveContactNames)
                    StepperRow(title: "Database copies to keep", value: $model.settings.archiveSnapshotsToKeep, range: BackupSettings.snapshotRange,
                               display: { $0 == 0 ? "None" : $0.formatted() })
                }
                .disabled(!model.settings.messagesArchive)
                if model.settings.messagesArchive, let note = archive.syncNote {
                    Label(note, systemImage: "icloud")
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Last archived") {
                    archiveStatus
                }
                if let problem = archive.overview?.snapshotProblem {
                    Label(problem.prefix(1).uppercased() + problem.dropFirst() + ".", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                HStack {
                    if archive.isRunning {
                        Button("Stop Archiving") { archive.cancel() }
                    } else {
                        Button("Archive Now") { archive.start(trigger: .manual) }
                            .disabled(!model.settings.messagesArchive)
                    }
                    Spacer()
                    Button("Show in Finder") { archive.revealInFinder() }
                    Button("Open in Browser") { archive.openInBrowser() }
                        .disabled(archive.overview == nil)
                }
            } header: {
                Text("Messages archive")
            } footer: {
                FormNote("A readable copy of every conversation, with reactions, replies and attachments, kept up to date in a folder you choose. Photos Backup never uploads it. Database copies are dated snapshots of Messages' own database, for a full restore.")
            }
        }
        .settingsForm(height: 700)
    }

    @ViewBuilder
    private var archiveStatus: some View {
        let archive = model.archive
        switch archive.status {
        case .off, .idle:
            if let last = archive.overview?.lastArchived {
                Text(last.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            } else {
                Text(model.settings.messagesArchive ? "Not yet" : "Off").foregroundStyle(.secondary)
            }
        case let .running(phase, done, total):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(total > 0 ? "\(phase), \(done.formatted()) of \(total.formatted())" : phase)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        case let .finished(date):
            Text(date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
        case .needsFullDiskAccess:
            Button("Allow Full Disk Access…") { model.openFullDiskAccess() }
        case let .failed(message):
            Text(message).foregroundStyle(.orange).multilineTextAlignment(.trailing)
        }
    }

    private var chosenText: String {
        let count = model.settings.messagesChats.count
        return count == 0 ? "No conversations chosen" : "\(count.formatted()) \(count == 1 ? "conversation" : "conversations") chosen"
    }

    private var messagesMediaStatus: String {
        switch model.visibleMessagesStatus {
        case .off: "Off"
        case .idle: "Ready"
        case .scanning: "Looking for attachments…"
        case let .ready(found, skipped, partial):
            "\(found.formatted()) ready\(partial ? ", more to look through" : "")\(skipped > 0 ? ", \(skipped.formatted()) not on this Mac" : "")"
        case let .failed(message): message
        }
    }

    private func abbreviated(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}

/// Every conversation with a photo or video, and its switch: the one screen
/// that shows who a conversation is with.
struct MessagesChatsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var contacts = ContactsDirectory.access

    var body: some View {
        let chats = model.messagesChatList
        let shown = MessagesChatList.matching(search, in: chats)
        let on = Set(model.settings.messagesChats)
        VStack(spacing: 0) {
            TextField("Search conversations", text: $search)
                .textFieldStyle(.roundedBorder)
                .padding([.horizontal, .top], 16)
            Form {
                // First: it decides what every row below, and its album, is called.
                if contacts == .notDetermined, !chats.isEmpty {
                    Section {
                        Button("Show Contact Names…") {
                            Task {
                                await model.nameMessagesChats()
                                contacts = ContactsDirectory.access
                            }
                        }
                    } footer: {
                        FormNote("Without Contacts access a conversation, and its album, is named by its number or address. With it, "
                                 + "a contact's name becomes the title of the album in Google Photos for each conversation you turn on.")
                    }
                }
                if chats.isEmpty {
                    Section { empty }
                } else {
                    Section {
                        ForEach(shown) { chat in
                            Toggle(isOn: Binding(get: { on.contains(chat.key) }, set: { model.setMessagesChat(chat.key, on: $0) })) {
                                Text(chat.displayName)
                                Text(chat.countsText).monospacedDigit()
                            }
                        }
                    } header: {
                        HStack {
                            Text("\(on.intersection(chats.map(\.key)).count.formatted()) of \(chats.count.formatted()) on")
                            Spacer()
                            if search.isEmpty {
                                Button("Turn On All") { model.setMessagesChats(on.union(chats.map(\.key))) }
                                Button("Turn Off All") { model.setMessagesChats([]) }
                                    .disabled(on.isEmpty)
                            }
                        }
                    } footer: {
                        FormNote("Turning a conversation on backs up its photos and videos with your next backup, into an album in "
                                 + "Google Photos titled with the name shown here. Turning it off stops new uploads; its album and what "
                                 + "was archived stay as they are. \"Not on this Mac\" are photos Messages has not downloaded here: "
                                 + "they are not sent.")
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if model.messagesChatListState == .loading { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 480, height: 580)
        .task { await model.loadMessagesChats() }
    }

    @ViewBuilder
    private var empty: some View {
        switch model.messagesChatListState {
        case .idle, .loading:
            Text("Reading your conversations\u{2026}").foregroundStyle(.secondary)
        case .loaded:
            Text("No conversation has a photo or video on this Mac.").foregroundStyle(.secondary)
        case let .failed(reason):
            VStack(alignment: .leading, spacing: 8) {
                Text(reason.prefix(1).uppercased() + reason.dropFirst() + ".").foregroundStyle(.orange)
                Button("Full Disk Access\u{2026}") { model.openFullDiskAccess() }
            }
        }
    }
}
