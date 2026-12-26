"""`replicate-apply` through run() and serve(), against in-memory accounts."""

import json
import logging
import os
import re
import stat
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import gpmc_bridge  # noqa: E402
import replicate  # noqa: E402
from replicate_world import Account, HTTPError, LateError, SourceClient, TargetClient, download_url, parse_world, wait_for  # noqa: E402

# Windows has no owner-only mode bits (os.chmod only toggles read-only there), so a
# writable file always reads back as 0o666; measured on the windows-2025 runner.
PRIVATE_MODE = 0o666 if os.name == "nt" else 0o600

NO_ADDRESS = "Google gave no original download for this item"
NOT_ORIGINAL = "Google's download for this item is not the original file"

ALL = {"photos": True, "albums": True, "archive": True, "favourites": True, "removals": True}


def of_type(events, kind):
    return [event for event in events if event["type"] == kind]


class ApplyCase(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.dir = Path(self.temp.name)
        self.src = Account("ref@example.com")
        self.dst = Account("dst@example.com")
        self.source = SourceClient(self.src)
        self.target = TargetClient(self.dst)
        self.factory_calls = []

    # -- plumbing

    def path(self, name):
        return str(self.dir / name)

    def factory(self, auth_data, timeout):
        self.factory_calls.append(auth_data)
        return self.source if auth_data == self.src.auth else self.target

    def prepare(self, scopes=None, ledger=None, **extra):
        """Snapshot both accounts, plan, write the files, and return the request."""
        source, target = self.src.snapshot(), self.dst.snapshot()
        for name, data in (("source.json", source), ("target.json", target)):
            Path(self.path(name)).write_text(json.dumps(data))
        if ledger is not None:
            Path(self.path("ledger.json")).write_text(json.dumps(ledger))
        previous = json.loads(Path(self.path("ledger.json")).read_text()) if os.path.exists(self.path("ledger.json")) else None
        plan = replicate.plan_replicate(source, target, previous, {**ALL, **(scopes or {})})
        Path(self.path("plan.json")).write_text(json.dumps(plan))
        self.plan = plan
        return {"command": "replicate-apply", "auth_data": self.dst.auth, "source_auth_data": self.src.auth, "plan": self.path("plan.json"),
                "source": self.path("source.json"), "target": self.path("target.json"), "ledger": self.path("ledger.json"),
                "work_dir": self.path("work"), "threads": 4, **extra}

    def apply(self, request, stop=None):
        events = []
        with mock.patch.object(gpmc_bridge, "_db_update_parser", lambda: parse_world):
            code = gpmc_bridge.run(request, events.append, client_factory=self.factory, stop=stop)
        return code, events

    def ledger(self):
        return json.loads(Path(self.path("ledger.json")).read_text())

    def leftovers(self):
        work = Path(self.path("work"))
        return sorted(p.name for p in work.iterdir()) if work.exists() else []

    def calls(self, name):
        return [detail for call, detail in self.target.calls if call == name]


class RequestTests(ApplyCase):
    def test_bad_requests_are_refused_before_any_sign_in(self):
        request = self.prepare()
        bad = [{"plan": "relative.json"}, {"work_dir": "work"}, {"ledger": 1}, {"threads": 0}, {"threads": 33}, {"threads": True},
               {"confirm_removals": "yes"}, {"max_temp_bytes": 0}, {"max_temp_bytes": "big"}, {"source_auth_data": ""},
               {"source_auth_data": request["auth_data"]}, {"source_auth_data": self.dst.auth.replace("Token=", "Token=other")},
               {"plan": self.path("missing.json")}, {"source": self.path("missing.json")}]
        for patch in bad:
            code, events = self.apply({**request, **patch})
            self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"), patch)
        no_auth = dict(request)
        del no_auth["auth_data"]
        self.assertEqual(self.apply(no_auth)[0], gpmc_bridge.EXIT_REQUEST)
        self.assertEqual(self.factory_calls, [])
        self.assertEqual(self.target.upload_calls, [])

    def test_a_plan_that_is_not_a_plan_is_refused(self):
        request = self.prepare()
        for broken in ({"hello": 1}, {"v": 1, "copy": "no"}, {"v": 1, "copy": [{"dedup": 1}], "albums": [], "archive": {}, "favourite": {}, "removals": {}}):
            Path(request["plan"]).write_text(json.dumps(broken))
            self.assertEqual(self.apply(request)[0], gpmc_bridge.EXIT_REQUEST)
        Path(request["plan"]).write_text("{not json")
        self.assertEqual(self.apply(request)[0], gpmc_bridge.EXIT_REQUEST)

    def test_a_refused_reference_sign_in_is_named_and_nothing_is_copied(self):
        self.src.add_item("a.jpg")
        request = self.prepare()

        def factory(auth_data, timeout):
            if auth_data == self.src.auth:
                raise HTTPError(403)
            return self.target

        events = []
        code = gpmc_bridge.run(request, events.append, client_factory=factory)
        self.assertEqual(code, gpmc_bridge.EXIT_AUTH)
        self.assertEqual(events[-1]["type"], "fatal")
        self.assertIn("reference account", events[-1]["message"])
        self.assertNotIn("secret", json.dumps(events))
        self.assertEqual(self.target.upload_calls, [])


class CopyTests(ApplyCase):
    def test_copies_albums_flags_and_writes_the_ledger_in_that_order(self):
        a = self.src.add_item("a.jpg", time_ms=1_650_000_000_000, archived=1)
        b = self.src.add_item("b.jpg", favourite=1)
        self.src.add_album("Trip", [a, b], only=["theirs.jpg"])
        code, events = self.apply(self.prepare())

        self.assertEqual(code, gpmc_bridge.EXIT_OK, events[-1])
        self.assertEqual(events[-1]["type"], "done")
        names = {i["n"] for i in self.dst.items.values()}
        self.assertEqual(names, {"a.jpg", "b.jpg", "theirs.jpg"})
        (album,) = self.dst.albums.values()
        self.assertEqual((album["title"], len(album["members"])), ("Trip", 3))
        self.assertEqual({d: i["a"] for d, i in self.dst.items.items() if i["n"] == "a.jpg"}, {a: 1})
        self.assertEqual(self.dst.items[b]["f"], 1)

        order = [call for call, _ in self.target.calls]
        self.assertEqual([c for c in order if c != "download"],
                         ["upload"] * 3 + ["create_album", "set_archived", "set_favorite"])
        done = of_type(events, "replicate_done")[0]
        self.assertEqual({k: v for k, v in done.items() if v and k not in ("type", "v")},
                         {"copied": 3, "albums_created": 1, "album_adds": 3, "archived": 1, "favourited": 1})
        statuses = {e["dedup"]: e["status"] for e in of_type(events, "replicate_item")}
        self.assertEqual(set(statuses.values()), {"uploaded"})
        self.assertEqual(len(statuses), 3)
        created = of_type(events, "replicate_album")
        self.assertEqual([(e["title"], e["created"], e["added"]) for e in created], [("Trip", True, 3)])

        ledger = self.ledger()
        self.assertEqual(sorted(ledger["library"]), sorted([a, b]))
        (mapping,) = ledger["albums"].values()
        self.assertEqual((mapping["target"], mapping["title"]), (next(iter(self.dst.albums)), "Trip"))
        self.assertEqual(len(mapping["members"]), 3)
        self.assertEqual(stat.S_IMODE(os.stat(self.path("ledger.json")).st_mode), PRIVATE_MODE)
        self.assertEqual(self.leftovers(), [])

    def test_every_event_is_versioned_and_the_phases_each_end_with_a_progress_event(self):
        a = self.src.add_item("a.jpg", archived=1, favourite=1)
        self.src.add_album("Trip", [a])
        _, events = self.apply(self.prepare())
        for event in events:
            self.assertEqual(event["v"], gpmc_bridge.PROTOCOL_VERSION)
        last = {}
        for event in of_type(events, "replicate_progress"):
            last[event["phase"]] = event
        self.assertEqual(set(last), {"copy", "albums", "archive", "favourite", "removals"})
        for phase in ("copy", "albums", "archive", "favourite"):
            self.assertEqual((last[phase]["done"], last[phase]["total"]), (1, 1), phase)
        self.assertGreater(last["copy"]["bytes_down"], 0)
        self.assertEqual(last["copy"]["bytes_down"], last["copy"]["bytes_up"])

    def test_the_file_is_checked_downloaded_dated_uploaded_and_removed(self):
        a = self.src.add_item("a.jpg", time_ms=1_650_000_123_000)
        seen = []
        self.target.on_upload = lambda name, path: seen.append((name, path.read_bytes(), path.parent, stat.S_IMODE(path.stat().st_mode)))
        self.apply(self.prepare())
        (name, data, parent, mode), = seen
        self.assertEqual((name, data), ("a.jpg", self.src.data[a]))
        # The bridge does its file work through Win32 extended paths on Windows.
        self.assertEqual(Path(str(parent).removeprefix("\\\\?\\")), Path(self.path("work")))
        self.assertEqual(mode, PRIVATE_MODE)
        self.assertEqual(self.target.mtimes["a.jpg"], 1_650_000_123_000)
        self.assertEqual(self.leftovers(), [])

    def test_a_download_whose_hash_differs_fails_the_item_and_uploads_nothing(self):
        good = self.src.add_item("good.jpg")
        bad = self.src.add_item("bad.jpg")
        self.source.corrupt.add(self.src.items[bad]["k"])
        code, events = self.apply(self.prepare())
        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertEqual((failed["dedup"], failed["name"], failed["retryable"]), (bad, "bad.jpg", False))
        self.assertEqual(failed["message"], NOT_ORIGINAL)
        self.assertEqual(set(self.dst.items), {good})
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["copied"], done["failed"]), (1, 1))
        self.assertNotIn(bad, self.ledger()["library"])
        self.assertEqual(self.leftovers(), [])

    def test_albums_and_flags_skip_items_whose_copy_failed(self):
        good = self.src.add_item("good.jpg")
        bad = self.src.add_item("bad.jpg", archived=1, favourite=1)
        self.src.add_album("Trip", [good, bad])
        self.source.corrupt.add(self.src.items[bad]["k"])
        self.apply(self.prepare())
        (album,) = self.dst.albums.values()
        self.assertEqual(set(album["members"]), {good})
        self.assertEqual(self.calls("set_archived"), [])
        self.assertEqual(self.calls("set_favorite"), [])
        self.assertEqual(self.ledger()["albums"][next(iter(self.src.albums))]["members"], [good])

    def test_an_upload_gpmc_refuses_fails_that_item_with_a_sanitised_message(self):
        self.src.add_item("big.jpg")
        self.src.add_item("ok.jpg")
        self.target.failing["big.jpg"] = "413 Client Error: Request Entity Too Large for url: https://photos.example/upload?token=hidden"
        code, events = self.apply(self.prepare())
        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertEqual((failed["name"], failed["retryable"], failed["message"]), ("big.jpg", False, "Google refused the upload (HTTP 413)"))
        self.assertNotIn("hidden", json.dumps(events))
        self.assertEqual({i["n"] for i in self.dst.items.values()}, {"ok.jpg"})

    def test_a_transient_upload_failure_is_marked_retryable(self):
        self.src.add_item("a.jpg")
        self.target.failing["a.jpg"] = "503 Server Error: Service Unavailable for url: https://x/y?token=hidden"
        _, events = self.apply(self.prepare())
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertTrue(failed["retryable"])
        self.assertNotIn("hidden", json.dumps(events))

    def test_an_item_google_already_has_is_reported_existing(self):
        a = self.src.add_item("a.jpg")
        self.target.existing.add("a.jpg")
        _, events = self.apply(self.prepare())
        self.assertEqual([(e["dedup"], e["status"]) for e in of_type(events, "replicate_item")], [(a, "existing")])
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["copied"], done["existing"]), (0, 1))
        self.assertIn(a, self.ledger()["library"])

    def test_a_missing_download_fails_that_item_only(self):
        a = self.src.add_item("a.jpg")
        self.src.add_item("b.jpg")
        self.source.statuses[self.src.items[a]["k"]] = 404
        _, events = self.apply(self.prepare())
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertEqual((failed["name"], failed["retryable"]), ("a.jpg", False))

    def test_provider_text_with_a_signed_url_never_reaches_an_event_or_the_log(self):
        self.src.add_item("a.jpg")
        self.source.url_errors[self.src.items[next(iter(self.src.items))]["k"]] = RuntimeError("boom for url https://lh3.googleusercontent.com/x?secret=signed")
        with self.assertLogs(level="DEBUG") as logs:
            logging.getLogger().debug("keep assertLogs happy")
            _, events = self.apply(self.prepare())
        self.assertNotIn("signed", json.dumps(events))
        self.assertNotIn("signed", "\n".join(logs.output))
        self.assertNotIn("secret-", json.dumps(events))

    def test_a_reset_mid_download_is_retryable_and_names_no_url(self):
        self.src.add_item("a.jpg")

        class Reset(OSError):
            pass

        Reset.__name__ = "ConnectionError"

        def broken():
            raise Reset("Connection aborted: https://lh3.googleusercontent.com/dl/x?secret=signed")

        self.source.on_chunk = broken
        _, events = self.apply(self.prepare())
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertTrue(failed["retryable"])
        self.assertNotIn("signed", json.dumps(events))
        self.assertEqual(self.leftovers(), [])

    def test_a_body_cut_short_is_retryable_however_requests_reports_it(self):
        # urllib3 2 (iOS, Android) raises where 1.26 hands over a short read,
        # and requests calls it ChunkedEncodingError, which is not one of its
        # ConnectionErrors. Same wording as the short read, and nothing of the
        # provider's text.
        self.src.add_item("a.jpg")

        class ChunkedEncodingError(OSError):
            pass

        def cut():
            raise ChunkedEncodingError("Connection broken: IncompleteRead(4 bytes read, 4 more expected) https://lh3.googleusercontent.com/dl/x?secret=signed")

        self.source.on_chunk = cut
        _, events = self.apply(self.prepare())
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertEqual((failed["message"], failed["retryable"]), ("the download ended before the whole file arrived", True))
        self.assertNotIn("signed", json.dumps(events))
        self.assertEqual(self.leftovers(), [])


