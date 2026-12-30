import Foundation
@testable import PhotosBackupCore
import Testing

@Suite struct MessagesChatListTests {
    private func chat(_ key: String, _ name: String?, photos: Int = 0, videos: Int = 0, missing: Int = 0) -> MessagesChat {
        MessagesChat(key: key, name: name, albumTitle: "\(name ?? "Conversation \(key.prefix(6))") – iMessage", isGroup: false,
                     photos: photos, videos: videos, skipped: MessagesChatSkips(notOnThisMac: missing), latest: nil)
    }

    @Test func aRowSaysWhatItHoldsAndWhatIsNotOnThisMacApart() {
        #expect(chat("a", "Asha", photos: 1, videos: 2).countsText == "1 photo, 2 videos")
        #expect(chat("a", "Asha", photos: 12, videos: 1, missing: 3).countsText == "12 photos, 1 video, 3 not on this Mac")
    }

    @Test func aConversationWithoutANameIsShownByPartOfItsKey() {
        #expect(chat("0123456789abcdef", nil).displayName == "Conversation 012345")
        #expect(chat("0123456789abcdef", "Asha").displayName == "Asha")
    }

    @Test func searchIgnoresCaseAccentsAndSpaceAround() {
        let chats = [chat("a", "Zoë Example"), chat("b", "Family"), chat("c", nil)]
        #expect(MessagesChatList.matching("  zoe ", in: chats).map(\.key) == ["a"])
        #expect(MessagesChatList.matching("conversation", in: chats).map(\.key) == ["c"])
        #expect(MessagesChatList.matching("", in: chats).map(\.key) == ["a", "b", "c"])
        #expect(MessagesChatList.matching("nobody", in: chats).isEmpty)
    }
}
