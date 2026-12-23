"""Replicate through the Android adapter, against the fake Google of the bridge tests."""
import json
import logging
import pathlib
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "Bridge"), str(ROOT / "Bridge/tests"), str(ROOT / "Android/app/src/main/python")]
import android_bridge  # noqa: E402
import gpmc_bridge  # noqa: E402
import replicate  # noqa: E402
from replicate_world import Account, HTTPError, SourceClient, TargetClient, parse_world  # noqa: E402


class Listener:
    def __init__(self): self.events = []
    def event(self, event): self.events.append(json.loads(event))
    def of(self, kind): return [event for event in self.events if event["type"] == kind]


class Cancellation:
    def __init__(self, value=False): self.value = value
    def get(self): return self.value


class ReplicateCase(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dir = pathlib.Path(temp.name)
        self.src, self.dst = Account("ref@example.com"), Account("dst@example.com")
        self.source, self.target = SourceClient(self.src), TargetClient(self.dst)
        parser = patch.object(gpmc_bridge, "_db_update_parser", lambda: parse_world)
        parser.start()
        self.addCleanup(parser.stop)

    def factory(self, auth_data, timeout):
        return self.source if auth_data == self.src.auth else self.target

    def request(self, payload, listener, cancellation=None):
        return android_bridge.replicate(json.dumps(payload), listener, cancellation or Cancellation(), client_factory=self.factory)

    def path(self, name):
        return str(self.dir / name)

    def apply_request(self):
        source, target = self.src.snapshot(), self.dst.snapshot()
        written = pathlib.Path(self.path("ledger.json"))
        ledger = json.loads(written.read_text()) if written.exists() else None
        pathlib.Path(self.path("source.json")).write_text(json.dumps(source))
        pathlib.Path(self.path("target.json")).write_text(json.dumps(target))
        plan = replicate.plan_replicate(source, target, ledger, {name: True for name in replicate.SCOPES})
        pathlib.Path(self.path("plan.json")).write_text(json.dumps(plan))
        return {"command": "replicate-apply", "auth_data": self.dst.auth, "source_auth_data": self.src.auth,
                "plan": self.path("plan.json"), "source": self.path("source.json"), "target": self.path("target.json"),
                "ledger": self.path("ledger.json"), "work_dir": self.path("work"), "threads": 2,
                "confirm_removals": False, "allow_title_fills": False, "max_temp_bytes": 1 << 20, "timeout": 60}

    def test_snapshot_plan_and_apply_copy_at_original_quality(self):
        self.src.add_item("a.jpg")
        self.src.add_item("b.jpg")
        listener = Listener()
        # The fake reference only serves downloads: its library is read through a second fake.
        serving = self.factory
        self.factory = lambda auth, timeout: TargetClient(self.src if auth == self.src.auth else self.dst)
        for auth, name in ((self.src.auth, "source"), (self.dst.auth, "target")):
            self.assertEqual(self.request({"command": "snapshot", "auth_data": auth, "out": self.path(name + ".json"), "timeout": 60}, listener), 0)
        self.factory = serving
        code = self.request({"command": "replicate-plan", "source": self.path("source.json"), "target": self.path("target.json"),
                             "ledger": self.path("ledger.json"), "out": self.path("plan.json")}, listener)
        self.assertEqual(code, 0)
        self.assertEqual(listener.of("plan")[0]["summary"]["copy"], 2)
        code = self.request({"command": "replicate-apply", "auth_data": self.dst.auth, "source_auth_data": self.src.auth,
                             "plan": self.path("plan.json"), "source": self.path("source.json"), "target": self.path("target.json"),
                             "ledger": self.path("ledger.json"), "work_dir": self.path("work")}, listener)
        self.assertEqual(code, 0)
        self.assertEqual(listener.of("replicate_done")[0]["copied"], 2)
        self.assertEqual(len(self.target.upload_calls), 2)
        for call in self.target.upload_calls:
            self.assertIs(call["saver"], False)
            self.assertIs(call["use_quota"], False)

    def test_a_cancelled_request_never_signs_in(self):
        self.src.add_item("a.jpg")
        made = []
        self.factory = lambda auth, timeout: made.append(auth)
        code = self.request({"command": "snapshot", "auth_data": self.src.auth, "out": self.path("s.json")}, Listener(), Cancellation(True))
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(made, [])

    def test_a_429_that_gpmc_swallows_during_an_upload_holds_the_run(self):
        # gpmc 0.9.0 logs a failed upload and returns {}; the adapter disables
        # logging, so the bridge's own reading of the reason sees nothing.
        for index in range(5):
            self.src.add_item(f"{index}.jpg")

        def refuse(*args, **kwargs):
            raise HTTPError(429)
        self.target.api.get_upload_token = refuse

        def upload(target, progress_callback=None, **kwargs):
            try:
                self.target.api.get_upload_token("hash", 1)
            except Exception as error:
                logging.getLogger("rich").error(f"Error uploading file {next(iter(target))}: {error}")
            return {}
        self.target.upload = upload
        listener = Listener()
        code = self.request(self.apply_request(), listener)
        self.assertEqual(code, gpmc_bridge.EXIT_RATE_LIMIT)
        self.assertEqual([event["kind"] for event in listener.of("fatal")], ["rate_limit"])
        self.assertEqual(listener.of("replicate_done"), [])

    def test_another_refused_upload_fails_only_its_item(self):
        self.src.add_item("a.jpg")

        def refuse(*args, **kwargs):
            raise HTTPError(413)
        self.target.api.get_upload_token = refuse

        def upload(target, progress_callback=None, **kwargs):
            try:
                self.target.api.get_upload_token("hash", 1)
            except Exception:
                pass
            return {}
        self.target.upload = upload
        listener = Listener()
        self.assertEqual(self.request(self.apply_request(), listener), 0)
        self.assertEqual(listener.of("replicate_done")[0]["failed"], 1)

    def test_a_cancel_ends_an_upload_in_flight_before_it_commits(self):
        self.src.add_item("a.jpg")
        cancellation = Cancellation()
        outcome = {}

        def upload(target, progress_callback=None, **kwargs):
            cancellation.value = True
            try:
                progress_callback({"phase": "uploading", "path": "x", "bytes_completed": 1, "bytes_total": 2})
            except BaseException as error:
                outcome["raised"] = type(error)
                raise
            outcome["committed"] = True
            return {}
        self.target.upload = upload
        listener = Listener()
        self.assertEqual(self.request(self.apply_request(), listener, cancellation), gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(outcome, {"raised": gpmc_bridge.StopRequested})

    def test_no_upload_thread_outlives_the_request(self):
        # The worker frees the accounts when the call returns: an upload still
        # running then would overlap a backup, or a signed-out account.
        self.src.add_item("a.jpg")
        cancellation = Cancellation()
        release = threading.Event()
        started = threading.Event()

        def upload(target, progress_callback=None, **kwargs):
            started.set()
            release.wait(10)
            return {}
        self.target.upload = upload

        def cancel():
            started.wait(10)
            cancellation.value = True
            threading.Timer(0.5, release.set).start()
        threading.Thread(target=cancel).start()
        code = self.request(self.apply_request(), Listener(), cancellation)
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual([thread.name for thread in threading.enumerate() if thread.name.startswith("replicate-")], [])

    def test_a_cancel_during_the_last_removal_confirmation_trashes_nothing(self):
        # Cancel is SIGTERM on the Mac: the bridge sees it at its next check,
        # not at the next event, which progress throttling can leave unsent.
        gone = [self.src.add_item(f"{n}.jpg") for n in range(3)]
        self.assertEqual(self.request(self.apply_request(), Listener()), 0)
        for key in gone:
            del self.src.items[key]
        cancellation = Cancellation()
        asked = []
        ask = self.source.api.find_remote_media_by_hash

        def confirm(sha1_hash):
            asked.append(sha1_hash)
            if len(asked) == len(gone):
                cancellation.value = True
            return ask(sha1_hash)
        self.source.api.find_remote_media_by_hash = confirm
        listener = Listener()
        code = self.request({**self.apply_request(), "confirm_removals": True}, listener, cancellation)
        self.assertEqual(len(asked), len(gone))
        self.assertEqual([detail for name, detail in self.target.calls if name == "trash"], [])
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(listener.events[-1]["type"], "stopped")

    def test_a_cancel_during_an_album_fill_adds_no_further_batch(self):
        keys = [self.src.add_item(f"{n}.jpg") for n in range(4000)]
        for key in keys:
            self.dst.items[key] = dict(self.src.items[key], k=f"d-{key}")
        self.src.add_album("Trip", keys)
        cancellation = Cancellation()

        def cancel(count, title):
            cancellation.value = True
        self.target.on_album = cancel
        listener = Listener()
        code = self.request(self.apply_request(), listener, cancellation)
        calls = [name for name, detail in self.target.calls if name in ("create_album", "add_media_to_album")]
        self.assertEqual(calls, ["create_album"])
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(listener.events[-1]["type"], "stopped")
        # The album that was made is still recorded, so the next run fills it instead of making another.
        recorded = json.loads(pathlib.Path(self.path("ledger.json")).read_text())["albums"]
        self.assertEqual([album["target"] for album in recorded.values()], list(self.dst.albums))

    def paired_album(self):
        """A source and target album of one title, paired by a completed apply."""
        key = self.src.add_item("a.jpg")
        source = self.src.add_album("Trip", [key])
        self.assertEqual(self.request(self.apply_request(), Listener()), 0)
        return source, next(iter(self.dst.albums))

    def untitle_ledger(self):
        """What removing an account does to the ledger (ReplicateStore.untitleLedgers)."""
        path = pathlib.Path(self.path("ledger.json"))
        ledger = json.loads(path.read_text())
        for album in ledger["albums"].values():
            del album["title"]
        path.write_text(json.dumps(ledger))

    def planned_album(self, source):
        made = replicate.plan_replicate(self.src.snapshot(), self.dst.snapshot(), json.loads(pathlib.Path(self.path("ledger.json")).read_text()),
                                        {name: True for name in replicate.SCOPES})
        entry = next(entry for entry in made["albums"] if entry["source"] == source)
        return entry, made["summary"]

    def add_source_photo(self, source):
        key = self.src.add_item("b.jpg")
        self.src.albums[source]["members"][key] = "entry-b"
        self.src.albums[source]["total"] = 2

    def test_a_ledger_without_titles_still_fills_a_renamed_album_as_paired(self):
        source, target = self.paired_album()
        self.untitle_ledger()
        self.dst.albums[target]["title"] = "Renamed"
        self.add_source_photo(source)
        entry, summary = self.planned_album(source)
        self.assertEqual((entry["matched"], entry["target"]), ("ledger", target))
        self.assertEqual((summary["albums_create"], summary["albums_fill"]), (0, 1))

    def test_a_ledger_without_titles_still_holds_an_album_shared_since(self):
        source, target = self.paired_album()
        self.untitle_ledger()
        self.dst.albums[target]["sharing"] = 2
        self.add_source_photo(source)
        entry, summary = self.planned_album(source)
        self.assertEqual((entry["held"], entry["target"]), ("target_shared", target))
        self.assertEqual(summary["albums_create"], 0)

    def test_the_next_apply_writes_the_titles_back(self):
        source, target = self.paired_album()
        self.untitle_ledger()
        self.add_source_photo(source)
        self.assertEqual(self.request(self.apply_request(), Listener()), 0)
        recorded = json.loads(pathlib.Path(self.path("ledger.json")).read_text())["albums"][source]
        self.assertEqual((recorded["title"], recorded["target"]), ("Trip", target))
        self.assertEqual(len(self.dst.albums), 1)


if __name__ == "__main__":
    unittest.main()
