import PhotosBackupCore
import SwiftUI

/// Every chat with media and its switch: the one screen that shows chat names.
/// Where there is room, the switches for all of them sit beside the list.
struct WhatsAppChatsView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""

    var body: some View {
        WidthReader { wide in
            if wide {
                // Side by side, each scrolling by itself.
                HStack(spacing: 0) {
                    List { controls }
                        .frame(maxWidth: 360)
                    List { chats }
                }
            } else {
                List {
                    controls
                    chats
                }
            }
        }
        .listStyle(.insetGrouped)
        .background(Color.pageBackground)
        .navigationTitle("Chats")
        .searchable(text: $search, prompt: "Search chats")
    }

    @ViewBuilder
    private var controls: some View {
        let folder = model.whatsApp
        let all = folder.chats.map(\.key)
        if WhatsAppChatList.offersAll(search: search) {
            Section {
                Button("Turn On All") { folder.set(all, on: true) }
                    .accessibilityIdentifier("whatsapp.allOn")
                Button("Turn Off All") { folder.turnAllOff() }
                    .accessibilityIdentifier("whatsapp.allOff")
            }
        }
        Section {
            Toggle("Include New Chats", isOn: Binding(get: { folder.state.includeNewChats },
                                                      set: { folder.includeNewChats($0) }))
                .accessibilityIdentifier("whatsapp.newChats")
        } footer: {
            Text("Turns on chats that appear from now on. Turning a chat off stops new uploads; nothing is removed.")
        }
    }

    private var chats: some View {
        let folder = model.whatsApp
        let shown = WhatsAppChatList.matching(search, in: folder.chats)
        return Section {
            ForEach(Array(shown.enumerated()), id: \.element.key) { index, chat in
                Toggle(isOn: Binding(get: { folder.state.isOn(chat.key) }, set: { folder.set([chat.key], on: $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(chat.displayName)
                        Text(chat.countsText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .accessibilityIdentifier("whatsapp.chat.\(index)")
            }
        } header: {
            Text("\(folder.chatsOn.formatted()) of \(folder.chats.count.formatted()) on")
        } footer: {
            if folder.leftOutChats > 0 {
                Text("\(folder.leftOutChats.formatted()) hidden or removed \(folder.leftOutChats == 1 ? "chat is" : "chats are") left out.")
            }
        }
    }
}
