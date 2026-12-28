import PhotosBackupCore
import XCTest

final class SignedOutTests: XCTestCase {
    private let english = Locale(identifier: "en_US")

    func testWithNothingSelectedTheSentenceNamesNoCount() {
        XCTAssertEqual(SignedOut.detail(items: 0, locale: english),
                       "Connect your Google account to start backing up your photos.")
    }

    func testSelectedItemsAreCounted() {
        XCTAssertEqual(SignedOut.detail(items: 1, locale: english), "Connect your Google account to back up 1 item.")
        XCTAssertEqual(SignedOut.detail(items: 1342, locale: english), "Connect your Google account to back up 1,342 items.")
    }

    func testTheBannerGivesWayToTheButtonOnlyWhileThatButtonIsThere() {
        XCTAssertFalse(SignedOut.showsSignInBanner(signedIn: false, idle: true))
        // A paused run shows Resume and Stop instead: the banner is the only way in.
        XCTAssertTrue(SignedOut.showsSignInBanner(signedIn: false, idle: false))
        // Signed in but refused by Google: the button reads Back Up Now.
        XCTAssertTrue(SignedOut.showsSignInBanner(signedIn: true, idle: true))
    }
}
