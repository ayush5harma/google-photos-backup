import XCTest
@testable import PhotosBackup
import PhotosBackupCore

@MainActor
final class NotifierBodyTests: XCTestCase {
    /// The bridge words its own fatal messages, but a fatal of kind `internal` or `network`
    /// carries `str(error)` of the exception that ended the request: a path, a URL, an address.
    func testANotificationBodyCarriesNoAddressPathOrCredential() {
        let home = NSHomeDirectory()
        let message = "Replicate failed: [Errno 2] No such file or directory: '\(home)/Pictures/jane.doe@example.com holiday.heic' "
            + "for jane.doe@example.com with Token=abc123secret and Bearer ya29.a0AfH6SMBsecret"
        let body = Notifier.body(message)
        XCTAssertFalse(body.contains("jane.doe@example.com"))
        XCTAssertFalse(body.contains("abc123secret"))
        XCTAssertFalse(body.contains("ya29.a0AfH6SMBsecret"))
        XCTAssertFalse(body.contains(home))
        XCTAssertTrue(body.hasPrefix("Replicate failed:"), "the words stay")
    }
}