class RateLimitTests(ApplyCase):
    def check_rate_limit(self, code, events):
        self.assertEqual(code, gpmc_bridge.EXIT_RATE_LIMIT)
        self.assertEqual((events[-1]["type"], events[-1]["kind"]), ("fatal", "rate_limit"))
        self.assertEqual(self.leftovers(), [])

    def test_429_on_a_download_ends_the_request(self):
        for name in "abc":
            self.src.add_item(f"{name}.jpg")
        for item in self.src.items.values():
            self.source.statuses[item["k"]] = 429
        code, events = self.apply(self.prepare(threads=2))
        self.check_rate_limit(code, events)
        self.assertEqual(of_type(events, "replicate_item_failed"), [], "a 429 is the run's, not the item's")
        self.assertEqual(self.dst.albums, {})

    def test_429_on_an_upload_ends_the_request_before_albums(self):
        a = self.src.add_item("a.jpg")
        self.src.add_album("Trip", [a])
        self.target.failing["a.jpg"] = "429 Client Error: Too Many Requests for url: https://x/y"
        code, events = self.apply(self.prepare())
        self.check_rate_limit(code, events)
        self.assertEqual(self.dst.albums, {})
        self.assertEqual(self.target.creates, 0)

    def test_429_raised_out_of_an_upload_ends_the_request(self):
        self.src.add_item("a.jpg")
        self.target.raising["a.jpg"] = HTTPError(429)
        code, events = self.apply(self.prepare())
        self.check_rate_limit(code, events)

    def test_429_on_an_album_call_ends_the_request_and_the_ledger_so_far_stands(self):
        a = self.src.add_item("a.jpg")
        b = self.src.add_item("b.jpg")
        self.src.add_album("One", [a, b])
        self.src.add_album("Two", [a])
        self.target.on_album = lambda n, title: (_ for _ in ()).throw(HTTPError(429)) if n == 2 else None
        code, events = self.apply(self.prepare())
        self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_RATE_LIMIT, "rate_limit"))
        self.assertEqual(len(self.ledger()["albums"]), 1)

    def test_429_on_the_flag_calls_ends_the_request(self):
        self.src.add_item("a.jpg", archived=1)
        self.target.flag_error = HTTPError(429)
        code, events = self.apply(self.prepare())
        self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_RATE_LIMIT, "rate_limit"))


class AlbumTests(ApplyCase):
    def test_an_existing_album_is_filled_by_its_key_in_batches_of_500(self):
        keys = [self.src.add_item(f"i{n}.jpg") for n in range(1203)]
        self.src.add_album("Big", keys)
        album_id = self.dst.add_album("Big", [])
        self.dst.albums[album_id]["key"] = "the-api-key"
        code, events = self.apply(self.prepare(threads=8, allow_title_fills=True))
        self.assertEqual(code, 0)
        adds = self.calls("add_media_to_album")
        self.assertEqual([len(call["keys"]) for call in adds], [500, 500, 203])
        self.assertEqual({call["album"] for call in adds}, {"the-api-key"})
        self.assertEqual(len(self.dst.albums[album_id]["members"]), 1203)
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["albums_filled"], done["albums_created"], done["album_adds"]), (1, 0, 1203))
        self.assertEqual(self.ledger()["albums"][next(iter(self.src.albums))]["target"], album_id)

    def test_a_mapped_album_with_nothing_to_add_is_recorded_in_the_ledger(self):
        a = self.src.add_item("a.jpg")
        self.dst.items[a] = dict(self.src.items[a], k="dst-a")
        self.dst.data[a] = self.src.data[a]
        self.src.add_album("Trip", [a])
        album_id = self.dst.add_album("Trip", [a])
        self.apply(self.prepare(allow_title_fills=True))
        self.assertEqual(self.ledger()["albums"][next(iter(self.src.albums))], {"target": album_id, "title": "Trip", "members": [a]})
        self.assertEqual(self.target.calls, [])

    def test_the_ledger_is_rewritten_after_every_album_so_a_kill_never_makes_a_second_copy(self):
        keys = [self.src.add_item(f"i{n}.jpg") for n in range(4)]
        self.src.add_album("One", keys[:2])
        self.src.add_album("Two", keys[2:])

        class Killed(BaseException):
            pass

        def kill_second(n, title):
            if n == 2:
                raise Killed

        self.target.on_album = kill_second
        request = self.prepare()
        with self.assertRaises(Killed):
            self.apply(request)
        recorded = self.ledger()["albums"]
        self.assertEqual([v["title"] for v in recorded.values()], ["One"])
        self.assertEqual(stat.S_IMODE(os.stat(self.path("ledger.json")).st_mode), PRIVATE_MODE)

        # The next run reads both accounts again and plans with that ledger.
        self.target.on_album = None
        request = self.prepare()
        self.assertEqual([(e["title"], e["target"] is None) for e in self.plan["albums"]], [("One", False), ("Two", True)])
        code, _ = self.apply(request)
        self.assertEqual(code, 0)
        self.assertEqual(self.target.creates, 3, "two creates attempted in the first run (one killed) and one in the second")
        self.assertEqual(sorted(a["title"] for a in self.dst.albums.values()), ["One", "Two"])
        self.assertEqual({len(a["members"]) for a in self.dst.albums.values()}, {2})

    def test_planning_again_after_a_full_apply_is_empty(self):
        a = self.src.add_item("a.jpg", archived=1)
        b = self.src.add_item("b.jpg", favourite=1)
        self.src.add_album("Trip", [a, b], only=["theirs.jpg"])
        self.src.add_album("Dup", [a])
        self.src.add_album("Dup", [b])
        self.apply(self.prepare())
        self.prepare()
        self.assertTrue(replicate.is_empty(self.plan), self.plan)

    def test_an_album_failure_that_is_not_fatal_is_reported_and_the_next_album_goes_on(self):
        a = self.src.add_item("a.jpg")
        self.src.add_album("Bad", [a, a][:1])
        self.src.add_album("Good one", [a])
        self.target.album_errors["Bad"] = HTTPError(400)
        code, events = self.apply(self.prepare())
        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        (failed,) = of_type(events, "replicate_album_failed")
        self.assertEqual(failed["title"], "Bad")
        self.assertNotIn("hidden", json.dumps(events))
        self.assertEqual([a["title"] for a in self.dst.albums.values()], ["Good one"])
        self.assertEqual(of_type(events, "replicate_done")[0]["albums_failed"], 1)

    def test_a_network_failure_on_an_album_ends_the_request(self):
        a = self.src.add_item("a.jpg")
        self.src.add_album("Trip", [a])

        class Down(OSError):
            pass

        Down.__name__ = "ConnectionError"
        self.target.album_errors["Trip"] = Down("gone")
        code, events = self.apply(self.prepare())
        self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_NETWORK, "network"))


class AlbumCreateTests(ApplyCase):
    """A create is never retried in place: Google may have made the album
    before it answered 5xx, and a retry would make a second."""

    def setUp(self):
        super().setUp()
        patcher = mock.patch.object(gpmc_bridge, "_sleep", lambda seconds: None)
        patcher.start()
        self.addCleanup(patcher.stop)
        a = self.src.add_item("a.jpg")
        self.src.add_album("Trip", [a])

    def test_a_create_that_succeeds_then_answers_503_yields_exactly_one_album(self):
        self.target.error_after_create["Trip"] = LateError(HTTPError(503))
        code, events = self.apply(self.prepare())
        self.assertEqual(code, gpmc_bridge.EXIT_OK, events[-1])
        self.assertEqual(self.target.creates, 1, "the create was not retried")
        self.assertEqual([a["title"] for a in self.dst.albums.values()], ["Trip"])
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["albums_adopted"], done["albums_created"], done["albums_failed"]), (1, 0, 0))
        (album,) = of_type(events, "replicate_album")
        self.assertEqual((album["created"], album["adopted"]), (False, True))
        (album_id,) = self.dst.albums
        self.assertEqual(self.ledger()["albums"][next(iter(self.src.albums))]["target"], album_id)
        self.assertEqual(len(self.calls("get_library_state")), 1, "the target was walked once")

    def test_a_create_that_fails_before_anything_exists_is_created_once_more_after_the_walk(self):
        self.target.on_album = lambda n, title: (_ for _ in ()).throw(HTTPError(503)) if n == 1 else None
        code, events = self.apply(self.prepare())
        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(self.target.creates, 2)
        self.assertEqual([a["title"] for a in self.dst.albums.values()], ["Trip"])
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["albums_created"], done["albums_adopted"], done["albums_failed"]), (1, 0, 0))
        self.assertEqual(of_type(events, "replicate_album")[0]["created"], True)

    def test_a_second_failure_is_reported_retryable_and_left_for_the_next_run(self):
        self.target.album_errors["Trip"] = HTTPError(503)
        code, events = self.apply(self.prepare())
        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(self.target.creates, 2, "one attempt, one retry after the walk, no more")
        (failed,) = of_type(events, "replicate_album_failed")
        self.assertEqual((failed["title"], failed["retryable"]), ("Trip", True))
        self.assertEqual(self.dst.albums, {})
        self.assertEqual(of_type(events, "replicate_done")[0]["albums_failed"], 1)
        self.assertNotIn("hidden", json.dumps(events))

    def test_only_an_album_the_target_snapshot_did_not_have_is_adopted(self):
        # Two source albums called Trip, one paired with the target's own: the
        # walk sees two Trips and adopts only the one the snapshot lacked.
        b = self.src.add_item("b.jpg")
        self.src.add_album("Trip", [b])
        a = next(iter(self.src.items))
        self.dst.items[a] = dict(self.src.items[a], k="dst-a")
        self.dst.data[a] = self.src.data[a]
        old = self.dst.add_album("Trip", [a])
        self.target.error_after_create["Trip"] = LateError(HTTPError(503))
        code, events = self.apply(self.prepare())
        self.assertEqual(code, gpmc_bridge.EXIT_OK, events[-1])
        self.assertEqual(self.target.creates, 1)
        self.assertEqual(sorted(a["title"] for a in self.dst.albums.values()), ["Trip", "Trip"])
        self.assertEqual(len(self.dst.albums[old]["members"]), 1, "the existing album was left as it was")
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["albums_adopted"], done["albums_created"]), (1, 0))

    def test_the_walk_that_cannot_run_creates_nothing_and_reports_retryable(self):
        self.target.error_after_create["Trip"] = LateError(HTTPError(503))
        self.target.library_error = HTTPError(500)
        code, events = self.apply(self.prepare())
        self.assertEqual(code, gpmc_bridge.EXIT_OK, events[-1])
        self.assertEqual(self.target.creates, 1)
        (failed,) = of_type(events, "replicate_album_failed")
        self.assertTrue(failed["retryable"])
        self.assertNotIn("hidden", json.dumps(events))

    def test_a_fill_still_waits_out_a_passing_5xx(self):
        album_id = self.dst.add_album("Trip", [])
        self.target.add_errors = [HTTPError(503)]
        request = self.prepare(allow_title_fills=True)
        code, events = self.apply(request)
        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(len(self.calls("add_media_to_album")), 1)
        self.assertEqual(len(self.dst.albums[album_id]["members"]), 1)
        self.assertEqual(of_type(events, "replicate_done")[0]["albums_failed"], 0)

    def test_a_stop_during_the_walk_ends_the_request_without_a_second_create(self):
        self.target.error_after_create["Trip"] = LateError(HTTPError(503))
        stop = gpmc_bridge.StopSignal()

        original = self.target.api.get_library_state

        def stopping(token=""):
            stop.request()
            return original(token)

        self.target.api.get_library_state = stopping
        code, events = self.apply(self.prepare(), stop=stop)
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(self.target.creates, 1)


