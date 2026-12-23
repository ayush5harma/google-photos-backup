import Foundation
import Testing
@testable import PhotosBackupCore

private func event(_ json: String) throws -> BridgeEvent {
    try BridgeEvent.decode(Data(json.utf8))
}

private func object(_ request: BridgeRequest) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: request.encoded()) as? [String: Any])
}

@Suite struct ReplicateRequestTests {
    @Test func snapshotCarriesTheCredentialAndWhereToWrite() throws {
        let json = try object(.snapshot("auth-ref", out: URL(fileURLWithPath: "/abs/snapshot.json")))
        #expect(Set(json.keys) == ["command", "auth_data", "out", "timeout"])
        #expect(json["command"] as? String == "snapshot")
        #expect(json["auth_data"] as? String == "auth-ref")
        #expect(json["out"] as? String == "/abs/snapshot.json")
        #expect(json["timeout"] as? Int == 60)
    }

    @Test func planNeedsNoCredential() throws {
        let json = try object(.replicatePlan(source: URL(fileURLWithPath: "/abs/source.json"), target: URL(fileURLWithPath: "/abs/target.json"),
                                             ledger: URL(fileURLWithPath: "/abs/ledger.json"), out: URL(fileURLWithPath: "/abs/plan.json"),
                                             scopes: ReplicateScopes()))
        #expect(Set(json.keys) == ["command", "source", "target", "ledger", "out", "scopes"])
        #expect(json["command"] as? String == "replicate-plan")
        #expect(json["source"] as? String == "/abs/source.json")
        #expect(json["target"] as? String == "/abs/target.json")
        #expect(json["ledger"] as? String == "/abs/ledger.json")
        #expect(json["out"] as? String == "/abs/plan.json")
        let scopes = try #require(json["scopes"] as? [String: Bool])
        #expect(scopes == ["photos": true, "albums": true, "archive": true, "favourites": true, "removals": true])
    }

    @Test func aScopeSwitchedOffIsSentAsFalse() throws {
        let json = try object(.replicatePlan(source: URL(fileURLWithPath: "/s"), target: URL(fileURLWithPath: "/t"), ledger: URL(fileURLWithPath: "/l"),
                                             out: URL(fileURLWithPath: "/o"), scopes: ReplicateScopes(removals: false)))
        #expect((json["scopes"] as? [String: Bool])?["removals"] == false)
    }

    @Test func applyCarriesBothCredentialsAndTheConfirmation() throws {
        let request = BridgeRequest.replicateApply("auth-target", sourceAuthData: "auth-source", plan: URL(fileURLWithPath: "/abs/plan.json"),
                                                   source: URL(fileURLWithPath: "/abs/source.json"), target: URL(fileURLWithPath: "/abs/target.json"),
                                                   ledger: URL(fileURLWithPath: "/abs/ledger.json"), workDir: URL(fileURLWithPath: "/abs/tmp"),
                                                   threads: 8, confirmRemovals: false)
        let json = try object(request)
        #expect(Set(json.keys) == ["command", "auth_data", "source_auth_data", "plan", "source", "target", "ledger", "work_dir", "threads",
                                   "confirm_removals", "allow_title_fills", "max_temp_bytes", "timeout"])
        #expect(json["command"] as? String == "replicate-apply")
        #expect(json["auth_data"] as? String == "auth-target")
        #expect(json["source_auth_data"] as? String == "auth-source")
        #expect(json["plan"] as? String == "/abs/plan.json")
        #expect(json["work_dir"] as? String == "/abs/tmp")
        #expect(json["threads"] as? Int == 8)
        #expect(json["confirm_removals"] as? Bool == false)
        // Sent explicitly, so a bridge default can never decide it for the app.
        #expect(json["allow_title_fills"] as? Bool == false)
        #expect(json["max_temp_bytes"] as? Int64 == 2_147_483_648)
        #expect(json["timeout"] as? Int == 60)
    }

    @Test func applyAllowsTitleFillsOnlyWhenAsked() throws {
        let request = BridgeRequest.replicateApply("t", sourceAuthData: "s", plan: URL(fileURLWithPath: "/p"), source: URL(fileURLWithPath: "/s"),
                                                   target: URL(fileURLWithPath: "/t"), ledger: URL(fileURLWithPath: "/l"), workDir: URL(fileURLWithPath: "/w"),
                                                   threads: 1, confirmRemovals: false, allowTitleFills: true)
        #expect(try object(request)["allow_title_fills"] as? Bool == true)
    }

    @Test func oldRequestsGainNoKeys() throws {
        let json = try object(.checkAuth("auth"))
        #expect(Set(json.keys) == ["command", "auth_data"])
    }
}

