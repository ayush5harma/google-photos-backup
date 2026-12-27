import Foundation
import Testing
@testable import PhotosBackupCore

/// The history is one JSON array, so one record a reader cannot decode loses
/// it all: RecordStore sets the file aside and starts empty.
@Suite struct RunRecordCodingTests {
    /// RunTrigger as main had it on 2026-12-28, before "shortcut".
    private enum OldTrigger: String, Decodable {
        case launch, timer, libraryChange, wake, conditions
        case manual, picker, albumSelected, signIn, automation, retry, schedule, background
    }

    private struct OldRecord: Decodable { let trigger: OldTrigger }

    @Test func anOlderBuildCanStillReadAShortcutRun() throws {
        let data = try JSONEncoder().encode([RunRecord(kind: .photos, trigger: .shortcut)])
        #expect(try JSONDecoder().decode([OldRecord].self, from: data).map(\.trigger) == [.automation])
    }

    @Test(arguments: RunTrigger.allCases)
    func everyTriggerReadsBackAsItself(trigger: RunTrigger) throws {
        let record = RunRecord(kind: .photos, trigger: trigger, finishedAt: .now, uploaded: 2, existing: 1, failed: 3,
                               bytes: 4, outcome: .failed("x"), conditions: "Wi-Fi", account: "a")
        let read = try JSONDecoder().decode(RunRecord.self, from: JSONEncoder().encode(record))
        #expect(read == record)
    }

    @Test func aTriggerFromANewerBuildDoesNotLoseTheHistory() throws {
        var json = String(decoding: try JSONEncoder().encode([RunRecord(kind: .photos, trigger: .manual)]), as: UTF8.self)
        json = json.replacingOccurrences(of: "\"manual\"", with: "\"somethingNew\"")
        #expect(try JSONDecoder().decode([RunRecord].self, from: Data(json.utf8)).map(\.trigger) == [.automation])
    }
}