class AdoptionGuardTests(ApplyCase):
    def setUp(self):
        super().setUp()
        patcher = mock.patch.object(gpmc_bridge, "_sleep", lambda seconds: None)
        patcher.start()
        self.addCleanup(patcher.stop)

    def two_trips(self):
        a, b, c = (self.src.add_item(f"{n}.jpg") for n in "abc")
        self.src.add_album("Trip", [a, b])  # larger: planned first
        self.src.add_album("Trip", [c])

    def test_a_deferred_create_never_adopts_an_album_this_run_made_earlier(self):
        self.two_trips()
        self.target.on_album = lambda n, title: (_ for _ in ()).throw(HTTPError(503)) if n == 2 else None
        code, events = self.apply(self.prepare())
        self.assertEqual(code, 0, events[-1])
        albums = sorted((a["title"], len(a["members"])) for a in self.dst.albums.values())
        self.assertEqual(albums, [("Trip", 1), ("Trip", 2)], "two albums, not merged into one")
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["albums_created"], done["albums_adopted"]), (2, 0))
        self.assertEqual(len({v["target"] for v in self.ledger()["albums"].values()}), 2)

    def test_a_later_adoption_does_not_take_an_album_adopted_for_an_earlier_one(self):
        self.two_trips()
        self.target.error_after_create["Trip"] = LateError(HTTPError(503), once=False)
        code, events = self.apply(self.prepare())
        self.assertEqual(code, 0, events[-1])
        # Both creates made an album and answered 503; each deferred entry adopts a different one.
        self.assertEqual(sorted(len(a["members"]) for a in self.dst.albums.values()), [1, 2])
        self.assertEqual(of_type(events, "replicate_done")[0]["albums_adopted"], 2)

    def foreign_or_large_album_appears(self, make):
        """The create fails with a 503 that made nothing, and an album of that title the
        snapshot did not know appears meanwhile (made by `make`, after the plan)."""
        self.src.add_item("a.jpg")
        self.src.add_album("Trip", [next(iter(self.src.items))])

        def on_album(number, title):
            make()
            raise HTTPError(503)

        request = self.prepare()
        self.target.on_album = on_album
        code, events = self.apply(request)
        self.assertEqual(code, 0, events[-1])
        self.assertEqual(self.target.creates, 1, "no second create beside somebody's album")
        (failed,) = of_type(events, "replicate_album_failed")
        self.assertTrue(failed["retryable"])
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["albums_adopted"], done["albums_created"], done["albums_failed"], done["album_adds"]), (0, 0, 1, 0))
        self.assertEqual(self.ledger()["albums"], {}, "nothing is paired")

    def test_an_album_of_that_title_holding_somebody_elses_photo_is_never_adopted(self):
        self.foreign_or_large_album_appears(lambda: self.dst.add_album("Trip", [], only=("theirs.jpg",)))
        (album,) = self.dst.albums.values()
        self.assertEqual(list(album["members"]), [next(iter(self.dst.only))], "left exactly as it was")

    def test_an_empty_album_of_that_title_that_is_shared_is_never_adopted(self):
        # An album shared to collect other people's photos, still empty: it holds nobody's
        # photo and is no larger than what the create sent, so only its record tells.
        def make():
            self.dst.albums[self.dst.add_album("Trip", [])]["sharing"] = 2

        self.foreign_or_large_album_appears(make)
        (album,) = self.dst.albums.values()
        self.assertEqual(album["members"], {}, "left exactly as it was")

    def test_an_empty_shared_album_the_read_left_out_is_never_adopted(self):
        # The read of an account leaves out an album with no entries, so one that was there
        # before the run is as unknown to it as one made meanwhile.
        self.src.add_item("a.jpg")
        self.src.add_album("Trip", [next(iter(self.src.items))])
        old = self.dst.add_album("Trip", [])
        self.dst.albums[old]["sharing"] = 2
        request = self.prepare()
        target = json.loads(Path(request["target"]).read_text())
        del target["albums"][old]
        Path(request["target"]).write_text(json.dumps(target))
        self.target.on_album = lambda number, title: (_ for _ in ()).throw(HTTPError(503))
        code, events = self.apply(request)
        self.assertEqual(code, 0, events[-1])
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["albums_adopted"], done["albums_failed"], done["album_adds"]), (0, 1, 0))
        self.assertEqual(self.dst.albums[old]["members"], {})

    def test_an_album_whose_record_has_no_sharing_state_is_never_adopted(self):
        def make():
            self.dst.albums[self.dst.add_album("Trip", [])]["sharing"] = None

        self.foreign_or_large_album_appears(make)

    def test_an_album_of_that_title_larger_than_what_the_create_sent_is_never_adopted(self):
        def make():
            members = [self.dst.add_item(f"mine{n}.jpg") for n in range(3)]
            self.dst.add_album("Trip", members)

        self.foreign_or_large_album_appears(make)
        (album,) = self.dst.albums.values()
        self.assertEqual(len(album["members"]), 3)

    def unsound_walk(self, make_pages):
        self.src.add_item("a.jpg")
        self.src.add_album("Trip", [next(iter(self.src.items))])
        self.target.error_after_create["Trip"] = LateError(HTTPError(503))
        make_pages(self.target.api)
        code, events = self.apply(self.prepare())
        self.assertEqual(code, 0, events[-1])
        self.assertEqual(self.target.creates, 1, "nothing is created after a walk that may have missed the album")
        (failed,) = of_type(events, "replicate_album_failed")
        self.assertTrue(failed["retryable"])
        self.assertEqual(of_type(events, "replicate_done")[0]["albums_adopted"], 0)

    def test_a_walk_with_an_undecoded_entry_creates_nothing(self):
        def pages(api):
            def state(token=""):
                return {"1": {"1": "", "3": [{"1": "k", "2-1": {"5": "x"}}]}}
            api.get_library_state = state

        self.unsound_walk(pages)

    def test_a_walk_that_ends_on_a_repeated_token_creates_nothing(self):
        def pages(api):
            api.get_library_state = lambda token="": {"1": {"1": "r1", "3": []}}
            api.get_library_page_init = lambda token="": {"1": {"1": "r1", "3": []}}

        self.unsound_walk(pages)


class RefusedBatchTests(ApplyCase):
    def setUp(self):
        super().setUp()
        self.keys = [self.src.add_item(f"i{n}.jpg", archived=1) for n in range(40)]
        for key in self.keys:
            self.dst.items[key] = dict(self.src.items[key], k=f"d-{key}", a=0)
            self.dst.data[key] = self.src.data[key]

    def test_a_batch_google_refuses_key_by_key_fails_as_a_whole_after_a_few_calls(self):
        self.target.bad_flag_keys = set(self.keys)
        code, events = self.apply(self.prepare(threads=1))
        self.assertEqual(code, 0, events[-1])
        # the batch, its two halves and three single keys: not one call per key
        self.assertLessEqual(len(self.calls("set_archived")), 6)
        batch = [e for e in of_type(events, "replicate_flag_failed") if e["count"] > 1]
        self.assertEqual([(e["count"], e["dedup"]) for e in batch], [(40, None)])
        self.assertTrue(all(self.dst.items[k]["a"] == 0 for k in self.keys))
        self.assertNotIn("hidden", json.dumps(events))
        done = of_type(events, "replicate_done")[0]
        self.assertEqual(done["archived"], 0)
        self.assertEqual(done["flags_failed"], 40)

    def test_two_bad_keys_in_different_halves_still_fail_alone(self):
        self.target.bad_flag_keys = {self.keys[1], self.keys[30]}
        code, events = self.apply(self.prepare(threads=1, scopes={"favourites": False}))
        self.assertEqual(code, 0, events[-1])
        failed = of_type(events, "replicate_flag_failed")
        self.assertEqual({e["dedup"] for e in failed}, {self.keys[1], self.keys[30]})
        self.assertTrue(all(e["count"] == 1 for e in failed))
        self.assertEqual(of_type(events, "replicate_done")[0]["archived"], 38)


class FlagFailureTests(ApplyCase):
    def setUp(self):
        super().setUp()
        self.keys = [self.src.add_item(f"i{n}.jpg", archived=1, favourite=1) for n in range(40)]
        for key in self.keys:
            self.dst.items[key] = dict(self.src.items[key], k=f"d-{key}", a=0, f=0)
            self.dst.data[key] = self.src.data[key]

    def test_one_bad_archive_key_fails_alone_and_its_neighbours_go_through(self):
        bad = self.keys[17]
        self.target.bad_flag_keys = {bad}
        code, events = self.apply(self.prepare(threads=1))
        self.assertEqual(code, 0, events[-1])
        self.assertEqual({k: self.dst.items[k]["a"] for k in self.keys if k != bad}, {k: 1 for k in self.keys if k != bad})
        self.assertEqual(self.dst.items[bad]["a"], 0)
        done = of_type(events, "replicate_done")[0]
        # The same key is refused for the favourite as well.
        self.assertEqual((done["archived"], done["flags_failed"], done["favourited"]), (39, 2, 39))
        failed = of_type(events, "replicate_flag_failed")
        self.assertEqual({(f["dedup"], f["name"]) for f in failed}, {(bad, "i17.jpg")})
        self.assertTrue(all(f["retryable"] is False and "hidden" not in json.dumps(f) for f in failed))
        self.assertEqual(events[-1]["type"], "done")

    def test_the_ledger_is_still_written_after_a_failed_flag(self):
        self.target.bad_flag_keys = {self.keys[0]}
        self.apply(self.prepare())
        self.assertTrue(os.path.exists(self.path("ledger.json")))

    def test_a_rate_limited_flag_still_ends_the_request(self):
        self.target.flag_error = HTTPError(429)
        code, events = self.apply(self.prepare())
        self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_RATE_LIMIT, "rate_limit"))

    def test_a_refused_sign_in_on_a_flag_still_ends_the_request(self):
        self.target.flag_error = HTTPError(403)
        code, events = self.apply(self.prepare())
        # run() files an error raised after sign-in under "internal"; what matters is that it ended the request.
        self.assertEqual((code, events[-1]["type"]), (gpmc_bridge.EXIT_INTERNAL, "fatal"))
        self.assertEqual(of_type(events, "replicate_flag_failed"), [])


class TrashGuardTests(ApplyCase):
    def case(self):
        kept = self.src.add_item("kept.jpg")
        gone = self.src.add_item("gone.jpg")
        self.src.add_album("Trip", [kept, gone])
        self.apply(self.prepare())
        del self.src.items[gone]
        return kept, gone

    def edit(self, name, change):
        data = json.loads(Path(self.path(name)).read_text())
        change(data)
        Path(self.path(name)).write_text(json.dumps(data))

    def test_a_locked_target_item_is_never_trashed_whatever_the_plan_file_says(self):
        kept, gone = self.case()
        request = self.prepare(confirm_removals=True)
        self.edit("target.json", lambda d: d["items"][gone].__setitem__("l", 1))
        self.assertEqual([r["dedup"] for r in self.plan["removals"]["trash"]], [gone])
        code, events = self.apply(request)
        self.assertEqual((code, self.calls("trash"), self.dst.items[gone]["x"]), (0, [], 0))
        self.assertEqual([c for c, _ in self.source.calls if c == "find"], [])

    def test_a_key_the_source_still_has_live_is_never_trashed_whatever_the_plan_file_says(self):
        kept, gone = self.case()
        request = self.prepare(confirm_removals=True)
        self.edit("plan.json", lambda d: d["removals"]["trash"].append({"dedup": kept, "name": "kept.jpg"}))
        self.apply(request)
        self.assertEqual([c["keys"] for c in self.calls("trash")], [[gone]])
        self.assertEqual(self.dst.items[kept]["x"], 0)

    def test_a_target_read_that_was_incomplete_leaves_the_pending_keys_in_the_ledger(self):
        kept, gone = self.case()
        request = self.prepare(confirm_removals=False)
        # The key was unread, so the target snapshot (and so the apply) does not list it.
        self.edit("target.json", lambda d: (d["items"].pop(gone), d.__setitem__("complete", False)))
        self.edit("plan.json", lambda d: d["removals"]["trash"].clear())
        self.apply(request)
        self.assertIn(gone, self.ledger()["library"])


