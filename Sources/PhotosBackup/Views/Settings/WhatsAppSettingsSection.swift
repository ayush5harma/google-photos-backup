import AppKit
import PhotosBackupCore
import SwiftUI

/// The Backup tab's WhatsApp group (#148): the folder, what is in it, its
/// chats and letting it go.
struct WhatsAppSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var showingChats = false

    var body: some View {
        let folder = model.whatsApp
        Section {
            LabeledContent("Folder") {
                Button("Choose WhatsApp Folder…") { choose() }
                    .accessibilityIdentifier("whatsapp.choose")
            }
            .onAppear { folder.restore() }
            if folder.choicesUnreadable {
                Text(WhatsAppChoices.unreadableNotice).foregroundStyle(.secondary)
            }
            if let status = folder.status {
                HStack(spacing: 8) {
                    if status == .reading { ProgressView().controlSize(.small) }
                    Text(status.text).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("whatsapp.status")
            }
            if !folder.chats.isEmpty {
                LabeledContent("\(folder.chatsOn.formatted()) of \(folder.chats.count.formatted()) chats on") {
                    Button("Chats…") { showingChats = true }
                        .accessibilityIdentifier("whatsapp.chats")
                }
            }
            if folder.hasFolder || folder.choicesUnreadable {
                Button("Forget Folder", role: .destructive) { folder.forget() }
                    .accessibilityIdentifier("whatsapp.forget")
            }
        } header: {
            Text("WhatsApp")
        } footer: {
            FormNote("Off unless you choose a folder and turn chats on. WhatsApp for Mac keeps its data in "
                     + "~/Library/Group Containers/group.net.whatsapp.WhatsApp.shared; a copy of an iPhone's WhatsApp folder works too. "
                     + "In the panel, press Shift-Command-G to type a path. macOS may ask you to let Photos Backup read another "
                     + "app's data. Chats you turn on are backed up after your photos, each into its own album, so Photos access "
                     + "is needed as well. Message text is never read, and nothing in the folder is changed.")
        }
        .sheet(isPresented: $showingChats) { WhatsAppChatsSheet() }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "Choose WhatsApp Folder"
        panel.message = "The folder that holds ChatStorage.sqlite and Message, or the one that contains it."
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        // WhatsApp for Mac's data is under the Library, which is hidden.
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        model.whatsApp.choose(folder)
    }
}

/// Every chat with media and its switch: the one screen that shows chat names.
struct WhatsAppChatsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let folder = model.whatsApp
        let shown = WhatsAppChatList.matching(search, in: folder.chats)
        VStack(spacing: 0) {
            TextField("Search chats", text: $search)
                .textFieldStyle(.roundedBorder)
                .padding([.horizontal, .top], 16)
            Form {
                Section {
                    Toggle("Include New Chats", isOn: Binding(get: { folder.state.includeNewChats },
                                                              set: { folder.includeNewChats($0) }))
                    if WhatsAppChatList.offersAll(search: search) {
                        HStack {
                            Button("Turn On All") { folder.set(folder.chats.map(\.key), on: true) }
                            Button("Turn Off All") { folder.turnAllOff() }
                        }
                    }
                } footer: {
                    FormNote("Include New Chats turns on chats that appear from now on. Turning a chat off stops new uploads; "
                             + "nothing is removed.")
                }
                Section {
                    ForEach(shown, id: \.key) { chat in
                        Toggle(isOn: Binding(get: { folder.state.isOn(chat.key) }, set: { folder.set([chat.key], on: $0) })) {
                            Text(chat.displayName)
                            Text(chat.countsText).monospacedDigit()
                        }
                    }
                } header: {
                    Text("\(folder.chatsOn.formatted()) of \(folder.chats.count.formatted()) on")
                } footer: {
                    if folder.leftOutChats > 0 {
                        FormNote("\(folder.leftOutChats.formatted()) hidden or removed "
                                 + "\(folder.leftOutChats == 1 ? "chat is" : "chats are") left out.")
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 460, height: 560)
    }
}
