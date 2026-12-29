import PhotosBackupCore
import SwiftUI
import UniformTypeIdentifiers

/// Settings' WhatsApp group: the folder, what is in it, and letting it go.
struct WhatsAppSection: View {
    @Environment(AppModel.self) private var model
    @State private var picking = false

    var body: some View {
        let folder = model.whatsApp
        Section {
            Button {
                picking = true
            } label: {
                Label("Choose WhatsApp Folder…", systemImage: "folder")
            }
            .accessibilityIdentifier("whatsapp.choose")
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                switch result {
                case let .success(url): folder.choose(url)
                case .failure: folder.pickFailed()
                }
            }
            .onAppear { folder.restore() }
            if folder.choicesUnreadable {
                Text(WhatsAppChoices.unreadableNotice)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("whatsapp.unreadableChoices")
            }
            if folder.waitingForApp {
                Text("WhatsApp is waiting for the app to be opened")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("whatsapp.status")
            } else if let status = folder.status {
                HStack(spacing: 10) {
                    if status == .reading { ProgressView() }
                    Text(status.text).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("whatsapp.status")
            }
            if !folder.chats.isEmpty {
                NavigationLink(value: SettingsPage.whatsAppChats) {
                    LabeledContent("Chats", value: "\(folder.chatsOn.formatted()) on")
                }
                .accessibilityIdentifier("whatsapp.chats")
            }
            if folder.hasFolder {
                Toggle(isOn: Binding(get: { folder.state.archivesFiled }, set: { folder.archiveFiled($0) })) {
                    Text("Archive after adding to the album")
                    Text("Chat photos show in their albums, not in your main Google Photos view.")
                }
                .accessibilityIdentifier("whatsapp.archive")
            }
            if folder.hasFolder || folder.choicesUnreadable {
                Button("Forget Folder", role: .destructive) { folder.forget() }
                    .accessibilityIdentifier("whatsapp.forget")
            }
        } header: {
            Text("WhatsApp")
        } footer: {
            Text("This needs a WhatsApp whose folder shows in the Files app. The App Store WhatsApp's does not. "
                 + "Chats you turn on are backed up, each into its own album.")
        }
    }
}