class SameAccountTests(ApplyCase):
    def test_the_same_address_in_another_case_is_the_same_account(self):
        request = self.prepare()
        shouting = self.dst.auth.replace("dst@example.com", "DST@Example.com").replace("Token=secret-", "Token=other-")
        other = {**request, "source_auth_data": shouting}
        code, events = self.apply(other)
        self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_REQUEST, "request"))
        self.assertIn("same account", events[-1]["message"])
        self.assertEqual(self.factory_calls, [])

    def test_two_spellings_of_one_gmail_mailbox_are_the_same_account(self):
        spellings = ["first.last@gmail.com", "FirstLast@gmail.com", "first.last+photos@gmail.com", "firstlast@googlemail.com", "f.i.r.s.t.l.a.s.t+x+y@GoogleMail.com"]
        self.assertEqual(len({replicate.account_id(address) for address in spellings}), 1)
        # Other domains keep dots and plus tags: they are different mailboxes there.
        self.assertNotEqual(replicate.account_id("first.last@example.com"), replicate.account_id("firstlast@example.com"))
        self.assertNotEqual(replicate.account_id("a+b@example.com"), replicate.account_id("a@example.com"))
        request = self.prepare()
        for target_spelling in ("dstx@googlemail.com", "DST.X+tag@gmail.com"):
            other = {**request, "auth_data": f"androidId=abc&Email={target_spelling.replace('+', '%2B')}&lang=en_US&Token=t1",
                     "source_auth_data": "androidId=abc&Email=dst.x%40gmail.com&lang=en_US&Token=t2"}
            code, events = self.apply(other)
            self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_REQUEST, "request"), target_spelling)
            self.assertIn("same account", events[-1]["message"])


class BindingTests(ApplyCase):
    """The plan, both snapshots, the ledger and both sign-ins describe one pair of accounts."""

    def setUp(self):
        super().setUp()
        self.src.add_item("a.jpg")

    def rewrite(self, name, change):
        path = self.path(name)
        data = json.loads(Path(path).read_text())
        change(data)
        Path(path).write_text(json.dumps(data))

    def refused(self, request, what):
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"), what)
        self.assertEqual(self.factory_calls, [], f"{what}: refused before any sign-in")
        self.assertEqual(self.target.upload_calls, [])
        return events[-1]["message"]

    def test_the_snapshots_carry_the_account_and_the_plan_and_ledger_copy_it(self):
        request = self.prepare()
        self.assertEqual(self.plan["source_account"], replicate.account_id("ref@example.com"))
        self.assertEqual(self.plan["target_account"], replicate.account_id("dst@example.com"))
        self.assertEqual(self.apply(request)[0], 0)
        ledger = self.ledger()
        self.assertEqual((ledger["source_account"], ledger["target_account"]), (self.plan["source_account"], self.plan["target_account"]))

    def test_a_plan_made_from_another_snapshot_time_is_refused(self):
        for side in ("source", "target"):
            with self.subTest(side):
                request = self.prepare()
                self.rewrite("plan.json", lambda d: d.__setitem__(f"{side}_taken_at", "2026-01-01T00:00:00Z"))
                self.assertIn(side, self.refused(request, f"{side} time"))

    def test_a_plan_whose_accounts_differ_from_the_snapshots_is_refused(self):
        for side in ("source", "target"):
            with self.subTest(side):
                request = self.prepare()
                self.rewrite("plan.json", lambda d: d.__setitem__(f"{side}_account", "0" * 16))
                self.assertIn(side, self.refused(request, f"{side} account"))

    def test_a_snapshot_of_another_account_is_refused(self):
        for side in ("source", "target"):
            with self.subTest(side):
                request = self.prepare()
                self.rewrite(f"{side}.json", lambda d: d.__setitem__("account", replicate.account_id("someone.else@example.com")))
                self.assertIn(side, self.refused(request, f"{side} snapshot"))

    def test_a_ledger_of_another_pair_is_refused(self):
        for side in ("source", "target"):
            with self.subTest(side):
                request = self.prepare(ledger={"v": 1, "written_at": "t", "library": [], "albums": {}, f"{side}_account": "f" * 16})
                self.assertIn(side, self.refused(request, f"{side} ledger"))

    def test_a_ledger_without_accounts_is_accepted(self):
        request = self.prepare(ledger={"v": 1, "written_at": "t", "library": [], "albums": {}})
        self.assertEqual(self.apply(request)[0], 0)
        self.assertEqual(self.ledger()["target_account"], replicate.account_id("dst@example.com"))

    def test_a_credential_for_another_account_is_refused(self):
        request = self.prepare()
        other = "androidId=abc&Email=Someone.Else@example.com&lang=en_US&Token=t"
        self.assertIn("target", self.refused({**request, "auth_data": other}, "target credential"))
        self.assertIn("source", self.refused({**request, "source_auth_data": other}, "source credential"))

    def test_the_credentials_email_is_compared_lower_cased(self):
        request = self.prepare()
        shouting = self.dst.auth.replace("dst@example.com", "DST@Example.com")
        self.factory_calls.clear()
        self.target.calls.clear()
        code, events = self.apply({**request, "auth_data": shouting})
        self.assertEqual(code, gpmc_bridge.EXIT_AUTH if events[-1].get("kind") == "auth" else gpmc_bridge.EXIT_OK, events[-1])
        self.assertNotEqual(events[-1].get("kind"), "request")

    def test_a_credential_without_an_address_is_not_compared(self):
        request = self.prepare()
        bare = {"auth_data": "androidId=abc&lang=en_US&Token=secret-" + self.dst.email}
        self.target_auth = bare["auth_data"]

        def factory(auth_data, timeout):
            return self.source if auth_data == self.src.auth else self.target

        events = []
        code = gpmc_bridge.run({**request, **bare}, events.append, client_factory=factory)
        self.assertEqual(code, gpmc_bridge.EXIT_OK, events[-1])


class TrashConfirmationTests(ApplyCase):
    """No trash without positive evidence from the reference account."""

    def case(self):
        kept = self.src.add_item("kept.jpg")
        gone = self.src.add_item("gone.jpg")
        self.src.add_album("Trip", [kept, gone])
        self.apply(self.prepare())
        return kept, gone

    def test_apply_never_trashes_when_the_source_snapshot_is_incomplete_whatever_the_plan_says(self):
        kept, gone = self.case()
        del self.src.items[gone]
        request = self.prepare(confirm_removals=True)
        self.assertEqual([r["dedup"] for r in self.plan["removals"]["trash"]], [gone])
        self.rewrite_source(lambda d: d.__setitem__("complete", False))
        code, events = self.apply(request)
        self.assertEqual(code, 0)
        self.assertEqual(self.calls("trash"), [])
        self.assertEqual(self.target.calls and [c for c, _ in self.source.calls if c == "find"], [])
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["trashed"], done["removals_unconfirmed"]), (0, 1))
        self.assertIn(gone, self.ledger()["library"])

    def rewrite_source(self, change):
        data = json.loads(Path(self.path("source.json")).read_text())
        change(data)
        Path(self.path("source.json")).write_text(json.dumps(data))

    def test_an_item_the_reference_still_holds_is_not_trashed_and_stays_pending(self):
        kept, gone = self.case()
        del self.src.items[gone]
        self.source.found_elsewhere.add(gone)
        request = self.prepare(confirm_removals=True)
        code, events = self.apply(request)
        self.assertEqual(code, 0)
        self.assertEqual(self.calls("trash"), [])
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["trashed"], done["removals_still_in_reference"]), (0, 1))
        self.assertIn(gone, self.ledger()["library"])
        # Still offered next time.
        self.prepare(confirm_removals=True)
        self.assertEqual([r["dedup"] for r in self.plan["removals"]["trash"]], [gone])

    def test_the_question_is_the_content_hash_asked_of_the_reference_account(self):
        kept, gone = self.case()
        data = self.src.data[gone]
        del self.src.items[gone]
        self.apply(self.prepare(confirm_removals=True))
        import hashlib

        asked = [detail for call, detail in self.source.calls if call == "find"]
        self.assertEqual(asked, [hashlib.sha1(data).digest()])
        self.assertEqual(self.calls("trash"), [{"keys": [gone]}])

    def test_an_item_the_reference_trashed_is_trashed_although_the_reference_still_answers_for_it(self):
        kept, gone = self.case()
        self.src.items[gone]["x"] = 1
        request = self.prepare(confirm_removals=True)
        self.assertEqual([r["dedup"] for r in self.plan["removals"]["trash"]], [gone])
        code, events = self.apply(request)
        self.assertEqual(self.dst.items[gone]["x"], 1)
        self.assertEqual(of_type(events, "replicate_done")[0]["removals_still_in_reference"], 0)

    def test_a_question_that_fails_leaves_the_item_pending(self):
        kept, gone = self.case()
        del self.src.items[gone]
        self.source.find_error = HTTPError(400)
        code, events = self.apply(self.prepare(confirm_removals=True))
        self.assertEqual(code, 0)
        self.assertEqual(self.calls("trash"), [])
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["removals_unchecked"], done["trashed"]), (1, 0))
        self.assertIn(gone, self.ledger()["library"])
        self.assertNotIn("hidden", json.dumps(events))

    def test_a_rate_limited_question_ends_the_request_and_trashes_nothing(self):
        kept, gone = self.case()
        del self.src.items[gone]
        self.source.find_error = HTTPError(429)
        code, events = self.apply(self.prepare(confirm_removals=True))
        self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_RATE_LIMIT, "rate_limit"))
        self.assertEqual(self.calls("trash"), [])

    def test_the_reference_is_not_asked_without_confirmation(self):
        kept, gone = self.case()
        del self.src.items[gone]
        self.apply(self.prepare(confirm_removals=False))
        self.assertEqual([c for c, _ in self.source.calls if c == "find"], [])


