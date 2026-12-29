import Foundation
import Testing
@testable import PhotosBackupCore

/// The speed of a run's uploads, all of them together. What Overview says
/// with it: RunWordingTests.
@Suite struct UplinkMeterTests {
    @Test func theSpeedIsOfAllUploadsTogether() {
        let meter = UplinkMeter()
        let start = Date(timeIntervalSince1970: 1_000_000)
        meter.sent("a", total: 0 + 1, at: start)
        meter.sent("b", total: 500_000, at: start.addingTimeInterval(5))
        meter.sent("a", total: 500_001, at: start.addingTimeInterval(10))
        #expect(meter.bytesPerSecond(at: start.addingTimeInterval(10)) == 100_000)
    }

    @Test func everyUploadThroughTheTimedClientIsMetered() async throws {
        let meter = UplinkMeter()
        let fake = FakeUploader()
        await fake.set { $0.reportsSent = [300, 1000] }
        let client = TimedUploader(fake, timer: RunTimer(), meter: meter)
        let item = Staged.item("A.JPG")
        _ = try await client.upload(file: item.file, fileName: item.fileName, sha1: item.sha1,
                                    timestamp: item.timestamp, progress: nil)
        _ = try await client.upload(file: item.file, fileName: item.fileName, sha1: item.sha1,
                                    timestamp: item.timestamp, progress: nil)
        #expect(meter.bytesSent == 2000)
    }
}
