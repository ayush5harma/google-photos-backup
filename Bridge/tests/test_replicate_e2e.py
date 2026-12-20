"""Replicate through the real bridge process and Tests/E2E/fake_gpmc.

Two fake Google accounts ("per_account"): the reference is filled by ordinary
bridge uploads (so its albums and bytes are made the way the app makes them),
then given the things an upload cannot make (archive and favourite state, an
item that exists only inside an album). Each request is a separate
`python3 -I -B gpmc_bridge.py`, as the app runs it, so state carries between
processes only through the fake's ledger file and the files Replicate writes.
No network is touched: downloads are answered by the fake.
"""

import base64
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

# Windows has no owner-only mode bits (os.chmod only toggles read-only there), so a
# writable file always reads back as 0o666; measured on the windows-2025 runner.
PRIVATE_MODE = 0o666 if os.name == "nt" else 0o600

REPO = Path(__file__).resolve().parents[2]
REF = "androidId=abc&Email=ref%40example.com&lang=en_US&Token=aas_et%2Ffake-ref"
DST = "androidId=abc&Email=dst%40example.com&lang=en_US&Token=aas_et%2Ffake-dst"
WHEN = 1_650_000_000  # whole seconds, so a file time survives the millisecond round trip


class ReplicateEndToEndTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.runtime = self.root / "runtime"
        self.runtime.mkdir()
        shutil.copy2(REPO / "Bridge/gpmc_bridge.py", self.runtime / "gpmc_bridge.py")
        shutil.copy2(REPO / "Bridge/replicate.py", self.runtime / "replicate.py")
        shutil.copytree(REPO / "Tests/E2E/fake_gpmc", self.runtime / "site-packages", ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
        self.bridge = self.runtime / "gpmc_bridge.py"
        self.scenario = self.root / "scenario.json"
        self.ledger_file = self.root / "google.json"
        self.given()
        self.stage_dir = self.root / "stage"
        self.stage_dir.mkdir()

    def given(self, **scenario):
        self.scenario.write_text(json.dumps({"ledger": str(self.ledger_file), "per_account": True, "page_size": 3, **scenario}))

    def path(self, name):
        return str(self.root / name)

    def environment(self):
        env = {key: os.environ[key] for key in ("PATH", "SYSTEMROOT", "WINDIR", "TEMP", "TMP") if key in os.environ}
        env.update(HOME=str(self.root), USERPROFILE=str(self.root), LANG="en_US.UTF-8", FAKE_GPMC_SCENARIO=str(self.scenario))
        return env

    def send(self, request, bridge=None):
        process = subprocess.run([sys.executable, "-I", "-B", str(bridge or self.bridge)], input=json.dumps(request), capture_output=True,
                                 text=True, env=self.environment(), cwd=self.root, timeout=120)
        events = [json.loads(line) for line in process.stdout.splitlines()]
        return process.returncode, events, process.stderr

    def serve(self, *requests):
        text = "".join(json.dumps(r) + "\n" for r in ({"command": "serve"}, *requests))
        process = subprocess.run([sys.executable, "-I", "-B", str(self.bridge)], input=text, capture_output=True, text=True,
                                 env=self.environment(), cwd=self.root, timeout=120)
        return process.returncode, [json.loads(line) for line in process.stdout.splitlines()], process.stderr

    @staticmethod
    def of_type(events, kind):
        return [e for e in events if e["type"] == kind]

    def google(self):
        return json.loads(self.ledger_file.read_text())

    def space(self, email):
        return self.google()["accounts"][email]

    # -- seeding the reference account

    def stage(self, name, content=None, when=WHEN):
        path = self.stage_dir / name
        path.write_bytes(content or f"pixels of {name}".encode())
        os.utime(path, (when, when))
        return {"id": f"asset-{name}", "path": str(path), "filename": name}

    def upload(self, auth, names, album=None, **extra):
        items = [self.stage(name, when=WHEN + index * 1000) for index, name in enumerate(names)]
        request = {"command": "upload", "auth_data": auth, "items": items, "threads": 2, **extra}
        if album:
            request["album"] = {"name": album, "split_missing": True}
        code, events, err = self.send(request)
        self.assertEqual(code, 0, err)
        return events

    def edit_google(self, change):
        data = self.google()
        change(data)
        self.ledger_file.write_text(json.dumps(data))

    def seed(self):
        """Reference: five items, two albums, one archived, one favourite, and a
        shared-album item it does not own. Target: already holds one item."""
        self.upload(REF, ["a.jpg", "b.jpg", "c.jpg"], album="Trip")
        self.upload(REF, ["d.jpg", "e.jpg"], album="Dup")
        self.upload(REF, ["c.jpg"], album="Dup")
        self.upload(DST, ["a.jpg"])

        def flags_and_foreign(data):
            space = data["accounts"]["ref@example.com"]
            by_name = {item["name"]: sha1 for sha1, item in space["items"].items()}
            space["items"][by_name["b.jpg"]]["archived"] = 1
            space["items"][by_name["c.jpg"]]["favourite"] = 1
            blob = b"somebody else's photo"
            import hashlib

            sha1 = hashlib.sha1(blob).hexdigest()
            space["only"]["entry-foreign"] = {"sha1": sha1, "name": "theirs.jpg", "size": len(blob), "time": WHEN * 1000 - 5000,
                                              "data": base64.b64encode(blob).decode()}
            trip = next(a for a in space["albums"].values() if a["name"] == "Trip")
            trip["only"] = ["entry-foreign"]

        self.edit_google(flags_and_foreign)

    # -- the three commands

    def snapshot(self, auth, name):
        code, events, err = self.send({"command": "snapshot", "auth_data": auth, "out": self.path(name)})
        self.assertEqual(code, 0, err)
        return events

    def plan(self, scopes=None):
        request = {"command": "replicate-plan", "source": self.path("source.json"), "target": self.path("target.json"),
                   "ledger": self.path("ledger.json"), "out": self.path("plan.json")}
        if scopes:
            request["scopes"] = scopes
        code, events, err = self.send(request)
        self.assertEqual(code, 0, err)
        return json.loads(Path(self.path("plan.json")).read_text()), events

    def apply_request(self, **extra):
        return {"command": "replicate-apply", "auth_data": DST, "source_auth_data": REF, "plan": self.path("plan.json"),
                "source": self.path("source.json"), "target": self.path("target.json"), "ledger": self.path("ledger.json"),
                "work_dir": self.path("work"), "threads": 3, **extra}

    def read_both(self):
        self.snapshot(REF, "source.json")
        self.snapshot(DST, "target.json")

    # -- tests

    def test_snapshot_reads_every_page_albums_and_the_album_only_item(self):
        self.seed()
        events = self.snapshot(REF, "source.json")
        data = json.loads(Path(self.path("source.json")).read_text())
        self.assertEqual(sorted(i["n"] for i in data["items"].values()), ["a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg"])
        self.assertEqual(sorted((a["title"], len(a["members"])) for a in data["albums"].values()), [("Dup", 1), ("Dup", 2), ("Trip", 4)])
        self.assertEqual([v["n"] for v in data["album_only"].values()], ["theirs.jpg"])
        summary = self.of_type(events, "snapshot")[0]
        self.assertEqual((summary["items"], summary["albums"], summary["archived"], summary["favourites"], summary["complete"]),
                         (5, 3, 1, 1, True))
        self.assertGreater(data["albums"][next(iter(data["albums"]))]["total"], 0)
        self.assertEqual({a["title"]: a["others"] for a in data["albums"].values() if a["title"] == "Trip"}, {"Trip": 1})
        self.assertEqual((sum(a["others"] for a in data["albums"].values()), summary["shared_albums"]), (1, 1))
        self.assertEqual(stat.S_IMODE(os.stat(self.path("source.json")).st_mode), PRIVATE_MODE)

    def test_a_locked_reference_item_is_flagged_and_never_copied(self):
        self.seed()

        def lock_b(data):
            space = data["accounts"]["ref@example.com"]
            sha1 = next(sha for sha, item in space["items"].items() if item["name"] == "b.jpg")
            space["items"][sha1]["locked"] = 1

        self.edit_google(lock_b)
        events = self.snapshot(REF, "source.json")
        data = json.loads(Path(self.path("source.json")).read_text())
        self.assertEqual({i["n"]: i["l"] for i in data["items"].values()}, {"a.jpg": 0, "b.jpg": 1, "c.jpg": 0, "d.jpg": 0, "e.jpg": 0})
        self.assertEqual(self.of_type(events, "snapshot")[0]["locked"], 1)
        self.snapshot(DST, "target.json")
        plan, plan_events = self.plan()
        self.assertEqual(self.of_type(plan_events, "plan")[0]["skipped"]["locked"], 1)
        self.assertNotIn("b.jpg", [entry["name"] for entry in plan["copy"]])
        self.assertEqual(plan["archive"]["set"], [], "b.jpg was the archived one")
        code, _, err = self.send(self.apply_request())
        self.assertEqual(code, 0, err)
        self.assertNotIn("b.jpg", {i["name"] for i in self.space("dst@example.com")["items"].values()})

    def test_snapshot_reads_the_album_entries_carrying_either_of_the_two_ids(self):
        for carried in ("album_id", "key"):
            self.given(entry_collection=carried)
            self.ledger_file.unlink(missing_ok=True)
            self.seed()
            self.snapshot(REF, "source.json")
            data = json.loads(Path(self.path("source.json")).read_text())
            self.assertEqual(sorted(a["title"] for a in data["albums"].values()), ["Dup", "Dup", "Trip"], carried)

    def test_a_replicate_run_brings_the_target_in_line_and_planning_again_is_empty(self):
        self.seed()
        self.read_both()
        plan, plan_events = self.plan()
        self.assertEqual(plan["summary"]["copy"], 5)  # b, c, d, e and the shared item; a is already there
        self.assertEqual(plan["summary"]["albums_create"], 3)
        self.assertEqual(self.of_type(plan_events, "plan")[0]["alarm"], False)

        code, events, err = self.send(self.apply_request())
        self.assertEqual(code, 0, err)
        done = self.of_type(events, "replicate_done")[0]
        self.assertEqual((done["copied"], done["failed"], done["albums_created"], done["archived"], done["favourited"]), (5, 0, 3, 1, 1))
        self.assertEqual(events[-1]["type"], "done")

        dst = self.space("dst@example.com")
        ref = self.space("ref@example.com")
        # Content: every reference item, and the shared one, is now the target's own.
        self.assertEqual({i["name"] for i in dst["items"].values()}, {"a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg", "theirs.jpg"})
        for sha1, item in ref["items"].items():
            self.assertEqual(dst["items"][sha1]["data"], item["data"], item["name"])
            self.assertEqual(dst["media"][sha1] != ref["media"][sha1], True, "the target holds its own media key")
        # The file time is the source's capture time.
        self.assertEqual({i["name"]: i["time"] for i in dst["items"].values() if i["name"] in ("b.jpg", "d.jpg")},
                         {"b.jpg": (WHEN + 1000) * 1000, "d.jpg": WHEN * 1000})
        # Albums, with the contents they have on the reference.
        names = {}
        by_key = {key: sha1 for sha1, key in dst["media"].items()}
        for album in dst["albums"].values():
            names.setdefault(album["name"], []).append(sorted(dst["items"][by_key[k]]["name"] for k in album["media_keys"]))
        self.assertEqual({t: sorted(v) for t, v in names.items()},
                         {"Trip": [["a.jpg", "b.jpg", "c.jpg", "theirs.jpg"]], "Dup": [["c.jpg"], ["d.jpg", "e.jpg"]]})
        # Archive and favourite.
        flags = {i["name"]: (i["archived"], i["favourite"]) for i in dst["items"].values()}
        self.assertEqual((flags["b.jpg"], flags["c.jpg"], flags["a.jpg"]), ((1, 0), (0, 1), (0, 0)))
        # Nothing counts against storage: every copy was an Original-quality, Pixel XL upload by the target.
        uploads = [u for u in self.google()["uploads"] if u["account"] == "dst@example.com" and u["status"] == "uploaded"]
        self.assertEqual(len(uploads), 6)  # the seeded a.jpg and the five copies
        self.assertEqual({(u["quality"], u["model"], u["saver"], u["use_quota"]) for u in uploads}, {("original", "Pixel XL", False, False)})
        self.assertEqual(sum(i["quota"] for i in dst["items"].values()), 0)
        self.assertEqual(self.google()["counters"].get("flag_calls", 0) > 0, True)
        # No temp file is left and the ledger is private.
        self.assertEqual(os.listdir(self.path("work")), [])
        self.assertEqual(stat.S_IMODE(os.stat(self.path("ledger.json")).st_mode), PRIVATE_MODE)

        # Read the target again and plan once more: nothing is left to do.
        events = self.snapshot(DST, "target.json")
        self.assertEqual(self.of_type(events, "snapshot")[0]["quota_bytes"], 0)
        again, _ = self.plan()
        self.assertEqual(again["summary"], {k: 0 for k in again["summary"]}, again)
        self.assertEqual(sorted(e["add"] for e in again["albums"]), [[], [], []])

    def test_an_untitled_target_album_holds_only_the_reference_album_it_shares_a_photo_with(self):
        self.seed()
        self.upload(DST, ["a.jpg"], album="Mystery")

        def untitle(data):
            for album in data["accounts"]["dst@example.com"]["albums"].values():
                album["name"] = ""

        self.edit_google(untitle)
        events = self.snapshot(DST, "target.json")
        self.assertEqual(self.of_type(events, "snapshot")[0]["untitled"], 1)
        self.snapshot(REF, "source.json")
        plan, plan_events = self.plan()
        held = self.of_type(plan_events, "plan")[0]["held"]
        self.assertEqual(held["album_create"], None)
        self.assertEqual(sorted((e["title"], e["held"]) for e in plan["albums"]), [("Dup", None), ("Dup", None), ("Trip", "target_untitled")])
        self.assertEqual((plan["summary"]["albums_create"], plan["summary"]["albums_held_untitled"]), (2, 1))
        self.assertEqual(self.of_type(plan_events, "plan")[0]["summary"]["albums_held_untitled"], 1)

        code, events, err = self.send(self.apply_request())
        self.assertEqual(code, 0, err)
        done = self.of_type(events, "replicate_done")[0]
        self.assertEqual((done["albums_created"], done["failed"]), (2, 0))
        names = sorted(a["name"] for a in self.space("dst@example.com")["albums"].values())
        self.assertEqual(names, ["", "Dup", "Dup"], "Trip was held; nothing was added to the untitled album")
        # The photos of the held album still came across as library items.
        self.assertIn("b.jpg", {i["name"] for i in self.space("dst@example.com")["items"].values()})

        self.snapshot(DST, "target.json")
        again, _ = self.plan()
        self.assertEqual({k: v for k, v in again["summary"].items() if v}, {"albums_held_untitled": 1})

    def test_the_same_run_through_one_serve_session(self):
        self.seed()
        code, events, err = self.serve(
            {"command": "snapshot", "auth_data": REF, "out": self.path("source.json")},
            {"command": "snapshot", "auth_data": DST, "out": self.path("target.json")},
            {"command": "replicate-plan", "source": self.path("source.json"), "target": self.path("target.json"),
             "ledger": self.path("ledger.json"), "out": self.path("plan.json")})
        self.assertEqual(code, 0, err)
        code, events, err = self.serve(self.apply_request(), self.apply_request())
        self.assertEqual(code, 0, err)
        self.assertEqual([e["code"] for e in self.of_type(events, "served")], [0, 0])
        self.assertEqual(len(self.space("dst@example.com")["items"]), 6)
        # 4 sign-ins seeded the accounts; the snapshot session signs in once per
        # account (2); the apply session signs in to the target and, beside it,
        # the reference once for both requests (2), not once per request.
        self.assertEqual(self.google()["counters"]["auth"], 4 + 2 + 2)

    def test_a_second_run_with_a_ledger_does_not_create_the_albums_again(self):
        self.seed()
        self.read_both()
        self.plan()
        self.assertEqual(self.send(self.apply_request())[0], 0)
        self.read_both()
        plan, _ = self.plan()
        code, events, _ = self.send(self.apply_request())
        self.assertEqual(code, 0)
        self.assertEqual(self.of_type(events, "replicate_done")[0]["albums_created"], 0)
        self.assertEqual(len(self.space("dst@example.com")["albums"]), 3)

    def test_a_removal_is_only_applied_when_confirmed(self):
        self.seed()
        self.read_both()
        self.plan()
        self.assertEqual(self.send(self.apply_request())[0], 0)

        def drop_d(data):
            space = data["accounts"]["ref@example.com"]
            sha1 = next(s for s, i in space["items"].items() if i["name"] == "d.jpg")
            key = space["media"].pop(sha1)
            del space["items"][sha1]
            for album in space["albums"].values():
                if key in album["media_keys"]:
                    album["media_keys"].remove(key)

        self.edit_google(drop_d)
        self.read_both()
        plan, _ = self.plan()
        self.assertEqual([r["name"] for r in plan["removals"]["trash"]], ["d.jpg"])
        code, events, _ = self.send(self.apply_request(confirm_removals=False))
        done = self.of_type(events, "replicate_done")[0]
        self.assertEqual((done["trashed"], done["removals_unconfirmed"] > 0), (0, True))
        self.assertTrue(all(i["trash"] == 0 for i in self.space("dst@example.com")["items"].values()))
        # Still pending: read both again and the next plan offers the same removal.
        self.read_both()
        again, _ = self.plan()
        self.assertEqual(again["removals"]["trash"], plan["removals"]["trash"])
        self.assertEqual(again["removals"]["album"], plan["removals"]["album"])

    def test_confirmed_removal_moves_the_item_to_the_trash(self):
        self.seed()
        self.read_both()
        self.plan()
        self.assertEqual(self.send(self.apply_request())[0], 0)

        def drop_d(data):
            space = data["accounts"]["ref@example.com"]
            sha1 = next(s for s, i in space["items"].items() if i["name"] == "d.jpg")
            space["items"][sha1]["trash"] = 1

        self.edit_google(drop_d)
        self.read_both()
        plan, _ = self.plan()
        self.assertEqual([r["name"] for r in plan["removals"]["trash"]], ["d.jpg"])
        code, events, _ = self.send(self.apply_request(confirm_removals=True))
        self.assertEqual(code, 0)
        self.assertEqual(self.of_type(events, "replicate_done")[0]["trashed"], 1)
        flags = {i["name"]: i["trash"] for i in self.space("dst@example.com")["items"].values()}
        self.assertTrue(flags["d.jpg"])
        self.assertFalse(any(v for k, v in flags.items() if k != "d.jpg"))

    def test_a_429_from_a_download_ends_the_request_as_rate_limit(self):
        self.seed()
        self.read_both()
        self.plan()
        self.given(download_error="429")
        code, events, err = self.send(self.apply_request())
        self.assertEqual(code, 6, err)
        self.assertEqual((events[-1]["type"], events[-1]["kind"]), ("fatal", "rate_limit"))
        self.assertEqual(os.listdir(self.path("work")), [])
        self.assertEqual(len(self.space("dst@example.com")["items"]), 1)

    def test_bytes_that_do_not_match_the_content_hash_are_not_uploaded(self):
        self.seed()
        self.read_both()
        self.plan()
        self.given(download_error="corrupt")
        code, events, _ = self.send(self.apply_request())
        self.assertEqual(code, 0)
        self.assertEqual(len(self.of_type(events, "replicate_item_failed")), 5)
        self.assertEqual(len(self.space("dst@example.com")["items"]), 1)
        self.assertEqual(os.listdir(self.path("work")), [])

    def test_originals_at_other_addresses_are_copied_and_the_unprovable_ones_fail_by_wording(self):
        self.seed()
        self.read_both()
        self.plan()
        self.given(download_layout={"b.jpg": "video", "c.jpg": "remix", "d.jpg": "wrong_only", "e.jpg": "none"})
        code, events, err = self.send(self.apply_request())
        self.assertEqual(code, 0, err)
        failed = {e["name"]: (e["message"], e["retryable"]) for e in self.of_type(events, "replicate_item_failed")}
        self.assertEqual(failed, {"d.jpg": ("Google's download for this item is not the original file", False),
                                  "e.jpg": ("Google gave no original download for this item", False)})
        self.assertEqual({i["name"] for i in self.space("dst@example.com")["items"].values()}, {"a.jpg", "b.jpg", "c.jpg", "theirs.jpg"})
        ref = self.space("ref@example.com")["items"]
        dst = self.space("dst@example.com")["items"]
        for sha1, item in ref.items():
            if item["name"] in ("b.jpg", "c.jpg"):
                self.assertEqual(dst[sha1]["data"], item["data"], item["name"])
        self.assertIn("came from field 1.5.3.5 (googleusercontent.com)", err)
        self.assertIn("came from field 1.5.2.5 (googleusercontent.com)", err)
        self.assertIn("; answer: 1.5.1=text(14)", err)
        self.assertNotIn("https://", err)
        self.assertEqual(err.count(" failed: "), 2)
        self.assertNotIn("lh3.googleusercontent.com/fake", err + json.dumps(events))
        self.assertEqual(os.listdir(self.path("work")), [])

    def test_the_download_never_carries_the_accounts_credentials(self):
        self.seed()
        self.read_both()
        self.plan()
        code, events, err = self.send(self.apply_request())
        self.assertEqual(code, 0, err)
        for secret in ("fake-ref", "fake-dst", "Token="):
            self.assertNotIn(secret, json.dumps(events))
            self.assertNotIn(secret, err)

    def test_replicate_plan_needs_neither_gpmc_nor_a_sign_in(self):
        self.seed()
        self.read_both()
        # A runtime with no gpmc at all and a scenario that refuses every sign-in.
        bare = self.root / "bare"
        bare.mkdir()
        shutil.copy2(REPO / "Bridge/gpmc_bridge.py", bare / "gpmc_bridge.py")
        shutil.copy2(REPO / "Bridge/replicate.py", bare / "replicate.py")
        self.given(auth="refuse")
        code, events, err = self.send({"command": "replicate-plan", "source": self.path("source.json"), "target": self.path("target.json"),
                                       "ledger": self.path("ledger.json"), "out": self.path("plan.json")}, bridge=bare / "gpmc_bridge.py")
        self.assertEqual(code, 0, err)
        self.assertEqual(events[-1]["type"], "done")

    def test_a_runtime_carrying_only_the_bridge_still_serves_every_other_command(self):
        lone = self.root / "lone"
        lone.mkdir()
        shutil.copy2(REPO / "Bridge/gpmc_bridge.py", lone / "gpmc_bridge.py")
        code, events, _ = self.send({"command": "version"}, bridge=lone / "gpmc_bridge.py")
        self.assertEqual((code, events[0]["type"]), (0, "version"))


if __name__ == "__main__":
    unittest.main()