class TitleFillTests(ApplyCase):
    """An album paired with the target's by title alone is the owner's call."""

    def setUp(self):
        super().setUp()
        self.a = self.src.add_item("a.jpg")
        self.src.add_album("Trip", [self.a])
        self.dst.items[self.a] = dict(self.src.items[self.a], k="dst-a")
        self.dst.data[self.a] = self.src.data[self.a]
        self.old = self.dst.add_album("Trip", [])
        self.dst.albums[self.old]["members"] = {}

    def test_without_allow_title_fills_a_title_matched_album_gets_nothing_and_no_pairing(self):
        request = self.prepare()
        self.assertEqual([(e["matched"], e["add"] != []) for e in self.plan["albums"]], [("title", True)])
        code, events = self.apply(request)
        self.assertEqual(code, 0)
        self.assertEqual(self.calls("add_media_to_album"), [])
        self.assertEqual(self.dst.albums[self.old]["members"], {})
        self.assertEqual(self.ledger()["albums"], {}, "no pairing is written")
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["title_fills_unconfirmed"], done["albums_filled"], done["album_adds"]), (1, 0, 0))
        (album,) = of_type(events, "replicate_album")
        self.assertEqual((album["matched"], album["held"], album["added"]), ("title", "title_unconfirmed", 0))

    def test_the_next_plan_still_says_title_so_the_owner_is_asked_again(self):
        self.apply(self.prepare())
        self.prepare()
        self.assertEqual([e["matched"] for e in self.plan["albums"]], ["title"])
        self.assertEqual(self.plan["summary"]["title_fills"], 1)

    def test_with_allow_title_fills_it_is_filled_and_paired(self):
        code, events = self.apply(self.prepare(allow_title_fills=True))
        self.assertEqual(code, 0)
        self.assertEqual(len(self.dst.albums[self.old]["members"]), 1)
        self.assertEqual(next(iter(self.ledger()["albums"].values()))["target"], self.old)
        (album,) = of_type(events, "replicate_album")
        self.assertEqual((album["matched"], album["added"]), ("title", 1))
        self.assertEqual(of_type(events, "replicate_done")[0]["title_fills_unconfirmed"], 0)
        # And now it is a ledger match, with or without the allowance.
        self.prepare()
        self.assertEqual([e["matched"] for e in self.plan["albums"]], ["ledger"])

    def test_a_plan_pointed_at_an_album_with_other_peoples_photos_is_refused_even_with_title_fills_confirmed(self):
        # The planner never fills such an album; a plan file that does is not the planner's.
        request = self.prepare(allow_title_fills=True)
        target = json.loads(Path(request["target"]).read_text())
        target["albums"][self.old]["others"] = 1
        Path(request["target"]).write_text(json.dumps(target))
        (entry,) = self.plan["albums"]
        self.assertEqual((entry["target"], entry["held"], entry["add"] != []), (self.old, None, True))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual(self.factory_calls, [])
        self.assertEqual(self.dst.albums[self.old]["members"], {})

    def test_an_album_with_other_peoples_photos_named_by_its_other_id_is_refused(self):
        # A snapshot files an album under its group id and also records a second id, its
        # "key", which Google accepts as well. Named by that one, the album's `others`
        # must not read as 0.
        request = self.prepare(allow_title_fills=True)
        target = json.loads(Path(request["target"]).read_text())
        target["albums"][self.old].update(others=1, key="other-id")
        Path(request["target"]).write_text(json.dumps(target))
        (entry,) = self.plan["albums"]
        entry["target"] = "other-id"
        Path(request["plan"]).write_text(json.dumps(self.plan))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual(self.factory_calls, [])
        self.assertEqual(self.dst.albums[self.old]["members"], {})

    def test_a_plan_naming_an_album_the_target_read_does_not_list_is_refused(self):
        request = self.prepare(allow_title_fills=True)
        (entry,) = self.plan["albums"]
        entry["target"] = "made-after-the-read"
        Path(request["plan"]).write_text(json.dumps(self.plan))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual(self.factory_calls, [])

    def test_a_ledger_matched_album_is_filled_without_the_allowance(self):
        self.apply(self.prepare(allow_title_fills=True))
        b = self.src.add_item("b.jpg")
        self.src.albums[next(iter(self.src.albums))]["members"][b] = "entry-b"
        self.src.albums[next(iter(self.src.albums))]["total"] = 2
        code, events = self.apply(self.prepare())
        self.assertEqual(code, 0)
        self.assertEqual(len(self.dst.albums[self.old]["members"]), 2)

    def test_a_new_album_is_created_without_the_allowance(self):
        del self.dst.albums[self.old]
        code, events = self.apply(self.prepare())
        self.assertEqual((code, len(self.dst.albums)), (0, 1))
        self.assertEqual(of_type(events, "replicate_album")[0]["matched"], "new")

    def test_a_shared_target_album_is_never_filled_even_when_allowed(self):
        self.dst.albums[self.old]["members"] = {"somebody-elses": "entry-x"}
        self.dst.albums[self.old]["others"] = 1
        self.dst.only["somebody-elses"] = {"n": "theirs.jpg", "s": 1, "t": 1}
        request = self.prepare(allow_title_fills=True)
        (entry,) = self.plan["albums"]
        self.assertEqual((entry["matched"], entry["target"]), ("new", None), "not a title candidate: a private album is created")
        self.apply(request)
        self.assertEqual(sorted(len(a["members"]) for a in self.dst.albums.values()), [1, 1])
        self.assertEqual(self.dst.albums[self.old]["members"], {"somebody-elses": "entry-x"})

    def test_a_target_album_holding_only_the_accounts_own_unhashed_photos_is_not_shared(self):
        # Its entries carry a hash while the canonical rows are unhashed: the snapshot
        # says others == 0 (the fake states it), so the album is a title candidate.
        del self.dst.albums[self.old]
        mine = self.dst.add_album("Trip", [], only=("own.jpg",), paired=("own.jpg",))
        self.assertEqual(self.dst.snapshot()["albums"][mine]["others"], 0)
        request = self.prepare(allow_title_fills=True)
        (entry,) = self.plan["albums"]
        self.assertEqual((entry["matched"], entry["target"], entry["held"]), ("title", mine, None))
        self.apply(request)
        self.assertEqual(len(self.dst.albums), 1, "no duplicate private album beside it")
        self.assertIn(self.a, self.dst.albums[mine]["members"])

    def test_the_allowance_must_be_a_boolean(self):
        code, events = self.apply({**self.prepare(), "allow_title_fills": "yes"})
        self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_REQUEST, "request"))


class MatchedGateTests(ApplyCase):
    """The plan file sits on disk between preview and apply: what `matched` says
    must not be able to skip the title confirmation."""

    def setUp(self):
        super().setUp()
        self.a = self.src.add_item("a.jpg")
        self.src.add_album("Trip", [self.a])
        self.dst.items[self.a] = dict(self.src.items[self.a], k="dst-a")
        self.dst.data[self.a] = self.src.data[self.a]
        self.old = self.dst.add_album("Trip", [])
        self.dst.albums[self.old]["members"] = {}

    def edit_plan(self, request, change):
        path = request["plan"]
        plan = json.loads(Path(path).read_text())
        change(plan["albums"][0])
        Path(path).write_text(json.dumps(plan))

    def refused(self, request):
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual(self.factory_calls, [], "refused before any sign-in")
        self.assertEqual(self.calls("add_media_to_album"), [])
        return events[-1]["message"]

    def test_a_missing_or_unknown_matched_with_a_target_needs_the_allowance_and_reports_title(self):
        for label, change in (("missing", lambda e: e.pop("matched")), ("unknown", lambda e: e.update(matched="friend")),
                              ("null", lambda e: e.update(matched=None))):
            with self.subTest(label):
                request = self.prepare()
                self.edit_plan(request, change)
                code, events = self.apply(request)
                self.assertEqual(code, 0, events[-1])
                self.assertEqual(self.calls("add_media_to_album"), [])
                self.assertEqual(self.dst.albums[self.old]["members"], {})
                self.assertEqual(self.ledger()["albums"] if os.path.exists(self.path("ledger.json")) else {}, {})
                (album,) = of_type(events, "replicate_album")
                self.assertEqual((album["matched"], album["held"], album["added"]), ("title", "title_unconfirmed", 0))
                self.assertEqual(of_type(events, "replicate_done")[0]["title_fills_unconfirmed"], 1)

    def test_with_the_allowance_an_unknown_matched_is_filled_and_reported_as_title(self):
        request = self.prepare(allow_title_fills=True)
        self.edit_plan(request, lambda e: e.update(matched="friend"))
        code, events = self.apply(request)
        self.assertEqual(code, 0, events[-1])
        self.assertEqual(len(self.dst.albums[self.old]["members"]), 1)
        self.assertEqual(of_type(events, "replicate_album")[0]["matched"], "title")

    def test_a_ledger_entry_the_ledger_does_not_pair_is_refused(self):
        request = self.prepare()
        self.edit_plan(request, lambda e: e.update(matched="ledger"))
        self.assertIn("ledger", self.refused(request))

    def test_a_ledger_entry_paired_with_another_target_is_refused(self):
        self.apply(self.prepare(allow_title_fills=True))
        other = self.dst.add_album("Elsewhere", [])
        self.factory_calls.clear()
        self.target.calls.clear()
        request = self.prepare()
        self.assertEqual([e["matched"] for e in self.plan["albums"]], ["ledger"])
        self.edit_plan(request, lambda e: e.update(target=other))
        self.refused(request)

    def test_a_ledger_entry_without_a_target_is_refused(self):
        self.apply(self.prepare(allow_title_fills=True))
        self.factory_calls.clear()
        self.target.calls.clear()
        request = self.prepare()
        self.edit_plan(request, lambda e: e.update(target=None))
        self.refused(request)

    def test_a_ledger_entry_the_ledger_pairs_is_filled_without_the_allowance(self):
        self.apply(self.prepare(allow_title_fills=True))
        b = self.src.add_item("b.jpg")
        album = self.src.albums[next(iter(self.src.albums))]
        album["members"][b], album["total"] = "entry-b", 2
        code, events = self.apply(self.prepare())
        self.assertEqual(code, 0, events[-1])
        self.assertEqual(len(self.dst.albums[self.old]["members"]), 2)
        self.assertEqual(of_type(events, "replicate_album")[0]["matched"], "ledger")

    def test_a_ledger_entry_may_name_the_target_by_the_key_the_create_returned(self):
        self.apply(self.prepare(allow_title_fills=True))
        request = self.prepare()
        # The ledger holds the id create_album returned; the snapshot knows the album's group id and its key.
        self.dst.albums[self.old]["key"] = "created-key"
        target = json.loads(Path(request["target"]).read_text())
        target["albums"][self.old]["key"] = "created-key"
        Path(request["target"]).write_text(json.dumps(target))
        ledger = self.ledger()
        next(iter(ledger["albums"].values()))["target"] = "created-key"
        Path(request["ledger"]).write_text(json.dumps(ledger))
        code, events = self.apply(request)
        self.assertEqual(code, 0, events[-1])

    def test_a_new_entry_with_a_target_is_refused(self):
        request = self.prepare(allow_title_fills=True)
        self.edit_plan(request, lambda e: e.update(matched="new"))
        self.assertIn("new", self.refused(request))

    def test_a_new_entry_without_a_target_still_creates(self):
        del self.dst.albums[self.old]
        code, events = self.apply(self.prepare())
        self.assertEqual((code, len(self.dst.albums)), (0, 1))
        self.assertEqual(of_type(events, "replicate_album")[0]["matched"], "new")


class FlagAndRemovalTests(ApplyCase):
    def test_archive_goes_in_batches_of_500_and_favourites_one_key_at_a_time(self):
        keys = [self.src.add_item(f"i{n}.jpg", archived=1, favourite=1 if n < 7 else 0) for n in range(1200)]
        for key in keys:
            self.dst.items[key] = dict(self.src.items[key], k=f"d-{key}", a=0, f=0)
            self.dst.data[key] = self.src.data[key]
        code, events = self.apply(self.prepare(threads=4))
        self.assertEqual(code, 0)
        self.assertEqual([len(c["keys"]) for c in self.calls("set_archived")], [500, 500, 200])
        self.assertTrue(all(c["value"] for c in self.calls("set_archived")))
        self.assertEqual(len(self.calls("set_favorite")), 7)
        self.assertEqual(of_type(events, "replicate_done")[0]["archived"], 1200)
        self.assertEqual(sum(i["a"] for i in self.dst.items.values()), 1200)

    def test_flags_are_cleared_as_well_as_set(self):
        a = self.src.add_item("a.jpg")
        self.dst.items[a] = dict(self.src.items[a], k="d", a=1, f=1)
        self.dst.data[a] = self.src.data[a]
        _, events = self.apply(self.prepare())
        self.assertEqual((self.dst.items[a]["a"], self.dst.items[a]["f"]), (0, 0))
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["unarchived"], done["unfavourited"]), (1, 1))

    def removal_case(self):
        kept = self.src.add_item("kept.jpg")
        gone = self.src.add_item("gone.jpg")
        self.src.add_album("Trip", [kept, gone])
        self.apply(self.prepare())
        del self.src.items[gone]
        album = self.src.albums[next(iter(self.src.albums))]
        album["members"].pop(gone)
        album["total"] = 1
        # Now the source dropped one: the target holds it, the ledger knows.
        return kept, gone

    def test_without_confirmation_nothing_is_trashed(self):
        kept, gone = self.removal_case()
        code, events = self.apply(self.prepare(confirm_removals=False))
        self.assertEqual(code, 0)
        self.assertEqual(self.calls("trash"), [])
        self.assertEqual(self.dst.items[gone]["x"], 0)
        done = of_type(events, "replicate_done")[0]
        # Trashing covers the album entry too, so "gone" is counted once.
        self.assertEqual((done["trashed"], done["removals_unconfirmed"]), (0, 1))

    def test_with_confirmation_the_target_item_is_trashed_and_the_ledger_forgets_it(self):
        kept, gone = self.removal_case()
        request = self.prepare(confirm_removals=True)
        self.assertEqual([r["dedup"] for r in self.plan["removals"]["trash"]], [gone])
        code, events = self.apply(request)
        self.assertEqual(code, 0)
        self.assertEqual([c["keys"] for c in self.calls("trash")], [[gone]])
        self.assertEqual(self.dst.items[gone]["x"], 1)
        done = of_type(events, "replicate_done")[0]
        self.assertEqual((done["trashed"], done["album_removals_unsupported"]), (1, 0))
        self.assertEqual(self.ledger()["library"], [kept])

    def album_removal_case(self):
        kept = self.src.add_item("kept.jpg")
        moved = self.src.add_item("moved.jpg")
        self.src.add_album("Trip", [kept, moved])
        self.apply(self.prepare())
        album = self.src.albums[next(iter(self.src.albums))]
        album["members"].pop(moved)
        album["total"] = 1
        return kept, moved

    def test_an_album_removal_is_counted_unsupported_and_stays_pending_run_after_run(self):
        kept, moved = self.album_removal_case()
        for confirm in (False, True, False, True):
            request = self.prepare(confirm_removals=confirm)
            self.assertEqual([(r["dedup"], r["target"] is not None) for r in self.plan["removals"]["album"]], [(moved, True)])
            self.assertEqual(self.plan["summary"]["album_removals"], 1)
            code, events = self.apply(request)
            done = of_type(events, "replicate_done")[0]
            self.assertEqual((code, done["trashed"]), (0, 0))
            self.assertEqual((done["removals_unconfirmed"], done["album_removals_unsupported"]), (1, 0) if not confirm else (0, 1))
            self.assertEqual(self.calls("trash"), [])
            self.assertIn(moved, self.ledger()["albums"][next(iter(self.src.albums))]["members"])

    def test_an_unconfirmed_removal_is_offered_again_and_a_confirmed_one_is_not(self):
        kept, gone = self.removal_case()
        for _ in range(3):
            request = self.prepare(confirm_removals=False)
            self.assertEqual([r["dedup"] for r in self.plan["removals"]["trash"]], [gone])
            code, events = self.apply(request)
            self.assertEqual(of_type(events, "replicate_done")[0]["removals_unconfirmed"], 1)
            self.assertIn(gone, self.ledger()["library"])
        request = self.prepare(confirm_removals=True)
        self.assertEqual([r["dedup"] for r in self.plan["removals"]["trash"]], [gone])
        self.apply(request)
        self.assertNotIn(gone, self.ledger()["library"])
        self.prepare()
        self.assertEqual(self.plan["removals"]["trash"], [])

    def test_a_failed_trash_call_leaves_the_removal_pending(self):
        kept, gone = self.removal_case()
        request = self.prepare(confirm_removals=True)

        def refuse(dedup_keys):
            raise HTTPError(400)

        self.target.api.move_remote_media_to_trash = refuse
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"]), (gpmc_bridge.EXIT_INTERNAL, "fatal"))
        self.assertIn(gone, self.ledger()["library"])
        self.assertEqual(self.dst.items[gone]["x"], 0)
        self.prepare()
        self.assertEqual([r["dedup"] for r in self.plan["removals"]["trash"]], [gone])

    def test_trashing_is_batched_by_500(self):
        for n in range(1001):
            self.src.add_item(f"i{n}.jpg")
        self.apply(self.prepare())
        self.src.items.clear()
        request = self.prepare(confirm_removals=True)
        # The alarm is for the app's sheet; it does not stop an applied removal.
        self.assertTrue(self.plan["removals"]["alarm"])
        self.apply(request)
        self.assertEqual([len(c["keys"]) for c in self.calls("trash")], [500, 500, 1])


