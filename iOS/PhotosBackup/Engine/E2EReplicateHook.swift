#if DEBUG
import Foundation
import os
import PhotosBackupCore

/// PHOTOS_BACKUP_E2E_REPLICATE=1 (scripts/ios-e2e.sh): the Replicate engine
/// inside the app answers `version`, plans over two made-up snapshot files the
/// script put in <Application Support>/e2e-replicate, and is stopped part-way
/// through a second plan. No account, and none of the three makes a request.
extension E2EHooks {
    static func replicate(folder: URL = AppEnvironment.supportDirectory.appendingPathComponent("e2e-replicate", isDirectory: true)) async {
        let bridge = PythonReplicateBridge(workDirectory: folder.appendingPathComponent("work", isDirectory: true),
                                           log: folder.appendingPathComponent("replicate.log"))
        var events: [String] = []
        var versions: [String: Any] = [:]
        func record(_ event: BridgeEvent) {
            // The case's name only, such as "plan".
            events.append(String(String(describing: event).prefix { $0 != "(" }))
            if case let .version(protocolVersion, gpmc, python) = event {
                versions = ["protocol": protocolVersion, "gpmc": gpmc ?? "", "python": python ?? ""]
            }
        }
        func answer(_ code: Int32) -> [String: Any] {
            defer { events = [] }
            return ["code": Int(code), "events": events]
        }
        func plan(source: String, out: String) -> BridgeRequest {
            .replicatePlan(source: folder.appendingPathComponent(source), target: folder.appendingPathComponent("target.json"),
                           ledger: folder.appendingPathComponent("ledger.json"), out: folder.appendingPathComponent(out),
                           scopes: ReplicateScopes())
        }

        var result: [String: Any] = [:]
        do {
            var code = try await bridge.run(.version, onEvent: record)
            result["version"] = answer(code).merging(versions) { first, _ in first }
            code = try await bridge.run(plan(source: "source.json", out: "plan.json"), onEvent: record)
            result["plan"] = answer(code)

            // The source is a pipe nobody has written to, so the engine is
            // still reading it when the stop arrives.
            let pipe = folder.appendingPathComponent("slow.json")
            let content = try Data(contentsOf: folder.appendingPathComponent("source.json"))
            guard mkfifo(pipe.path, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
            let request = plan(source: "slow.json", out: "plan-stopped.json")
            let running = Task { try await bridge.run(request, onEvent: record) }
            try await Task.sleep(for: .seconds(1))
            bridge.terminate()
            Task.detached { try? FileHandle(forWritingTo: pipe).write(contentsOf: content) }
            code = try await running.value
            result["stop"] = answer(code)
        } catch {
            result["error"] = error.localizedDescription
        }
        try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
            .write(to: folder.appendingPathComponent("result.json"), options: .atomic)
        // Also the script's proof that the system log it reads is this app's.
        Logger(subsystem: AppEnvironment.bundleID, category: "e2e").notice("E2E replicate finished")
    }
}
#endif