@Suite struct ReplicateEventTests {
    // Each line is the contract's event with the example values of its fields.
    @Test func decodesEveryNewEvent() throws {
        #expect(try event(#"{"type":"snapshot_progress","v":1,"pages":3,"items":1200}"#) == .snapshotProgress(pages: 3, items: 1200))

        var report = SnapshotReport()
        report.items = 28334; report.albums = 203; report.entries = 81659; report.archived = 6412; report.favourites = 5
        report.trashed = 2; report.untitled = 1; report.unhashed = 4; report.complete = true; report.quotaBytes = 5_000_000
        #expect(try event(#"{"type":"snapshot","v":1,"items":28334,"albums":203,"entries":81659,"archived":6412,"favourites":5,"trashed":2,"untitled":1,"unhashed":4,"complete":true,"quota_bytes":5000000}"#)
            == .snapshot(report))

        var summary = ReplicatePlanSummary()
        summary.copy = 1; summary.copyBytes = 123; summary.albumsFill = 1; summary.albumAdds = 1; summary.archive = 1
        summary.trash = 1; summary.albumRemovals = 1
        var skipped = ReplicatePlanSkipped()
        skipped.targetTrashed = 2
        #expect(try event(#"{"type":"plan","v":1,"summary":{"copy":1,"copy_bytes":123,"albums_create":0,"albums_fill":1,"album_adds":1,"archive":1,"favourite":0,"trash":1,"album_removals":1},"skipped":{"target_trashed":2,"untitled_albums":0,"unhashed":0},"alarm":true,"path":"/abs/plan.json"}"#)
            == .plan(summary: summary, skipped: skipped, alarm: true, path: "/abs/plan.json", held: ReplicatePlanHeld()))

        #expect(try event(#"{"type":"replicate_progress","v":1,"phase":"copy","done":4,"total":10,"bytes_down":4096,"bytes_up":2048}"#)
            == .replicateProgress(phase: .copy, done: 4, total: 10, bytesDown: 4096, bytesUp: 2048))
        for (name, phase) in [("albums", ReplicatePhase.albums), ("archive", .archive), ("favourite", .favourite), ("removals", .removals)] {
            #expect(try event(#"{"type":"replicate_progress","v":1,"phase":"\#(name)","done":1,"total":2,"bytes_down":0,"bytes_up":0}"#)
                == .replicateProgress(phase: phase, done: 1, total: 2, bytesDown: 0, bytesUp: 0))
        }

        #expect(try event(#"{"type":"replicate_item","v":1,"dedup":"abc","media_key":"k","status":"uploaded"}"#)
            == .replicateItem(dedup: "abc", mediaKey: "k", existing: false))
        #expect(try event(#"{"type":"replicate_item","v":1,"dedup":"abc","media_key":"k","status":"existing"}"#)
            == .replicateItem(dedup: "abc", mediaKey: "k", existing: true))
        #expect(try event(#"{"type":"replicate_item_failed","v":1,"dedup":"abc","name":"IMG_1.HEIC","message":"503","retryable":true}"#)
            == .replicateItemFailed(dedup: "abc", name: "IMG_1.HEIC", message: "503", retryable: true))
        #expect(try event(#"{"type":"replicate_album","v":1,"source":"s1","target":"t1","title":"Trip","created":true,"added":12}"#)
            == .replicateAlbum(source: "s1", target: "t1", title: "Trip", created: true, added: 12))

        #expect(try event(#"{"type":"replicate_album_failed","v":1,"source":"s1","title":"Trip","message":"400 Bad Request","retryable":false}"#)
            == .replicateAlbumFailed(source: "s1", title: "Trip", message: "400 Bad Request", retryable: false))

        var totals = ReplicateTotals()
        totals.albumsFailed = 1
        totals.copied = 9; totals.existing = 1; totals.failed = 2; totals.albumsCreated = 1; totals.albumsFilled = 3; totals.albumAdds = 30
        totals.archived = 4; totals.unarchived = 1; totals.favourited = 2; totals.unfavourited = 0; totals.trashed = 5
        totals.removalsUnconfirmed = 0; totals.albumRemovalsUnsupported = 6
        #expect(try event(#"{"type":"replicate_done","v":1,"copied":9,"existing":1,"failed":2,"albums_created":1,"albums_filled":3,"albums_failed":1,"album_adds":30,"archived":4,"unarchived":1,"favourited":2,"unfavourited":0,"trashed":5,"removals_unconfirmed":0,"album_removals_unsupported":6}"#)
            == .replicateDone(totals))
    }

    @Test func toleratesMissingAndNewFields() throws {
        #expect(try event(#"{"type":"plan","v":1,"path":"/p","future":1}"#)
            == .plan(summary: ReplicatePlanSummary(), skipped: ReplicatePlanSkipped(), alarm: false, path: "/p", held: ReplicatePlanHeld()))
        #expect(try event(#"{"type":"replicate_progress","v":1,"phase":"teleport"}"#)
            == .replicateProgress(phase: .unknown, done: 0, total: 0, bytesDown: 0, bytesUp: 0))
        #expect(try event(#"{"type":"replicate_item_failed","v":1,"dedup":"abc","message":"x"}"#)
            == .replicateItemFailed(dedup: "abc", name: nil, message: "x", retryable: nil))
        #expect(try event(#"{"type":"replicate_album_failed","v":1,"source":"s1"}"#)
            == .replicateAlbumFailed(source: "s1", title: nil, message: "adding to the album failed", retryable: nil))
        // A bridge older than the albums_failed counter leaves it at zero.
        #expect(try event(#"{"type":"replicate_done","v":1,"copied":2,"something_new":9}"#).isDone(copied: 2))
        let snapshot = try event(#"{"type":"snapshot","v":1,"items":3}"#)
        if case let .snapshot(report) = snapshot { #expect(report.items == 3 && !report.complete) } else { Issue.record("not a snapshot") }
    }

    // Fields the bridge added after the contract was first written; an older bridge omits all of them.
    @Test func decodesTheLockedUndecodedHeldAndAdoptedFields() throws {
        let snapshot = try event(#"{"type":"snapshot","v":1,"items":5,"locked":7,"undecoded":2,"complete":false,"account":"opaque"}"#)
        guard case let .snapshot(report) = snapshot else { Issue.record("not a snapshot"); return }
        #expect(report.locked == 7)
        #expect(report.undecoded == 2)
        #expect(!report.complete)

        let plan = try event(#"{"type":"plan","v":1,"path":"/p","summary":{},"skipped":{"locked":3},"alarm":false,"held":{"removals":"source_incomplete","album_create":"target_untitled"},"source_account":"a","target_account":"b"}"#)
        guard case let .plan(_, skipped, _, _, held) = plan else { Issue.record("not a plan"); return }
        #expect(skipped.locked == 3)
        #expect(held == ReplicatePlanHeld(removals: .sourceIncomplete, albumCreate: .targetUntitled))
        #expect(!held.isEmpty)

        for (text, expected) in [("target_incomplete", ReplicatePlanHeld.AlbumCreate.targetIncomplete), ("a_reason_from_the_future", .other)] {
            guard case let .plan(_, _, _, _, held) = try event(#"{"type":"plan","v":1,"path":"/p","held":{"removals":null,"album_create":"\#(text)"}}"#)
            else { Issue.record("not a plan"); return }
            #expect(held.albumCreate == expected)
            #expect(held.removals == nil)
        }
        guard case let .plan(_, _, _, _, none) = try event(#"{"type":"plan","v":1,"path":"/p","held":{"removals":null,"album_create":null}}"#)
        else { Issue.record("not a plan"); return }
        #expect(none.isEmpty)

        let done = try event(#"{"type":"replicate_done","v":1,"copied":1,"albums_adopted":2,"removals_still_in_reference":4}"#)
        guard case let .replicateDone(totals) = done else { Issue.record("not done"); return }
        #expect(totals.albumsAdopted == 2)
        #expect(totals.removalsStillInReference == 4)
        guard case let .replicateDone(older) = try event(#"{"type":"replicate_done","v":1,"copied":1}"#) else { Issue.record("not done"); return }
        #expect(older.removalsUnchecked == 0)
        guard case let .replicateDone(unchecked) = try event(#"{"type":"replicate_done","v":1,"removals_unchecked":3}"#) else { Issue.record("not done"); return }
        #expect(unchecked.removalsUnchecked == 3)
        #expect(try event(#"{"type":"replicate_album","v":1,"source":"s1","target":"t1","title":"Trip","created":false,"added":2,"adopted":true}"#)
            == .replicateAlbum(source: "s1", target: "t1", title: "Trip", created: false, added: 2, adopted: true))
    }

    @Test func theTitleMatchGateFieldsDecode() throws {
        guard case let .snapshot(report) = try event(#"{"type":"snapshot","v":1,"items":3,"complete":true,"shared_albums":2}"#) else { Issue.record("not a snapshot"); return }
        #expect(report.sharedAlbums == 2)
        guard case let .snapshot(older) = try event(#"{"type":"snapshot","v":1,"items":3}"#) else { Issue.record("not a snapshot"); return }
        #expect(older.sharedAlbums == 0)
        guard case let .plan(summary, _, _, _, _) = try event(#"{"type":"plan","v":1,"summary":{"albums_fill":3,"title_fills":2,"title_fill_adds":9,"albums_held_shared":1},"skipped":{},"alarm":false,"path":"/p"}"#)
        else { Issue.record("not a plan"); return }
        #expect(summary.titleFills == 2)
        #expect(summary.titleFillAdds == 9)
        #expect(summary.albumsHeldShared == 1)
        #expect(try event(#"{"type":"replicate_album","v":1,"source":"s1","target":"t1","title":"Trip","created":false,"added":2,"matched":"title"}"#)
            == .replicateAlbum(source: "s1", target: "t1", title: "Trip", created: false, added: 2, matched: .title))
        #expect(try event(#"{"type":"replicate_album","v":1,"source":"s1","target":"t1","created":true,"added":2,"matched":"something newer"}"#)
            == .replicateAlbum(source: "s1", target: "t1", title: nil, created: true, added: 2, matched: .title))
        guard case let .replicateDone(totals) = try event(#"{"type":"replicate_done","v":1,"title_fills_unconfirmed":2,"flags_failed":5}"#) else { Issue.record("not done"); return }
        #expect(totals.titleFillsUnconfirmed == 2)
        #expect(totals.flagsFailed == 5)
        guard case let .replicateDone(older) = try event(#"{"type":"replicate_done","v":1,"copied":1}"#) else { Issue.record("not done"); return }
        #expect(older.titleFillsUnconfirmed == 0 && older.flagsFailed == 0)
        #expect(try event(#"{"type":"replicate_flag_failed","v":1,"dedup":"d1","name":"a.jpg","message":"refused","retryable":false}"#)
            == .replicateFlagFailed(dedup: "d1", name: "a.jpg", count: 1, message: "refused", retryable: false))
        // A whole refused batch is one line: no dedup, a count.
        #expect(try event(#"{"type":"replicate_flag_failed","v":1,"dedup":null,"name":"","count":7,"message":"refused","retryable":true}"#)
            == .replicateFlagFailed(dedup: nil, name: "", count: 7, message: "refused", retryable: true))
        #expect(try event(#"{"type":"replicate_flag_failed","v":1,"dedup":"d1"}"#)
            == .replicateFlagFailed(dedup: "d1", name: nil, count: 1, message: "changing the flag failed", retryable: nil))
    }

    @Test func unreadableRowsDecodeAndAreOptional() throws {
        guard case let .snapshot(report) = try event(#"{"type":"snapshot","v":1,"items":9,"complete":true,"unreadable":4}"#) else { Issue.record("not a snapshot"); return }
        #expect(report.unreadable == 4)
        guard case let .snapshot(older) = try event(#"{"type":"snapshot","v":1,"items":9,"complete":true}"#) else { Issue.record("not a snapshot"); return }
        #expect(older.unreadable == 0)
        guard case let .plan(_, skipped, _, _, _) = try event(#"{"type":"plan","v":1,"summary":{},"skipped":{"locked":2,"unreadable":5},"alarm":false,"path":"/p"}"#)
        else { Issue.record("not a plan"); return }
        #expect(skipped.unreadable == 5 && skipped.locked == 2)
        guard case let .plan(_, none, _, _, _) = try event(#"{"type":"plan","v":1,"summary":{},"skipped":{},"alarm":false,"path":"/p"}"#)
        else { Issue.record("not a plan"); return }
        #expect(none.unreadable == 0)
    }

    @Test func rejectsReplicateLinesWithoutTheirIdentity() {
        #expect(throws: BridgeEvent.DecodingError.self) { try event(#"{"type":"plan","v":1}"#) }
        #expect(throws: BridgeEvent.DecodingError.self) { try event(#"{"type":"replicate_item","v":1,"dedup":"abc"}"#) }
        #expect(throws: BridgeEvent.DecodingError.self) { try event(#"{"type":"replicate_item_failed","v":1}"#) }
        #expect(throws: BridgeEvent.DecodingError.self) { try event(#"{"type":"replicate_album","v":1}"#) }
        #expect(throws: BridgeEvent.DecodingError.self) { try event(#"{"type":"replicate_album_failed","v":1}"#) }
    }

    @Test func theOlderEventsStillDecode() throws {
        #expect(try event(#"{"type":"done","v":1,"uploaded":1,"existing":1,"failed":0}"#) == .done(uploaded: 1, existing: 1, failed: 0))
        #expect(try event(#"{"type":"item","v":1,"id":"A","media_key":"k","status":"existing"}"#) == .item(id: "A", mediaKey: "k", existing: true))
        #expect(try event(#"{"type":"fatal","v":1,"kind":"rate_limit","message":"429"}"#) == .fatal(kind: .rateLimit, message: "429"))
        #expect(try event(#"{"type":"served","v":1,"code":0}"#) == .served(code: 0))
        #expect(try event(#"{"type":"stopped","v":1}"#) == .stopped)
        #expect(try event(#"{"type":"hello","v":2}"#) == .unknown(type: "hello"))
    }
}

private extension BridgeEvent {
    func isDone(copied: Int) -> Bool {
        if case let .replicateDone(totals) = self { totals.copied == copied } else { false }
    }
}

@Suite struct ReplicatePlanFileTests {
    // The example plan of docs/REPLICATE.md, with the fields the app does not read left in.
    static let example = #"""
    {"v": 1, "source_taken_at": "2026-12-20T01:02:03Z", "target_taken_at": "2026-12-20T01:05:03Z",
     "copy": [{"dedup": "d1", "key": "k1", "name": "IMG_1.HEIC", "size": 123, "time": 1700000000000, "album_only": false}],
     "albums": [{"source": "a1", "title": "Trip", "target": "a2", "add": ["d1"], "partial": false}],
     "archive": {"set": ["d1"], "clear": ["d9"]},
     "favourite": {"set": [], "clear": []},
     "removals": {"trash": [{"dedup": "d2", "name": "IMG_2.HEIC"}],
                  "album": [{"source": "a1", "target": "a2", "title": "Trip", "dedup": "d3", "name": "IMG_3.HEIC"}],
                  "albums_deleted": ["Old trip"], "alarm": false},
     "skipped": {"target_trashed": 0, "untitled_albums": 0, "unhashed": 0},
     "summary": {"copy": 1, "copy_bytes": 123, "albums_create": 0, "albums_fill": 1, "album_adds": 1,
                 "archive": 1, "favourite": 0, "trash": 1, "album_removals": 1}}
    """#

    @Test func readsTheContractExample() throws {
        let plan = try JSONDecoder().decode(ReplicatePlanFile.self, from: Data(Self.example.utf8))
        #expect(plan.summary.copy == 1)
        #expect(plan.summary.copyBytes == 123)
        #expect(plan.summary.albumsFill == 1 && plan.summary.albumsCreate == 0)
        #expect(plan.summary.trash == 1 && plan.summary.albumRemovals == 1)
        #expect(plan.skipped == ReplicatePlanSkipped())
        #expect(plan.removals.trash == [.init(dedup: "d2", name: "IMG_2.HEIC")])
        #expect(plan.removals.album == [.init(source: "a1", target: "a2", title: "Trip", dedup: "d3", name: "IMG_3.HEIC")])
        #expect(plan.removals.albumsDeleted == ["Old trip"])
        #expect(plan.removals.alarm == false)
        #expect(!plan.summary.isEmpty)
    }

    @Test func aPlanWithNoRemovalsKeyHasNone() throws {
        let plan = try JSONDecoder().decode(ReplicatePlanFile.self, from: Data(#"{"v":1,"summary":{"copy":2}}"#.utf8))
        #expect(plan.removals == ReplicateRemovals())
        #expect(plan.summary.copy == 2)
    }

    @Test func anEmptySummaryIsNothingToDo() {
        #expect(ReplicatePlanSummary().isEmpty)
    }
}

@Suite struct ReplicateTotalsSumTests {
    /// Every counter, by reflection, so a counter added later and left out of `add` fails here.
    @Test func addingTwoTotalsAddsEveryCounter() {
        func all(_ value: Int) -> ReplicateTotals {
            var totals = ReplicateTotals()
            for key in Mirror(reflecting: totals).children.compactMap(\.label) {
                switch key {
                case "copied": totals.copied = value
                case "existing": totals.existing = value
                case "failed": totals.failed = value
                case "albumsCreated": totals.albumsCreated = value
                case "albumsFilled": totals.albumsFilled = value
                case "albumsFailed": totals.albumsFailed = value
                case "albumsAdopted": totals.albumsAdopted = value
                case "albumAdds": totals.albumAdds = value
                case "archived": totals.archived = value
                case "unarchived": totals.unarchived = value
                case "favourited": totals.favourited = value
                case "unfavourited": totals.unfavourited = value
                case "trashed": totals.trashed = value
                case "removalsUnconfirmed": totals.removalsUnconfirmed = value
                case "albumRemovalsUnsupported": totals.albumRemovalsUnsupported = value
                case "removalsStillInReference": totals.removalsStillInReference = value
                case "removalsUnchecked": totals.removalsUnchecked = value
                case "titleFillsUnconfirmed": totals.titleFillsUnconfirmed = value
                case "flagsFailed": totals.flagsFailed = value
                default: Issue.record("a counter this test does not set: \(key)")
                }
            }
            return totals
        }
        var sum = all(1)
        sum.add(all(2))
        #expect(sum == all(3))
        let counters = Mirror(reflecting: sum).children.count
        #expect(counters == 19)
    }
}

@Suite struct BridgeExitStatusTests {
    @Test func anExitStatusWithoutAFatalLineNamesItsKind() {
        #expect(BridgeProtocol.fatalKind(forExit: 2) == .auth)
        #expect(BridgeProtocol.fatalKind(forExit: 3) == .network)
        #expect(BridgeProtocol.fatalKind(forExit: 4) == .request)
        #expect(BridgeProtocol.fatalKind(forExit: 6) == .rateLimit)
        #expect(BridgeProtocol.fatalKind(forExit: 1) == nil)
        #expect(BridgeProtocol.fatalKind(forExit: 0) == nil)
        #expect(BridgeProtocol.fatalKind(forExit: BridgeProtocol.stoppedStatus) == nil)
    }
}

@Suite struct ReplicatePlanAlbumTests {
    @Test func theAlbumsOfAPlanFileAreListedByTitleWithTheirCounts() throws {
        let json = #"""
        {"summary":{},"albums":[
          {"source":"s1","title":"Trip","target":null,"add":["d1","d2","d3"],"partial":false},
          {"source":"s2","title":"Family","target":"t2","add":["d4"],"partial":true},
          {"source":"s3","title":"Nothing to add","target":"t3","add":[],"partial":false},
          {"source":"s4","title":"Trip","target":"t4","add":["d5","d6"],"partial":false}]}
        """#
        let file = try JSONDecoder().decode(ReplicatePlanFile.self, from: Data(json.utf8))
        // The entry that adds nothing is not listed; two albums may share a title.
        #expect(file.albums == [ReplicatePlanAlbum(title: "Trip", creates: true, adds: 3),
                                ReplicatePlanAlbum(title: "Family", creates: false, adds: 1, target: "t2"),
                                ReplicatePlanAlbum(title: "Trip", creates: false, adds: 2, target: "t4")])
    }

    @Test func theMatchAndTheHoldOfAnAlbumEntryDecode() throws {
        let json = #"""
        {"summary":{},"albums":[
          {"source":"s1","title":"New","target":null,"matched":"new","held":null,"add":["d1"]},
          {"source":"s2","title":"Paired","target":"t2","matched":"ledger","held":null,"add":["d2"]},
          {"source":"s3","title":"By title","target":"t3","matched":"title","held":null,"add":["d3","d4"]},
          {"source":"s4","title":"Shared","target":"t4","matched":"ledger","held":"target_shared","add":[],"would_add":7},
          {"source":"s5","title":"Odd","target":"t5","matched":"title","held":"something newer","add":[],"would_add":2}]}
        """#
        let file = try JSONDecoder().decode(ReplicatePlanFile.self, from: Data(json.utf8))
        #expect(file.albums.map(\.matched) == [.new, .ledger, .title, .ledger, .title])
        #expect(file.albums.map(\.target) == [nil, "t2", "t3", "t4", "t5"])
        // A held entry adds nothing, so it is kept for the page on the strength of its hold.
        #expect(file.albums.map(\.held) == [nil, nil, nil, .targetShared, .other])
        #expect(file.albums[3].wouldAdd == 7 && file.albums[3].adds == 0)
        #expect(file.albums.map(\.creates) == [true, false, false, false, false])
    }

    @Test func anAlbumHeldBecauseAnUntitledAlbumMayBeTheSameOneDecodes() throws {
        let json = #"""
        {"summary":{},"albums":[
          {"source":"s1","title":"Winter","target":null,"add":[],"partial":false,"matched":"new","held":"target_untitled","would_add":7},
          {"source":"s2","title":"Spring","target":null,"matched":"new","held":null,"add":["d1"]}]}
        """#
        let file = try JSONDecoder().decode(ReplicatePlanFile.self, from: Data(json.utf8))
        // Kept for the page on the strength of its hold, though it adds nothing; it is not an album to create.
        #expect(file.albums.map(\.title) == ["Winter", "Spring"])
        #expect(file.albums.map(\.held) == [.targetUntitled, nil])
        #expect(file.albums[0].wouldAdd == 7 && file.albums[0].adds == 0)
        #expect(file.albums[0].creates && file.albums[0].matched == .new)
        // It survives the round trip the controller's tests and snapshots rely on.
        let again = try JSONDecoder().decode(ReplicatePlanFile.self, from: JSONEncoder().encode(file))
        #expect(again.albums.map(\.held) == [.targetUntitled, nil])
    }

    @Test func anUnknownHoldOfAPlanEntryIsStillHeldNeverNotHeld() throws {
        let json = #"{"albums":[{"source":"s","title":"Odd","target":null,"matched":"new","held":"a_reason_from_the_future","add":[],"would_add":4}]}"#
        let albums = try JSONDecoder().decode(ReplicatePlanFile.self, from: Data(json.utf8)).albums
        #expect(albums.map(\.held) == [.other], "kept, and held: an entry the bridge held is never read as one to create")
        #expect(albums.first?.wouldAdd == 4)
    }

    @Test func aReplicateAlbumEventCanCarryTheUntitledHold() throws {
        #expect(try event(#"{"type":"replicate_album","v":1,"source":"s","target":"","created":false,"added":0,"matched":"new","held":"target_untitled"}"#)
            == .replicateAlbum(source: "s", target: "", title: nil, created: false, added: 0, matched: .new, held: .targetUntitled))
        #expect(try event(#"{"type":"replicate_album","v":1,"source":"s","target":"t","created":false,"added":0,"held":"from_the_future"}"#)
            == .replicateAlbum(source: "s", target: "t", title: nil, created: false, added: 0, held: .other))
    }

    @Test func theUntitledHoldCountOfThePlanSummaryDecodesAndDefaultsToZero() throws {
        guard case let .plan(summary, _, _, _, _) = try event(#"{"type":"plan","v":1,"summary":{"albums_create":2,"albums_held_untitled":3},"skipped":{},"alarm":false,"path":"/p"}"#)
        else { Issue.record("not a plan"); return }
        #expect(summary.albumsHeldUntitled == 3)
        #expect(summary.albumsCreate == 2)
        guard case let .plan(older, _, _, _, _) = try event(#"{"type":"plan","v":1,"summary":{"albums_create":2},"skipped":{},"alarm":false,"path":"/p"}"#)
        else { Issue.record("not a plan"); return }
        #expect(older.albumsHeldUntitled == 0)
        // Held albums are work deliberately not done: a plan with nothing else is still empty.
        var onlyHeld = ReplicatePlanSummary()
        onlyHeld.albumsHeldUntitled = 3; onlyHeld.albumsHeldShared = 1
        #expect(onlyHeld.isEmpty)
    }

    @Test func anEntryWithoutAMatchIsTreatedAsTitleMatchedAsTheBridgeDoes() throws {
        let json = #"{"albums":[{"source":"s","title":"Old","target":"t","add":["d"]},{"source":"s2","title":"New","target":null,"add":["d"]}]}"#
        let albums = try JSONDecoder().decode(ReplicatePlanFile.self, from: Data(json.utf8)).albums
        #expect(albums.map(\.matched) == [.title, .new])
    }

    @Test func anUnknownMatchValueOfAPlanEntryIsTreatedAsTitleMatched() throws {
        let json = #"{"albums":[{"source":"s","title":"Odd","target":"t","matched":"paired-by-magic","add":["d"]}]}"#
        let albums = try JSONDecoder().decode(ReplicatePlanFile.self, from: Data(json.utf8)).albums
        #expect(albums.map(\.matched) == [.title], "a value this build does not know can never read as a pairing the owner already agreed to")
        #expect(albums.map(\.creates) == [false])
    }

    @Test func aReplicateAlbumEventCarriesWhyItWasNotFilled() throws {
        #expect(try event(#"{"type":"replicate_album","v":1,"source":"s","target":"t","created":false,"added":0,"matched":"title","held":"title_unconfirmed"}"#)
            == .replicateAlbum(source: "s", target: "t", title: nil, created: false, added: 0, matched: .title, held: .titleUnconfirmed))
        #expect(try event(#"{"type":"replicate_album","v":1,"source":"s","target":"t","created":false,"added":0,"matched":"ledger","held":"target_shared"}"#)
            == .replicateAlbum(source: "s", target: "t", title: nil, created: false, added: 0, matched: .ledger, held: .targetShared))
    }

    @Test func anUnknownMatchIsTreatedAsTitleMatched() throws {
        // The safe reading of something newer: it asks the owner.
        let json = #"{"albums":[{"source":"s","title":"Odd","target":"t","matched":"newer","add":["d"]}]}"#
        #expect(try JSONDecoder().decode(ReplicatePlanFile.self, from: Data(json.utf8)).albums.first?.matched == .title)
    }

    @Test func anAlbumListThatCannotBeDecodedIsNotTheSameAsNoAlbums() throws {
        for json in [#"{"albums":null}"#, #"{"albums":[5]}"#, #"{"albums":{}}"#] {
            let file = try JSONDecoder().decode(ReplicatePlanFile.self, from: Data(json.utf8))
            #expect(file.albums.isEmpty && file.albumsUnreadable, "\(json)")
        }
        for json in [#"{"albums":[]}"#, #"{"summary":{}}"#] {
            #expect(try !JSONDecoder().decode(ReplicatePlanFile.self, from: Data(json.utf8)).albumsUnreadable, "\(json)")
        }
    }

    @Test func aPlanFileWithoutAlbumsStillReads() throws {
        let file = try JSONDecoder().decode(ReplicatePlanFile.self, from: Data(#"{"summary":{"copy":1}}"#.utf8))
        #expect(file.albums.isEmpty)
        #expect(file.summary.copy == 1)
    }
}

@Suite struct ReplicateSnapshotFileTests {
    // What Bridge/replicate.py writes: the album_only block, the unhashed count
    // and the album "key" are extra to docs/REPLICATE.md and must not matter.
    @Test func toleratesTheKeysTheBridgeAdds() throws {
        let json = #"{"v":1,"taken_at":"2026-12-20T01:02:03Z","complete":false,"untitled":1,"unhashed":2,"items":{"a":{"k":"k1","n":"A","s":1,"t":0,"a":0,"f":0,"x":0,"q":7}},"albums":{"al1":{"title":"Trip","total":2,"type":1,"key":"AF1Q","members":{"a":"k1"}}},"album_only":{"z":{"n":"theirs.jpg","s":3,"t":5}}}"#
        let file = try JSONDecoder().decode(ReplicateSnapshotFile.self, from: Data(json.utf8))
        #expect(file.charged(for: ["a"]).bytes == 7)
    }

    @Test func chargesOnlyTheCopiedItemsTheTargetHoldsNow() throws {
        let json = #"{"v":1,"complete":true,"items":{"a":{"k":"k1","n":"A","s":1,"t":0,"a":0,"f":0,"x":0,"q":0},"b":{"k":"k2","q":4096},"c":{"k":"k3","q":10},"d":{"k":"k4"}},"albums":{}}"#
        let file = try JSONDecoder().decode(ReplicateSnapshotFile.self, from: Data(json.utf8))
        let charge = file.charged(for: ["a", "b", "d", "missing"])
        #expect(charge.copies == 4)
        #expect(charge.found == 3)
        #expect(charge.notFound == 1)
        #expect(charge.unreadable == 1, "d has no charge in the read: unknown, not zero")
        #expect(charge.items == 1)
        #expect(charge.bytes == 4096)
    }

    private func charge(_ json: String, for keys: Set<String>) throws -> ReplicateCharge {
        try JSONDecoder().decode(ReplicateSnapshotFile.self, from: Data(json.utf8)).charged(for: keys)
    }

    @Test func nothingChargedIsSaidOnlyWhenEveryCopyWasReadAgainAndCostsNothing() throws {
        let whole = #"{"complete":true,"items":{"a":{"q":0},"b":{"q":0}}}"#
        #expect(try charge(whole, for: ["a", "b"]).confirmsNothingCharged(everyCopyReported: true))
        #expect(try charge(whole, for: []).confirmsNothingCharged(everyCopyReported: true))
        // A try that ended early may have made copies it never reported.
        #expect(try !charge(whole, for: ["a", "b"]).confirmsNothingCharged(everyCopyReported: false))
    }

    @Test func aCopyTheReadDoesNotShowIsNotFreeOfCharge() throws {
        let empty = try charge(#"{"complete":true,"items":{}}"#, for: ["a", "b"])
        #expect(empty.copies == 2 && empty.notFound == 2)
        #expect(!empty.confirmsNothingCharged(everyCopyReported: true))
    }

    @Test func anIncompleteReadOrOneThatDoesNotSayItIsCompleteConfirmsNothing() throws {
        for json in [#"{"complete":false,"items":{"a":{"q":0}}}"#, #"{"items":{"a":{"q":0}}}"#] {
            let found = try charge(json, for: ["a"])
            #expect(found.found == 1 && !found.complete)
            #expect(!found.confirmsNothingCharged(everyCopyReported: true))
        }
    }

    @Test func aRowTheBridgeCouldNotReadHasNoKnownCharge() throws {
        // What replicate.py files for an unreadable row: the defaults, q among them, marked "u".
        let row = try charge(#"{"complete":true,"items":{"a":{"q":0,"u":1},"b":{"q":-1}}}"#, for: ["a", "b"])
        #expect(row.unreadable == 2 && row.bytes == 0)
        #expect(!row.confirmsNothingCharged(everyCopyReported: true))
    }
}