class ConcurrencyTests(ApplyCase):
    def test_uploads_start_while_downloads_are_still_going(self):
        for n in range(3):
            self.src.add_item(f"i{n}.jpg", time_ms=1000 + n)
        first_upload_started = threading.Event()
        last_key = self.src.items[sorted(self.src.items, key=lambda d: self.src.items[d]["t"])[-1]]["k"]
        self.source.on_download = lambda key: wait_for(first_upload_started) if key == last_key else None
        self.target.on_upload = lambda name, path: first_upload_started.set()
        code, _ = self.apply(self.prepare(threads=2))
        self.assertEqual((code, len(self.dst.items)), (0, 3))

    def work_dir_bytes(self):
        total = 0
        for path in Path(self.path("work")).iterdir():
            try:
                total += path.stat().st_size
            except FileNotFoundError:
                pass  # removed between the listing and the stat: a sampler race, not a file
        return total

    def test_the_bytes_waiting_on_disk_stay_within_the_bound(self):
        for n in range(12):
            self.src.add_item(f"i{n}.jpg", size=10)
        size = len(next(iter(self.src.data.values())))
        peak = [0]
        lock = threading.Lock()

        def sample(*_):
            with lock:
                peak[0] = max(peak[0], self.work_dir_bytes())

        self.source.on_chunk = sample
        self.target.on_upload = lambda name, path: (sample(), time.sleep(0.02))
        code, _ = self.apply(self.prepare(max_temp_bytes=size * 2 + 1, threads=6))
        self.assertEqual((code, len(self.dst.items)), (0, 12))
        self.assertLessEqual(peak[0], size * 2 + 1)
        self.assertGreaterEqual(peak[0], size, "the sampler saw files")

    def test_a_single_file_larger_than_the_bound_still_goes_alone(self):
        big = self.src.add_item("big.jpg", size=50)
        self.src.add_item("small.jpg", size=1)
        seen = []
        self.target.on_upload = lambda name, path: seen.append((name, self.work_dir_bytes()))
        code, _ = self.apply(self.prepare(max_temp_bytes=100, threads=4))
        self.assertEqual((code, len(self.dst.items)), (0, 2))
        self.assertIn(big, self.dst.items)
        sizes = dict(seen)
        self.assertEqual(sizes["big.jpg"], len(self.src.data[big]), "nothing else was on disk beside it")

    def test_a_stop_during_the_copy_ends_with_stopped_and_leaves_no_file(self):
        for n in range(6):
            self.src.add_item(f"i{n}.jpg")
        stop = gpmc_bridge.StopSignal()

        def on_upload(name, path):
            stop.requested = True
            time.sleep(0.05)

        self.target.on_upload = on_upload
        code, events = self.apply(self.prepare(threads=3), stop=stop)
        self.assertEqual((code, events[-1]["type"]), (gpmc_bridge.EXIT_STOPPED, "stopped"))
        time.sleep(0.3)
        self.assertEqual(self.leftovers(), [])
        self.assertEqual(self.dst.albums, {})

    def test_a_stop_during_an_album_call_lets_it_finish_and_records_it(self):
        a = self.src.add_item("a.jpg")
        self.src.add_album("One", [a])
        self.src.add_album("Two", [a])
        stop = gpmc_bridge.StopSignal()
        self.target.on_album = lambda n, title: setattr(stop, "requested", True) if n == 1 else None
        code, events = self.apply(self.prepare(), stop=stop)
        self.assertEqual((code, events[-1]["type"]), (gpmc_bridge.EXIT_STOPPED, "stopped"))
        self.assertEqual(len(self.dst.albums), 1)
        self.assertEqual(len(self.ledger()["albums"]), 1)

    def test_stale_temp_files_of_a_killed_run_are_swept(self):
        Path(self.path("work")).mkdir()
        stale = Path(self.path("work")) / "replicate-dead.part"
        stale.write_bytes(b"x")
        other = Path(self.path("work")) / "keep.txt"
        other.write_bytes(b"x")
        self.src.add_item("a.jpg")
        self.apply(self.prepare())
        self.assertEqual(self.leftovers(), ["keep.txt"])


class QualityGuardTests(ApplyCase):
    def test_every_replicate_upload_is_the_free_pixel_xl_path(self):
        for n in range(5):
            self.src.add_item(f"i{n}.jpg")
        for threads in (1, 2, 5, 32):
            self.dst.items.clear()
            request = self.prepare(threads=threads)
            self.target.upload_calls.clear()
            self.apply(request)
            self.assertEqual(len(self.target.upload_calls), 5)
            for call in self.target.upload_calls:
                self.assertEqual((call["saver"], call["use_quota"]), (False, False), threads)
                self.assertEqual((call["threads"], call["force_upload"]), (1, False))
                (options,) = call["target"].values()
                self.assertEqual(set(options), {"hash", "filename"})
                self.assertIsNone(options["hash"])
                self.assertLessEqual(set(call), {"saver", "use_quota", "threads", "force_upload", "target", "progress_callback"})

    def test_one_call_site_builds_every_replicate_upload_from_upload_flags(self):
        source = (Path(replicate.__file__)).read_text()
        calls = re.findall(r"\.upload\((.*?)\n\s*\)", source, re.DOTALL)
        self.assertEqual(len(calls), 1)
        self.assertIn("**flags,", calls[0])
        self.assertEqual(re.findall(r"\b(?:saver|use_quota|quality|model|make)\s*=", calls[0]), [])
        self.assertIn('flags = host.upload_flags("original")', source)
        self.assertNotIn("add_to_existing_album", source)
        for name in ("copy_media", "save_to_library", "save_to_account"):
            self.assertNotIn(name, source, "no server-side copy exists in the code")


