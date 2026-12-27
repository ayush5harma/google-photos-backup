import Foundation
import PhotosBackupCore
import Testing

private let mib: Int64 = 1 << 20

@Suite struct SegmentedDownloadPlanTests {
    @Test func aFileIsSplitIntoUpToEightPartsOfAtLeastOneMebibyte() {
        #expect(SegmentedDownload.parts(of: 100) == [0..<100])
        #expect(SegmentedDownload.parts(of: 2 * mib - 1).count == 1)
        #expect(SegmentedDownload.parts(of: 2 * mib).count == 2)
        #expect(SegmentedDownload.parts(of: 3 * mib + 5).count == 3)
        #expect(SegmentedDownload.parts(of: 49 * mib).count == 8)
        #expect(SegmentedDownload.parts(of: 0).isEmpty)
        #expect(SegmentedDownload.parts(of: -1).isEmpty)
        for size in [1, 2 * mib, 5 * mib + 3, 49_000_001] as [Int64] {
            let parts = SegmentedDownload.parts(of: size)
            #expect(parts.first?.lowerBound == 0)
            #expect(parts.last?.upperBound == size)
            #expect(zip(parts, parts.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
            if parts.count > 1 { #expect(parts.allSatisfy { Int64($0.count) >= mib }) }
        }
    }

    @Test func onlyAPartialAnswerForTheBytesAskedAndTheFileListedIsWritten() {
        func answer(_ status: Int, _ range: String?) -> SegmentedDownload.Answer {
            SegmentedDownload.answer(status: status, contentRange: range, from: 100, size: 5000)
        }
        #expect(answer(206, "bytes 100-199/5000") == .part)
        #expect(answer(206, "bytes 101-199/5000") == .refused(retry: false))
        #expect(answer(206, "bytes 100-199/5001") == .refused(retry: false))
        #expect(answer(206, "items 100-199/5000") == .refused(retry: false))
        #expect(answer(206, "bytes */5000") == .refused(retry: false))
        #expect(answer(206, nil) == .refused(retry: false))
        // No ranges from this host, or it does not say how long the file is.
        #expect(answer(200, nil) == .oneStream)
        #expect(answer(206, "bytes 100-199/*") == .oneStream)
        // A server's own fault may pass; a refusal is not asked again.
        #expect(answer(500, nil) == .refused(retry: true))
        #expect(answer(503, nil) == .refused(retry: true))
        for status in [302, 403, 404, 416, 429] {
            #expect(answer(status, nil) == .refused(retry: false))
        }
    }

    @Test func aRecordIsUsedOnlyForTheSameFileAndWhatTheDiskHolds() throws {
        let sha = String(repeating: "ab", count: 32)
        let size = 2 * mib
        func resume(_ json: String, sha wanted: String = sha, size wantedSize: Int64 = size, onDisk: Int64 = size) -> [Int64]? {
            DownloadRecord.resume(Data(json.utf8), sha256: wanted, size: wantedSize, onDisk: onDisk)
        }
        func record(_ have: String, sha written: String = sha, size writtenSize: Int64 = size) -> String {
            #"{"sha256":"\#(written)","size":\#(writtenSize),"have":\#(have)}"#
        }

        let written = DownloadRecord(sha256: sha, size: size, have: [5, 7])
        #expect(try resume(String(decoding: JSONEncoder().encode(written), as: UTF8.self)) == [5, 7])
        #expect(resume(record("[5,7]"), sha: sha.uppercased()) == [5, 7])
        #expect(resume(record("[\(mib),0]"), onDisk: mib) == [mib, 0])

        #expect(resume(record("[5,7]", sha: String(repeating: "0", count: 64))) == nil, "another release")
        #expect(resume(record("[5,7]", size: size + 1)) == nil, "another size")
        #expect(resume(record("[-1,7]")) == nil, "a negative count")
        #expect(resume(record("[\(mib + 1),0]")) == nil, "more than the part holds")
        #expect(resume(record("[5]")) == nil, "too few parts")
        #expect(resume(record("[5,7,0]")) == nil, "too many parts")
        #expect(resume(record("[]")) == nil, "no parts")
        #expect(resume(record("[5,1e99]")) == nil)
        #expect(resume(record("[5,7.5]")) == nil)
        #expect(resume("{") == nil)
        #expect(resume("") == nil)
        #expect(resume(record("[11,0]"), onDisk: 10) == nil, "the file is shorter than the record says")
        #expect(resume(record("[0,5]"), onDisk: mib + 4) == nil)
        #expect(resume(record("[]", size: 0), size: 0) == nil)
        #expect(DownloadRecord.cap == 300 * mib, "also the most that is downloaded")
        let huge = DownloadRecord.cap + 1
        #expect(resume(record("[0,0,0,0,0,0,0,0]", size: huge), size: huge) == nil, "above the cap")
        #expect(resume(record("[5,7]") + String(repeating: " ", count: 5000)) == nil, "longer than any record written")
    }

    @Test func aPartWaitsLongerEachTimeAndGivesUpAfterFiveFailuresWithoutANewByte() {
        var retry = PartRetry(received: 0)
        let waits = (1...5).map { _ in retry.failed(received: 0) }
        #expect(waits == [1, 2, 4, 8, nil])
    }

    @Test func aByteReceivedByAnyPartStartsTheCountAgain() {
        var retry = PartRetry(received: 10)
        let stuck = (1...4).map { _ in retry.failed(received: 10) }
        #expect(stuck == [1, 2, 4, 8])
        let moved = retry.failed(received: 11)
        #expect(moved == 1)
        let again = (1...5).map { _ in retry.failed(received: 11) }
        #expect(again == [1, 2, 4, 8, nil])
    }

    @Test func progressOnlyRisesAndComesAFewTimesASecond() {
        var progress = DownloadProgress()
        let start = ContinuousClock.now
        let shown1 = progress.shows(10, at: start)
        #expect(shown1)
        let shown2 = progress.shows(20, at: start + .milliseconds(100))
        #expect(!shown2, "too soon")
        let shown3 = progress.shows(30, at: start + .milliseconds(250))
        #expect(shown3)
        let shown4 = progress.shows(30, at: start + .seconds(1))
        #expect(!shown4, "nothing new")
        let shown5 = progress.shows(5, at: start + .seconds(2))
        #expect(!shown5, "a second try that starts over")
        let shown6 = progress.shows(31, at: start + .seconds(3))
        #expect(shown6)
        let shown7 = progress.shows(100, at: start + .seconds(3), always: true)
        #expect(shown7)
        let shown8 = progress.shows(99, at: start + .seconds(9), always: true)
        #expect(!shown8)
    }
}
