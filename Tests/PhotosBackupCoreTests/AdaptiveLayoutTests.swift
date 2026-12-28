import XCTest
@testable import PhotosBackupCore

final class AdaptiveLayoutTests: XCTestCase {
    private enum Page: Hashable { case backup, exactTime, about, account(String) }

    private let exists: (Page) -> Bool = { page in
        if case let .account(id) = page { return id == "kept" }
        return true
    }

    func testPhonesAndNarrowWindowsStayOneColumn() {
        // Portrait iPhones, and the narrow and half-width windows of an iPad.
        for width in [320.0, 375, 393, 440, 507, 678] {
            XCTAssertFalse(AdaptiveLayout.isWide(width), "\(width)")
        }
    }

    func testAnIPadInEitherOrientationIsWide() {
        // 11-inch portrait, the same beside its sidebar in landscape, 13-inch.
        for width in [834.0, 930, 1024, 1376] {
            XCTAssertTrue(AdaptiveLayout.isWide(width), "\(width)")
        }
    }

    func testAnEmptyPathShowsTheFirstPageBesideTheList() {
        XCTAssertEqual(SplitPath.selection([], fallback: Page.backup, exists: exists), .backup)
        XCTAssertEqual(SplitPath.detail([Page](), exists: exists), [])
    }

    func testTheHeadOfThePathIsTheRowAndTheRestIsPushedBesideIt() {
        let path: [Page] = [.backup, .exactTime]
        XCTAssertEqual(SplitPath.selection(path, fallback: .about, exists: exists), .backup)
        XCTAssertEqual(SplitPath.detail(path, exists: exists), [.exactTime])
    }

    func testAPageThatIsGoneFallsBackAndTakesWhatWasPushedOnItWithIt() {
        // An account removed while its page was open.
        let path: [Page] = [.account("removed"), .about]
        XCTAssertEqual(SplitPath.selection(path, fallback: .backup, exists: exists), .backup)
        XCTAssertEqual(SplitPath.detail(path, exists: exists), [])
    }
}