class OriginalAddressTests(ApplyCase):
    """The original of an item may sit at another address of the get_download_urls
    answer than gpmc documents; the SHA-1 of the bytes is the proof."""

    def given(self, name="clip.mp4", **kwargs):
        dedup = self.src.add_item(name, **kwargs)
        return dedup, self.src.items[dedup]["k"]

    def answer(self, key, **fields):
        """The answer for `key`: {"2.5": token, "3.5": token, ...} as field -> download address."""
        root = {}
        for field, token in fields.items():
            node = root
            *path, last = field.split(".")
            for part in path:
                node = node.setdefault(part, {})
            node[last] = download_url(token)
        self.source.answers[key] = {"1": {"5": root}}

    def run_copy(self, **extra):
        with self.assertLogs("replicate", level="INFO") as logs:
            logging.getLogger("replicate").info("keep assertLogs happy")
            code, events = self.apply(self.prepare(**extra))
        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        return events, logs.output

    def assert_no_address_leaks(self, events, lines):
        text = json.dumps(events) + "\n".join(lines)
        for leak in ("signed", "https://", "secret"):
            self.assertNotIn(leak, text)

    def test_a_video_with_its_original_under_field_3_is_copied_and_the_path_is_logged(self):
        dedup, key = self.given()
        self.answer(key, **{"3.5": "video"})
        self.source.served["video"] = self.src.data[dedup]
        events, lines = self.run_copy()
        self.assertEqual(of_type(events, "replicate_done")[0]["copied"], 1)
        self.assertEqual(self.dst.data[dedup], self.src.data[dedup])
        self.assertIn(f"original for {dedup} came from field 1.5.3.5 (googleusercontent.com)", "\n".join(lines))
        self.assert_no_address_leaks(events, lines)
        self.assertEqual(self.leftovers(), [])

    def test_the_documented_address_is_not_logged_when_it_serves_the_original(self):
        dedup, key = self.given("a.jpg")
        _, lines = self.run_copy()
        self.assertFalse([line for line in lines if "came from field" in line])

    def test_an_edited_photo_whose_hash_is_the_dedup_key_is_found_at_2_5_after_a_2_6_mismatch(self):
        # The real run's seventh failure: 1.5.2.6 existed and was not the file the key hashes.
        dedup, key = self.given("edited.jpg")
        self.answer(key, **{"2.6": "other", "2.5": "edited"})
        self.source.served["other"] = b"the untouched original, another hash"
        self.source.served["edited"] = self.src.data[dedup]
        events, lines = self.run_copy()
        self.assertEqual(of_type(events, "replicate_item_failed"), [])
        self.assertEqual(self.dst.data[dedup], self.src.data[dedup])
        self.assertIn(f"original for {dedup} came from field 1.5.2.5 (googleusercontent.com)", "\n".join(lines))
        self.assertEqual([c for c in self.source.calls if c[0] == "download"], [("download", "other"), ("download", "edited")])
        self.assert_no_address_leaks(events, lines)

    def test_candidates_are_tried_in_order_and_a_refused_one_is_dropped(self):
        dedup, key = self.given()
        self.answer(key, **{"2.5": "edited", "3.6": "first", "3.5": "second", "9": "other"})
        self.source.served.update({"first": 404, "second": b"nope", "other": self.src.data[dedup], "edited": b"edited bytes"})
        events, lines = self.run_copy()
        self.assertEqual([c[1] for c in self.source.calls if c[0] == "download"], ["first", "second", "other"])
        self.assertIn("came from field 1.5.9", "\n".join(lines))
        self.assertEqual(of_type(events, "replicate_done")[0]["copied"], 1)

    def test_wrong_bytes_are_never_uploaded_and_the_failure_says_it_is_not_the_original(self):
        dedup, key = self.given()
        self.answer(key, **{"2.5": "edited", "3.5": "other"})
        self.source.served.update({"edited": b"E" * 30, "other": b"short"})
        events, lines = self.run_copy()
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertEqual((failed["dedup"], failed["message"], failed["retryable"]), (dedup, NOT_ORIGINAL, False))
        self.assertEqual(self.target.upload_calls, [])
        self.assertEqual(self.dst.items, {})
        text = "\n".join(lines)
        size = len(self.src.data[dedup])
        self.assertIn(f"no original for {dedup}: 1.5.3.5 (googleusercontent.com) 5 of {size} bytes; 1.5.2.5 (googleusercontent.com) hash differs", text)
        self.assert_no_address_leaks(events, lines)
        self.assertEqual(self.leftovers(), [])

    def test_an_item_with_no_address_keeps_the_old_wording_and_logs_the_keys_only(self):
        dedup, key = self.given()
        self.source.answers[key] = {"1": {"5": {"1": "not an address", "9": {"1": "x"}}, "7": "secret value"}}
        events, lines = self.run_copy()
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertEqual((failed["message"], failed["retryable"]), (NO_ADDRESS, False))
        text = "\n".join(lines)
        self.assertIn(f"no download address for {dedup}; answer: 1.5.1=text(14) 1.5.9.1=text(1) 1.7=text(12)", text)
        self.assertNotIn("not an address", text)
        self.assertNotIn("secret value", text)
        self.assertEqual(self.target.upload_calls, [])

    def test_a_transfer_cut_before_its_declared_length_can_be_tried_again(self):
        # Google declared the whole file and the connection ended early: a transfer failure, not another file.
        dedup, key = self.given()
        size = len(self.src.data[dedup])
        self.answer(key, **{"2.6": "cut"})
        self.source.served["cut"] = (self.src.data[dedup][:size - 1], size)
        events, lines = self.run_copy()
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertEqual((failed["message"], failed["retryable"]), ("the download ended before the whole file arrived", True))
        self.assertIn(f"no original for {dedup}: 1.5.2.6 (googleusercontent.com) network error", "\n".join(lines))
        self.assertEqual(self.target.upload_calls, [])

    def test_a_declared_length_of_encoded_bytes_does_not_make_a_whole_file_look_cut(self):
        # Asked for identity, a server may still encode; the declared length then counts
        # bytes on the wire, not the file's, and says nothing about a cut. The hash decides.
        dedup, key = self.given()
        size = len(self.src.data[dedup])
        self.answer(key, **{"2.6": "encoded"})
        self.source.served["encoded"] = (self.src.data[dedup], size + 20, "gzip")
        events, lines = self.run_copy()
        self.assertEqual(of_type(events, "replicate_item_failed"), [])
        self.assertEqual(len(self.target.upload_calls), 1)

    def test_a_complete_file_smaller_than_the_recorded_size_is_another_file(self):
        # The size in the read is Google's metadata; a whole answer that is shorter is not a cut transfer.
        dedup, key = self.given()
        size = len(self.src.data[dedup])
        self.answer(key, **{"2.6": "small"})
        self.source.served["small"] = (self.src.data[dedup][:size - 1], size - 1)
        events, lines = self.run_copy()
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertEqual((failed["message"], failed["retryable"]), (NOT_ORIGINAL, False))
        self.assertIn(f"1.5.2.6 (googleusercontent.com) {size - 1} of {size} bytes", "\n".join(lines))

    def test_an_answer_with_nothing_under_1_5_logs_none(self):
        dedup, key = self.given()
        self.source.answers[key] = {"2": "x"}
        _, lines = self.run_copy()
        self.assertIn(f"no download address for {dedup}; answer: 2=text(1)", "\n".join(lines))

    def test_an_address_off_the_google_hosts_is_not_a_candidate(self):
        dedup, key = self.given()
        self.source.answers[key] = {"1": {"5": {"3": {"5": "https://evil.test/x", "6": "http://lh3.googleusercontent.com/x"}}}}
        events, _ = self.run_copy()
        self.assertEqual([e["message"] for e in of_type(events, "replicate_item_failed")], [NO_ADDRESS])
        self.assertEqual([c for c in self.source.calls if c[0] == "download"], [])

    def test_at_most_four_candidates_are_tried(self):
        dedup, key = self.given()
        self.answer(key, **{f"3.{n}": f"t{n}" for n in range(1, 8)})
        for n in range(1, 8):
            self.source.served[f"t{n}"] = b"wrong"
        events, lines = self.run_copy()
        self.assertEqual([c[1] for c in self.source.calls if c[0] == "download"], ["t6", "t5", "t1", "t2"])
        self.assertEqual(len(re.findall(r"1\.5\.3\.\d \(", "\n".join(lines))), 4)
        self.assertEqual([e["message"] for e in of_type(events, "replicate_item_failed")], [NOT_ORIGINAL])

    def test_a_candidate_larger_than_the_item_is_abandoned_early(self):
        dedup, key = self.given()
        self.answer(key, **{"2.6": "huge", "2.5": "good"})
        self.source.served.update({"huge": b"x" * (6 * 1024 * 1024), "good": self.src.data[dedup]})
        chunks = []
        self.source.on_chunk = lambda: chunks.append(1)
        with mock.patch.object(replicate, "SIZE_SLACK_MIN", 16):
            events, lines = self.run_copy()
        self.assertEqual(of_type(events, "replicate_done")[0]["copied"], 1)
        self.assertEqual(len(chunks), 2, "one chunk of the huge candidate, then the good one")
        self.assertIn("came from field 1.5.2.5", "\n".join(lines))

    def test_a_candidate_that_is_too_large_is_named_when_nothing_matches(self):
        dedup, key = self.given()
        self.answer(key, **{"2.6": "huge"})
        self.source.served["huge"] = b"x" * (6 * 1024 * 1024)
        with mock.patch.object(replicate, "SIZE_SLACK_MIN", 16):
            events, lines = self.run_copy()
        self.assertEqual([e["message"] for e in of_type(events, "replicate_item_failed")], [NOT_ORIGINAL])
        self.assertIn("1.5.2.6 (googleusercontent.com) larger than expected", "\n".join(lines))

    def test_a_stop_in_the_middle_of_a_candidate_ends_the_request_and_uploads_nothing(self):
        dedup, key = self.given()
        self.answer(key, **{"2.6": "first", "3.5": "second"})
        self.source.served.update({"first": b"wrong", "second": self.src.data[dedup]})
        stop = gpmc_bridge.StopSignal()
        self.source.on_chunk = lambda: setattr(stop, "requested", True)
        with self.assertLogs("replicate", level="INFO"):
            logging.getLogger("replicate").info("keep assertLogs happy")
            code, events = self.apply(self.prepare(), stop=stop)
        self.assertEqual((code, events[-1]["type"]), (gpmc_bridge.EXIT_STOPPED, "stopped"))
        self.assertEqual(self.target.upload_calls, [])
        self.assertEqual([c[1] for c in self.source.calls if c[0] == "download"], ["first"])
        self.assertEqual(self.leftovers(), [])

    def test_a_429_on_a_later_candidate_still_ends_the_request_as_a_rate_limit(self):
        dedup, key = self.given()
        self.answer(key, **{"2.6": "first", "3.5": "second"})
        self.source.served.update({"first": b"wrong", "second": 429})
        code, events = self.apply(self.prepare())
        self.assertEqual((code, events[-1]["type"], events[-1]["kind"]), (gpmc_bridge.EXIT_RATE_LIMIT, "fatal", "rate_limit"))
        self.assertEqual(of_type(events, "replicate_item_failed"), [])
        self.assertEqual(self.leftovers(), [])

    def test_a_transient_failure_on_the_only_address_stays_retryable(self):
        dedup, key = self.given()
        self.answer(key, **{"2.6": "first", "3.5": "second"})
        self.source.served.update({"first": 503, "second": b"wrong"})
        events, _ = self.run_copy()
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertTrue(failed["retryable"])
        self.assertNotEqual(failed["message"], NOT_ORIGINAL)

    def test_every_failed_copy_leaves_exactly_one_line_with_its_key_and_message(self):
        bad_hash = self.src.add_item("badhash.jpg")
        self.source.corrupt.add(self.src.items[bad_hash]["k"])
        refused = self.src.add_item("refused.jpg")
        self.target.failing["refused.jpg"] = "413 Client Error: Request Entity Too Large for url: https://photos.example/u?token=hidden"
        missing = self.src.add_item("missing.jpg")
        self.source.statuses[self.src.items[missing]["k"]] = 404
        dedup, key = self.given()
        self.source.answers[key] = {"1": {"5": {}}}
        events, lines = self.run_copy()
        failed = of_type(events, "replicate_item_failed")
        self.assertEqual(len(failed), 4)
        for event in failed:
            wanted = f"copy of {event['dedup']} failed: {event['message']}"
            self.assertEqual(len([line for line in lines if line.endswith(wanted)]), 1, wanted)
        self.assertEqual(len([line for line in lines if " failed: " in line]), 4)
        self.assertNotIn("hidden", "\n".join(lines))


class SharingStateTests(ApplyCase):
    """Apply judges a target album by the sharing state in the read it is given."""

    def setUp(self):
        super().setUp()
        self.keys = [self.src.add_item(f"{number}.jpg") for number in range(13)]
        self.src.add_album("Trip", self.keys)
        *own, self.d, self.e = self.keys
        for index, key in enumerate(own):
            self.dst.items[key] = dict(self.src.items[key], k=f"dst-{index}")
            self.dst.data[key] = self.src.data[key]
        self.old = self.dst.add_album("Trip", own)
        # One photo of twelve is in the album and not in the library, as read on a real
        # account (there at most 0.66% of an album).
        self.dst.albums[self.old]["members"][self.d] = "entry-d"
        self.dst.albums[self.old].update(total=12, others=1, sharing=1)

    def test_a_private_album_is_filled_after_the_title_confirmation_and_no_second_album_is_made(self):
        request = self.prepare(allow_title_fills=True)
        (entry,) = self.plan["albums"]
        self.assertEqual((entry["target"], entry["matched"], entry["held"], entry["add"]), (self.old, "title", None, [self.e]))
        code, events = self.apply(request)
        self.assertEqual(code, 0)
        self.assertEqual(list(self.dst.albums), [self.old])
        self.assertEqual(set(self.dst.albums[self.old]["members"]), set(self.keys))
        self.assertEqual(self.calls("create_album"), [])

    def test_without_the_confirmation_nothing_is_added(self):
        code, events = self.apply(self.prepare())
        self.assertEqual(code, 0)
        self.assertEqual(self.calls("add_media_to_album"), [])
        self.assertEqual(list(self.dst.albums), [self.old])

    def test_a_target_read_that_says_the_album_is_shared_refuses_the_fill(self):
        # The plan was made from a read in which the album was private; the read apply is
        # given says it is shared, and the read wins.
        for state in (2, None):
            with self.subTest(state=state):
                request = self.prepare(allow_title_fills=True)
                target = json.loads(Path(request["target"]).read_text())
                target["albums"][self.old]["sharing"] = state
                Path(request["target"]).write_text(json.dumps(target))
                self.factory_calls.clear()
                code, events = self.apply(request)
                self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
                self.assertEqual(self.factory_calls, [])

    def test_a_record_without_the_sharing_field_is_never_filled_from_the_pages_to_the_apply(self):
        # End to end through the real read: the page's record has no field 2.14.
        self.dst.albums[self.old]["sharing"] = "absent"
        self.dst.albums[self.old]["members"].pop(self.d)
        self.dst.albums[self.old].update(total=11, others=0)
        code, events = self.apply({"command": "snapshot", "auth_data": self.dst.auth, "out": self.path("read.json")})
        self.assertEqual(code, 0, events[-1])
        target = json.loads(Path(self.path("read.json")).read_text())
        (album_id,) = target["albums"]
        self.assertIsNone(target["albums"][album_id]["sharing"])
        result = replicate.plan_replicate(self.src.snapshot(), target, None, ALL)
        self.assertEqual((result["albums"], result["held"]["album_create"]), ([], "target_incomplete"))
        # A plan made from a read in which the album was private, applied against this
        # read: one that creates beside the unread album is refused,
        self.dst.albums[self.old]["sharing"] = 1
        request = self.prepare(allow_title_fills=True)
        Path(request["target"]).write_text(json.dumps(target))
        plan = json.loads(Path(request["plan"]).read_text())
        plan["albums"][0].update(target=None, matched="new")
        Path(request["plan"]).write_text(json.dumps(plan))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertIn("holds back", events[-1]["message"])
        self.assertEqual(self.factory_calls, [])
        # and so is one that names it.
        request = self.prepare(allow_title_fills=True)
        Path(request["target"]).write_text(json.dumps(target))
        plan = json.loads(Path(request["plan"]).read_text())
        plan["albums"][0].update(target=album_id, matched="title", add=[self.d, self.e])
        Path(request["plan"]).write_text(json.dumps(plan))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual(self.factory_calls, [])

    def test_a_read_of_this_version_whose_album_lost_its_sharing_state_is_refused(self):
        # `shape` is written only by a read that also writes `sharing`: an album with one
        # and not the other is not an old read, and is not judged like one.
        request = self.prepare(allow_title_fills=True)
        target = json.loads(Path(request["target"]).read_text())
        del target["albums"][self.old]["sharing"]
        target["albums"][self.old].update(others=0, shape=["2.14.1=1"])
        target["albums"][self.old]["members"].pop(self.d)
        Path(request["target"]).write_text(json.dumps(target))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual(self.factory_calls, [])

    def test_a_target_read_without_the_sharing_state_falls_back_to_the_count(self):
        request = self.prepare(allow_title_fills=True)
        target = json.loads(Path(request["target"]).read_text())
        del target["albums"][self.old]["sharing"]
        Path(request["target"]).write_text(json.dumps(target))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual(self.factory_calls, [])


