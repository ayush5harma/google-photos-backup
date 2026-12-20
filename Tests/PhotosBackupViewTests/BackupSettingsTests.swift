import Foundation
@testable import PhotosBackup
import PhotosBackupCore
import XCTest

/// Settings saved before "Choose parallel uploads automatically" existed:
/// the old default of 2 (stored for everyone who never touched it) becomes
/// Automatic, a number someone chose stays theirs.
final class BackupSettingsTests: XCTestCase {
    private func decode(_ json: String) throws -> BackupSettings {
        try JSONDecoder().decode(BackupSettings.self, from: Data(json.utf8))
    }

    func testTheOldDefaultBecomesAutomatic() throws {
        let settings = try decode(#"{"threads": 2}"#)
        XCTAssertTrue(settings.threadsAutomatic)
        XCTAssertEqual(settings.parallelUploadCap, UploadParallelism.automaticCap)
        XCTAssertTrue(try decode("{}").threadsAutomatic)
    }

    func testAChosenNumberStaysChosen() throws {
        for threads in [1, 3, 8, 16, 32] {
            let settings = try decode(#"{"threads": \#(threads)}"#)
            XCTAssertFalse(settings.threadsAutomatic, "\(threads)")
            XCTAssertEqual(settings.parallelUploadCap, threads)
        }
    }

    func testTheChosenNumberIsClampedToTheBridgesThirtyTwo() throws {
        XCTAssertEqual(BackupSettings.threadRange, 1...32)
        XCTAssertEqual(try decode(#"{"threads": 32}"#).threads, 32)
        XCTAssertEqual(try decode(#"{"threads": 33}"#).threads, 32)
        XCTAssertEqual(try decode(#"{"threads": 40}"#).threads, 32)
        XCTAssertEqual(try decode(#"{"threads": 0}"#).threads, 1)
    }

    func testTheChoiceRoundTrips() throws {
        var settings = BackupSettings()
        settings.threadsAutomatic = false
        settings.threads = 2
        let again = try JSONDecoder().decode(BackupSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(again.threadsAutomatic)
        XCTAssertEqual(again.parallelUploadCap, 2)
        XCTAssertEqual(BackupSettings().quality, .original)
    }

    func testTheReplicateReferenceIsAnOptionalAddition() throws {
        // Settings saved before Replicate have no such key and still decode.
        XCTAssertNil(try decode(#"{"threads": 4}"#).replicateReference)
        XCTAssertNil(BackupSettings().replicateReference)
        var settings = BackupSettings()
        settings.replicateReference = "jane@example.com"
        let again = try JSONDecoder().decode(BackupSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(again.replicateReference, "jane@example.com")
    }

    func testTheReplicateTargetSwitchesAreAnOptionalAdditionWithEveryAccountOn() throws {
        XCTAssertEqual(try decode(#"{"threads": 4}"#).replicateTargetsOff, [])
        var settings = BackupSettings()
        settings.replicateTargetsOff = ["sam@example.com"]
        let again = try JSONDecoder().decode(BackupSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(again.replicateTargetsOff, ["sam@example.com"])
    }
}
