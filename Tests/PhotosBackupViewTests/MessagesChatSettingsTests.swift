import Foundation
@testable import PhotosBackup
import XCTest

final class MessagesChatSettingsTests: XCTestCase {
    /// Settings saved before conversation albums existed: nothing is chosen,
    /// and the archive switch starts on for when something is.
    func testSettingsFromBeforeConversationAlbumsChooseNothing() throws {
        let old = try JSONDecoder().decode(BackupSettings.self, from: Data(#"{"messagesMedia": true, "messagesCursor": 41}"#.utf8))
        XCTAssertEqual(old.messagesChats, [])
        XCTAssertTrue(old.messagesChatsArchive)
        XCTAssertTrue(old.backsUpMessages)
        let empty = try JSONDecoder().decode(BackupSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(empty.backsUpMessages)
    }

    func testTheChoicesAndTheArchiveSwitchSurviveASave() throws {
        var settings = BackupSettings()
        settings.messagesChats = ["0123456789abcdef"]
        settings.messagesChatsArchive = false
        let saved = try JSONDecoder().decode(BackupSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(saved.messagesChats, ["0123456789abcdef"])
        XCTAssertFalse(saved.messagesChatsArchive)
        XCTAssertTrue(saved.backsUpMessages)
    }
}