class HeldAlbumTests(ApplyCase):
    """A held entry is never created or filled, and a plan file that says otherwise is refused."""

    def setUp(self):
        super().setUp()
        self.a = self.src.add_item("a.jpg")
        self.b = self.src.add_item("b.jpg")
        self.src.add_album("Held", [self.a])
        self.src.add_album("Made", [self.b])
        # The target already holds a.jpg inside an album it has no title for.
        self.dst.items[self.a] = {"k": "dst-a", "n": "a.jpg", "s": 1, "t": 1, "a": 0, "f": 0, "x": 0, "q": 0, "l": 0}
        self.dst.data[self.a] = self.src.data[self.a]

    def request(self, **extra):
        request = self.prepare(**extra)
        snapshot = json.loads(Path(request["target"]).read_text())
        return request, snapshot

    def with_untitled(self):
        target = self.dst.snapshot()
        target["untitled"] = 1
        target["untitled_albums"] = {"u1": {"total": 1, "members": {self.a: "entry-u1"}}}
        Path(self.path("target.json")).write_text(json.dumps(target))
        source = json.loads(Path(self.path("source.json")).read_text())
        plan = replicate.plan_replicate(source, target, None, ALL)
        Path(self.path("plan.json")).write_text(json.dumps(plan))
        return plan

    def test_the_held_album_is_neither_created_nor_filled_and_the_other_is_created(self):
        request = self.prepare()
        plan = self.with_untitled()
        self.assertEqual(plan["summary"]["albums_held_untitled"], 1)
        code, events = self.apply(request)
        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual([a["title"] for a in self.dst.albums.values()], ["Made"])
        reported = {e["title"]: (e["created"], e.get("held")) for e in of_type(events, "replicate_album")}
        self.assertEqual(reported, {"Held": (False, "target_untitled"), "Made": (True, None)})
        self.assertEqual(of_type(events, "replicate_done")[0]["albums_created"], 1)
        self.assertEqual(sorted(self.ledger()["albums"]), [next(k for k, v in self.src.albums.items() if v["title"] == "Made")])

    def test_planning_again_after_the_run_has_only_the_held_album_left_and_is_empty(self):
        request = self.prepare()
        self.with_untitled()
        self.apply(request)
        target = self.dst.snapshot()  # read again after the run
        target["untitled_albums"] = {"u1": {"total": 1, "members": {self.a: "entry-u1"}}}
        plan = replicate.plan_replicate(self.src.snapshot(), target, self.ledger(), ALL)
        self.assertEqual([(e["title"], e["held"]) for e in plan["albums"] if e["held"]], [("Held", "target_untitled")])
        self.assertTrue(replicate.is_empty(plan))

    def test_a_tampered_held_entry_with_photos_to_add_is_refused_before_any_sign_in(self):
        request = self.prepare()
        plan = self.with_untitled()
        held = next(e for e in plan["albums"] if e["held"])
        for change in ({"add": [self.a]}, {"target": "t1"}, {"held": "something-else"}, {"held": "target_shared"}):
            tampered = json.loads(json.dumps(plan))
            next(e for e in tampered["albums"] if e["held"]).update(change)
            Path(request["plan"]).write_text(json.dumps(tampered))
            self.factory_calls.clear()
            code, events = self.apply(request)
            self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"), change)
            self.assertEqual(self.factory_calls, [])
        self.assertEqual(held["add"], [])
        self.assertEqual(self.dst.albums, {})

    def test_an_older_target_read_that_only_counts_untitled_albums_refuses_any_creation(self):
        request = self.prepare()
        target = json.loads(Path(request["target"]).read_text())
        target["untitled"] = 1
        target.pop("untitled_albums", None)
        Path(request["target"]).write_text(json.dumps(target))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual((self.factory_calls, self.dst.albums), ([], {}))

    def test_a_plan_whose_hold_was_taken_off_is_refused_from_the_target_read(self):
        # The hold is derived again at apply from the snapshot the plan was made from.
        request = self.prepare()
        plan = self.with_untitled()
        next(e for e in plan["albums"] if e["held"]).update(held=None, add=[self.a])
        plan["albums"][0].pop("would_add", None)
        Path(request["plan"]).write_text(json.dumps(plan))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual((self.factory_calls, self.dst.albums), ([], {}))

    def test_the_hold_is_derived_from_the_reference_album_not_from_the_plans_own_list(self):
        # The untitled album is all of a.jpg; the reference album is a.jpg and c.jpg. A plan
        # file that creates the album from c.jpg alone shares nothing with the untitled
        # album by its own list, and is still the album the hold exists for.
        c = self.src.add_item("c.jpg")
        held = next(sid for sid, album in self.src.albums.items() if album["title"] == "Held")
        self.src.albums[held]["members"][c] = "entry-c"
        self.src.albums[held]["total"] = 2
        request = self.prepare()
        plan = self.with_untitled()
        entry = next(e for e in plan["albums"] if e["held"])
        entry.update(held=None, add=[c])
        entry.pop("would_add", None)
        Path(request["plan"]).write_text(json.dumps(plan))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual((self.factory_calls, self.dst.albums), ([], {}))

    def test_a_creation_for_an_album_the_reference_read_does_not_list_is_refused(self):
        request = self.prepare()
        plan = json.loads(Path(request["plan"]).read_text())
        next(e for e in plan["albums"] if e["target"] is None)["source"] = "not-in-the-reference-read"
        Path(request["plan"]).write_text(json.dumps(plan))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual((self.factory_calls, self.dst.albums), ([], {}))

    def test_a_creation_against_a_target_read_that_is_not_complete_is_refused(self):
        # The planner holds every creation then; a plan file that creates one is not the planner's.
        request = self.prepare()
        target = json.loads(Path(request["target"]).read_text())
        target["complete"] = False
        Path(request["target"]).write_text(json.dumps(target))
        self.factory_calls.clear()
        code, events = self.apply(request)
        self.assertEqual((code, events[-1]["type"], events[-1].get("kind")), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
        self.assertEqual((self.factory_calls, self.dst.albums), ([], {}))

    def test_a_shared_hold_with_photos_to_add_is_refused_the_same_way(self):
        request = self.prepare()
        plan = json.loads(Path(request["plan"]).read_text())
        plan["albums"][0].update(held="target_shared", add=[self.a], target="t1")
        Path(request["plan"]).write_text(json.dumps(plan))
        self.assertEqual(self.apply(request)[0], gpmc_bridge.EXIT_REQUEST)

    def test_a_held_entry_that_slips_past_validation_is_still_never_created(self):
        # Defence in depth: with validation out of the way, apply still adds nothing to a held entry.
        request = self.prepare()
        plan = self.with_untitled()
        for entry in plan["albums"]:
            if entry["held"]:
                entry["add"] = [self.a]
        Path(request["plan"]).write_text(json.dumps(plan))
        with mock.patch.object(replicate, "_check_plan", lambda plan, *args, **kwargs: plan):
            code, events = self.apply(request)
        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual([a["title"] for a in self.dst.albums.values()], ["Made"])


class CopyBoundTests(ApplyCase):
    def test_a_file_slightly_larger_than_its_reported_size_is_still_copied(self):
        a = self.src.add_item("a.jpg", size=40)
        self.src.items[a]["s"] = len(self.src.data[a]) - 7
        code, events = self.apply(self.prepare())
        self.assertEqual(code, 0)
        self.assertIn(a, self.dst.items)
        self.assertEqual(of_type(events, "replicate_done")[0]["copied"], 1)

    def test_a_file_far_larger_than_its_reported_size_is_refused_as_too_large(self):
        a = self.src.add_item("a.jpg", size=40)
        self.src.items[a]["s"] = 5
        with mock.patch.object(replicate, "SIZE_SLACK_MIN", 16):
            code, events = self.apply(self.prepare())
        self.assertEqual(code, 0)
        self.assertNotIn(a, self.dst.items)
        (failed,) = of_type(events, "replicate_item_failed")
        self.assertEqual(failed["message"], NOT_ORIGINAL)

    def test_the_fetches_are_submitted_through_a_window_of_twice_the_threads(self):
        for n in range(30):
            self.src.add_item(f"i{n}.jpg")
        outstanding, peak, lock = [0], [0], threading.Lock()
        real = replicate.ThreadPoolExecutor

        class Counting(real):
            def submit(self, fn, *args, **kwargs):
                counted = "down" in (self._thread_name_prefix or "")
                if counted:
                    with lock:
                        outstanding[0] += 1
                        peak[0] = max(peak[0], outstanding[0])
                future = super().submit(fn, *args, **kwargs)
                if counted:
                    def release(_):
                        with lock:
                            outstanding[0] -= 1

                    future.add_done_callback(release)
                return future

        self.source.on_download = lambda key: time.sleep(0.005)
        with mock.patch.object(replicate, "ThreadPoolExecutor", Counting):
            code, events = self.apply(self.prepare(threads=2))
        self.assertEqual(code, 0)
        self.assertEqual(of_type(events, "replicate_done")[0]["copied"], 30)
        self.assertLessEqual(peak[0], 4)
        self.assertGreaterEqual(peak[0], 2)

    def test_a_real_stop_request_in_the_copy_ends_it_and_leaves_no_file(self):
        for n in range(8):
            self.src.add_item(f"i{n}.jpg")
        stop = gpmc_bridge.StopSignal()
        fired = []

        def request_stop(key):
            # StopSignal.request() is what the SIGTERM handler calls: it sets the
            # flag and raises StopRequested where it lands (here a download worker).
            if not fired:
                fired.append(key)
                stop.request()

        self.source.on_download = request_stop
        code, events = self.apply(self.prepare(threads=2), stop=stop)
        self.assertEqual((code, events[-1]["type"]), (gpmc_bridge.EXIT_STOPPED, "stopped"))
        time.sleep(0.3)
        self.assertEqual(self.leftovers(), [])
        self.assertLess(len(self.dst.items), 8)
        self.assertNotIn("replicate_done", [e["type"] for e in events])


class ServeTests(ApplyCase):
    def test_in_a_serve_session_both_accounts_keep_their_clients(self):
        import io

        a = self.src.add_item("a.jpg")
        self.src.add_album("Trip", [a])
        request = self.prepare()
        built = []

        def factory(auth_data, timeout):
            built.append(auth_data)
            return self.source if auth_data == self.src.auth else self.target

        events = []
        text = "".join(json.dumps(r) + "\n" for r in (request, request))
        with mock.patch.object(gpmc_bridge, "_db_update_parser", lambda: parse_world):
            code = gpmc_bridge.serve(io.StringIO(text), events.append, gpmc_bridge.StopSignal(), client_factory=factory)
        self.assertEqual(code, 0)
        # Each credential signs in once for the session, not once per request,
        # and the reference does not displace the target's client.
        self.assertEqual(sorted(built), sorted([self.dst.auth, self.src.auth]))
        served = of_type(events, "served")
        self.assertEqual([e["code"] for e in served], [0, 0])
        self.assertEqual(len(of_type(events, "replicate_done")), 2)
        self.assertEqual(len(self.dst.items), 1)

    def test_switching_targets_does_not_sign_the_reference_in_again(self):
        import io

        self.src.add_item("a.jpg")
        first = self.prepare()
        other = Account("dst2@example.com")
        other_client = TargetClient(other)
        second = dict(first, auth_data=other.auth, plan=self.path("plan2.json"), target=self.path("target2.json"), ledger=self.path("ledger2.json"))
        target2 = other.snapshot()
        Path(second["target"]).write_text(json.dumps(target2))
        plan2 = replicate.plan_replicate(self.src.snapshot(), target2, None, ALL)
        Path(second["plan"]).write_text(json.dumps(plan2))
        built, closed = [], []

        def factory(auth_data, timeout):
            built.append(auth_data)
            return {self.src.auth: self.source, self.dst.auth: self.target, other.auth: other_client}[auth_data]

        events = []
        text = "".join(json.dumps(r) + "\n" for r in (first, second, first))
        with mock.patch.object(gpmc_bridge, "_db_update_parser", lambda: parse_world), \
                mock.patch.object(gpmc_bridge, "_close_sessions", lambda client: closed.append(client)):
            code = gpmc_bridge.serve(io.StringIO(text), events.append, gpmc_bridge.StopSignal(), client_factory=factory)
        self.assertEqual(code, 0)
        self.assertEqual([e["code"] for e in of_type(events, "served")], [0, 0, 0])
        self.assertEqual(built.count(self.src.auth), 1, "the reference signed in once for three requests")
        self.assertEqual(built, [self.dst.auth, self.src.auth, other.auth, self.dst.auth])
        self.assertNotIn(self.source, closed[:-1], "the reference was kept while the target changed")


if __name__ == "__main__":
    unittest.main()
