import Foundation
@testable import PhotosBackupCore
import Testing

/// What a batch that waited (offline, on battery, held by Google) may still
/// send, asked again when the wait ends.
struct MessagesChatQueueTests {
    private func item(_ name: String, chats: Set<String> = []) -> MessagesMediaItem {
        MessagesMediaItem(id: "messages:\(name)", path: "/nowhere/\(name)", filename: name, chats: chats)
    }

    @Test func anItemOfAConversationThatIsOffMayNotGo() {
        let queue = [item("a", chats: ["one"]), item("b", chats: ["two"]), item("both", chats: ["one", "two"]), item("loose")]
        let off = MessagesChatBackup.turnedOff(queue.map(\.id), queued: queue, on: ["two"], allMedia: false)
        #expect(off == ["messages:a"])
    }

    /// A newer read took the off conversation's items out of the queue while
    /// their batch was waiting: not being queued must not read as "still on".
    @Test func anItemNoLongerQueuedMayNotGo() {
        let waiting = ["messages:a", "messages:b"]
        let queue = [item("b", chats: ["two"])]
        let off = MessagesChatBackup.turnedOff(waiting, queued: queue, on: ["two"], allMedia: false)
        #expect(off == ["messages:a"])
    }

    @Test func withAllMessagesMediaOnEveryItemGoes() {
        let queue = [item("a", chats: ["one"])]
        #expect(MessagesChatBackup.turnedOff(["messages:a", "messages:gone"], queued: queue, on: [], allMedia: true).isEmpty)
    }
}
