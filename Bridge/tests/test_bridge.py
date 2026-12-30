"""Tests for gpmc_bridge against a fake gpmc client.

The fake reproduces the parts of gpmc 0.9.0 the bridge leans on: upload()
takes a {Path: {"hash", "filename"}} mapping and reports through
progress_callback with gpmc's own event shape, a failed file is logged as
"Error uploading file <path>: <reason>" and left out of the result, and the
bearer token is fetched lazily by touching client.api.bearer_token.
"""


import json
import logging
import subprocess
import sys
import unittest
from unittest import mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import gpmc_bridge  # noqa: E402

AUTH = "androidId=abc&Email=someone%40example.com&lang=en_US&Token=t"


class FakeHTTPError(Exception):
    """Shaped like requests.HTTPError: the status is on .response."""

    def __init__(self, status):
        super().__init__(f"{status} Client Error")
        self.response = type("Response", (), {"status_code": status})()


# The Mac app's album: split dead keys out. "member" is a key the album
# already holds, which apps before 0.6.0 sent as a probe; the bridge must
# never send it (re-adding it would put back a photo removed by hand).
SPLIT_ALBUM = {"id": "album-1", "split_missing": True, "probe_media_keys": ["member"]}


def keys_outside_request(client, media_keys):
    """Keys any album call sent that the request itself was not adding."""
    asked = set(media_keys)
    return sorted({key for call in client.album_calls for key in call[2]} - asked)


class FakeApi:
    def __init__(self, fail_with=None, photos_error=None):
        self.fail_with = fail_with
        self.photos_error = photos_error
        self.hash_lookups = []

    @property
    def bearer_token(self):
        if self.fail_with:
            raise self.fail_with
        return "token"

    def add_media_to_album(self, album_media_key, media_keys):
        # gpmc 0.9.0 appends to an existing album here; its Client has no
        # add_to_existing_album (that is on gpmc's main branch only).
        self.client.album_calls.append(("id", album_media_key, list(media_keys)))
        if self.client.on_append:
            self.client.on_append()
        if self.client.append_error:
            raise self.client.append_error
        self._refuse(media_keys)
        return {}

    def create_album(self, album_name, media_keys):
        self.client.album_calls.append(("name", album_name, list(media_keys)))
        if self.client.on_album:
            self.client.on_album()
        self._refuse(media_keys)
        return "album-new"

    def _refuse(self, media_keys):
        # Each listed status answers one album call, then Google recovers.
        if self.client.flaky:
            raise FakeHTTPError(self.client.flaky.pop(0))
        if self.client.album_error:
            raise self.client.album_error
        # Google answers 404 for the whole call when any key in it is gone.
        if self.client.album_gone or set(media_keys) & self.client.dead_keys:
            raise FakeHTTPError(404)

    def set_archived(self, dedup_keys, is_archived):
        self.client.archive_calls.append((list(dedup_keys), is_archived))
        error = self.client.archive_errors.pop(0) if self.client.archive_errors else None
        if error:
            raise error
        return {}

    # Replicate's calls: the bridge tests of those use fakes of their own
    # (test_replicate_*.py); these exist so the declared surface is held here too.
    def get_library_state(self, sync_token=""):
        raise NotImplementedError

    def get_library_page_init(self, resume_token=""):
        raise NotImplementedError

    def set_favorite(self, dedup_key, is_favorite):
        raise NotImplementedError

    def move_remote_media_to_trash(self, dedup_keys):
        raise NotImplementedError

    def find_remote_media_by_hash(self, sha1_hash):
        self.hash_lookups.append(sha1_hash)
        if self.photos_error:
            raise self.photos_error
        return None

    def get_download_urls(self, media_key):
        # Read-only: what Google would hand out to download the item. A key
        # Google no longer has answers 404, as an album call does.
        self.client.read_calls.append(media_key)
        if self.client.read_error:
            raise self.client.read_error
        if media_key in self.client.dead_keys:
            raise FakeHTTPError(404)
        return {"1": {"5": {"2": {"6": f"https://lh3.googleusercontent.com/{media_key}=d"}}}}


class FakeClient:
    """Behaves like gpmc.Client for the calls the bridge makes."""

    def __init__(self, existing=(), failing=(), auth_error=None, album_error=None, on_album=None, odd_keys=None,
                 dead_keys=(), album_gone=False, append_error=None, on_append=None, flaky=(), read_error=None,
                 archive_errors=()):
        self.api = FakeApi(auth_error)
        self.read_calls = []
        self.read_error = read_error
        # One entry per set_archived call, in order: an error to raise or None.
        self.archive_errors = list(archive_errors)
        self.archive_calls = []
        self.dead_keys = set(dead_keys)
        self.album_gone = album_gone
        self.append_error = append_error
        self.on_append = on_append
        self.flaky = list(flaky)
        # filename -> a non-string media key, as gpmc 0.9.0 returns when its
        # schema-less decode reads a key's bytes as a nested message.
        self.odd_keys = dict(odd_keys or {})
        self.api.client = self
        self.existing = set(existing)
        self.failing = dict(failing) if isinstance(failing, dict) else set(failing)
        self.album_error = album_error
        self.on_album = on_album
        self.upload_calls = []
        self.album_calls = []

    @property
    def upload_kwargs(self):
        return self.upload_calls[-1] if self.upload_calls else None

    def upload(self, target, progress_callback=None, **kwargs):
        self.upload_calls.append(dict(kwargs, target=target))
        results = {}
        for path, options in target.items():
            path = path.absolute().as_posix()
            name = options["filename"]

            def event(phase, done=0, path=path, name=name):
                progress_callback({"version": 1, "type": "progress", "operation": "upload", "phase": phase, "path": path, "filename": name, "bytes_completed": done, "bytes_total": 10})

            event("hashing", 10)
            if name in self.failing:
                reason = self.failing[name] if isinstance(self.failing, dict) else "413 too large"
                logging.getLogger().error(f"Error uploading file {path}: {reason}")
                event("error")
                continue
            if name in self.existing:
                event("skipped", 10)
                results[path] = f"key-{name}"
                continue
            event("uploading", 5)
            event("complete", 10)
            results[path] = self.odd_keys.get(name, f"key-{name}")
        return results

    def add_to_album(self, media_keys, album_name, show_progress):
        # gpmc 0.9.0 creates the album with Api.create_album and appends any
        # keys past the first 500; one call is all the tests need.
        return [self.api.create_album(album_name, media_keys)]



def run(request, client=None, factory_error=None, stop=None, on_event=None):
    events = []
    calls = []

    def factory(auth_data, timeout):
        calls.append((auth_data, timeout))
        if factory_error:
            raise factory_error
        return client

    def emit(event):
        events.append(event)
        if on_event:
            on_event(event)

    code = gpmc_bridge.run(request, emit, client_factory=factory, stop=stop)
    return code, events, calls


def items(*names):
    return [{"id": f"asset-{n}", "path": f"/tmp/stage/{n}", "filename": n} for n in names]


def of_type(events, kind):
    return [e for e in events if e["type"] == kind]


class UploadTests(unittest.TestCase):
    def test_a_non_string_media_key_fails_the_item_instead_of_breaking_the_line(self):
        client = FakeClient(odd_keys={"b.jpg": {"6": {"1": 0x51}}})
        code, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg", "b.jpg"), "album": {"id": "album-1"}}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual([e["id"] for e in of_type(events, "item")], ["asset-a.jpg"])
        failed = of_type(events, "item_failed")
        self.assertEqual([e["id"] for e in failed], ["asset-b.jpg"])
        self.assertIn("media key", failed[0]["message"])
        # Only real keys reach the album, so one odd key cannot fail the batch.
        self.assertEqual(client.album_calls, [("id", "album-1", ["key-a.jpg"])])
        for event in events:
            self.assertIsInstance(json.dumps(event), str)

    def test_new_and_existing_items_are_reported_by_asset_id(self):
        client = FakeClient(existing={"b.heic"})
        code, events, calls = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg", "b.heic")}, client)

        self.assertEqual(code, 0)
        self.assertEqual(calls, [(AUTH, 60)])
        done = {e["id"]: (e["status"], e["media_key"]) for e in of_type(events, "item")}
        self.assertEqual(done, {"asset-a.jpg": ("uploaded", "key-a.jpg"), "asset-b.heic": ("existing", "key-b.heic")})
        self.assertEqual(of_type(events, "done"), [{"type": "done", "v": 1, "uploaded": 1, "existing": 1, "failed": 0}])
        self.assertTrue(all(e["id"].startswith("asset-") for e in of_type(events, "progress")))

    def test_custom_filename_and_default_options_reach_gpmc(self):
        client = FakeClient()
        run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg")}, client)

        target = client.upload_kwargs["target"]
        self.assertEqual(target, {Path(gpmc_bridge._filesystem_path("/tmp/stage/a.jpg")): {"hash": None, "filename": "a.jpg"}})
        self.assertEqual(client.upload_kwargs["saver"], False)
        self.assertEqual(client.upload_kwargs["use_quota"], False)
        self.assertEqual(client.upload_kwargs["force_upload"], False)
        self.assertEqual(client.upload_kwargs["threads"], 1)

    def test_quality_maps_onto_gpmc_flags(self):
        for quality, saver, quota in [("original", False, False), ("saver", True, False), ("quota", False, True)]:
            client = FakeClient()
            run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg"), "quality": quality, "threads": 3}, client)
            self.assertEqual((client.upload_kwargs["saver"], client.upload_kwargs["use_quota"]), (saver, quota), quality)

    def test_each_file_is_its_own_gpmc_call_so_results_stream(self):
        client = FakeClient()
        _, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg", "b.jpg", "c.jpg"), "threads": 2, "album": {"name": "Trip"}}, client)

        self.assertEqual(len(client.upload_calls), 3)
        self.assertTrue(all(len(call["target"]) == 1 and call["threads"] == 1 for call in client.upload_calls))
        kinds = [e["type"] for e in events if e["type"] != "progress"]
        self.assertEqual(kinds, ["item", "item", "item", "album", "done"])

    def test_stop_between_files_keeps_what_was_confirmed(self):
        stop = gpmc_bridge.StopSignal()

        def stop_after_first_item(event):
            if event["type"] == "item":
                stop.request()  # what the SIGTERM handler does, in the main thread

        client = FakeClient()
        code, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg", "b.jpg"), "album": {"name": "Trip"}},
                              client, stop=stop, on_event=stop_after_first_item)

        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(len(of_type(events, "item")), 1)
        self.assertEqual(events[-1], {"type": "stopped", "v": 1})
        self.assertEqual(client.album_calls, [])

    def test_stop_during_album_creation_waits_for_its_id(self):
        stop = gpmc_bridge.StopSignal()
        client = FakeClient(on_album=stop.request)
        code, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg"), "album": {"name": "Trip"}}, client, stop=stop)

        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual([e["type"] for e in events if e["type"] != "progress"], ["item", "album", "stopped"])
        self.assertEqual(of_type(events, "album")[0]["album_id"], "album-new")

    def test_only_the_first_stop_signal_acts(self):
        stop = gpmc_bridge.StopSignal()
        with self.assertRaises(gpmc_bridge.StopRequested):
            stop.request()
        stop.request()  # a second SIGTERM while the first is handled: no raise

    def test_a_vanished_app_ends_the_run_quietly(self):
        def broken(event):
            if event["type"] == "item":
                raise BrokenPipeError
        code, _, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg", "b.jpg")}, FakeClient(), on_event=broken)
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)

    def test_stop_during_auth_is_not_an_auth_failure(self):
        stop = gpmc_bridge.StopSignal()
        client = FakeClient()
        client.api = type("Api", (), {"bearer_token": property(lambda self: stop.request())})()
        code, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg")}, client, stop=stop)
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(events, [{"type": "stopped", "v": 1}])

    def test_failed_file_carries_the_reason_gpmc_logged(self):
        client = FakeClient(failing={"big.mov"})
        code, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg", "big.mov")}, client)

        self.assertEqual(code, 0)
        self.assertEqual(of_type(events, "item_failed"), [{"type": "item_failed", "v": 1, "id": "asset-big.mov", "message": "413 too large", "retryable": False}])
        self.assertEqual(of_type(events, "done")[0]["failed"], 1)

    def test_failed_file_says_whether_sending_it_again_can_help(self):
        reasons = {
            "busy.jpg": "503 Server Error: Service Unavailable for url: https://photos.googleapis.com/x",
            "slow.jpg": "429 Client Error: Too Many Requests for url: https://photos.googleapis.com/x",
            "gone.jpg": "HTTPSConnectionPool(host='photos.googleapis.com', port=443): Read timed out. (read timeout=60)",
            "big.jpg": "413 Client Error: Request Entity Too Large for url: https://photos.googleapis.com/x",
            "odd.jpg": "File upload rejected by api",
        }
        client = FakeClient(failing=reasons)
        _, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items(*reasons)}, client)

        retryable = {e["id"]: e["retryable"] for e in of_type(events, "item_failed")}
        self.assertEqual(retryable, {"asset-busy.jpg": True, "asset-slow.jpg": True, "asset-gone.jpg": True,
                                     "asset-big.jpg": False, "asset-odd.jpg": False})
        self.assertEqual(of_type(events, "item_failed")[0]["message"], reasons[of_type(events, "item_failed")[0]["id"][6:]])

    def test_an_escaped_network_exception_is_retryable(self):
        client = FakeClient()
        client.upload = lambda **kwargs: (_ for _ in ()).throw(ConnectionError("no route"))
        _, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg")}, client)
        self.assertEqual(of_type(events, "item_failed")[0]["retryable"], True)

    def test_new_album_is_created_with_new_and_existing_items(self):
        client = FakeClient(existing={"b.jpg"})
        _, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg", "b.jpg"), "album": {"name": "Trip"}}, client)

        self.assertEqual(client.album_calls, [("name", "Trip", ["key-a.jpg", "key-b.jpg"])])
        self.assertEqual(of_type(events, "album"), [{"type": "album", "v": 1, "album_id": "album-new", "added": 2}])

    def test_known_album_is_appended_to(self):
        client = FakeClient()
        _, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg"), "album": {"id": "album-1", "name": "Trip"}}, client)

        self.assertEqual(client.album_calls, [("id", "album-1", ["key-a.jpg"])])
        self.assertEqual(of_type(events, "album")[0]["album_id"], "album-1")

    def test_known_album_is_appended_to_in_batches_of_500(self):
        client = FakeClient()
        keys = [f"k{i}" for i in range(1200)]
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": keys, "album": {"id": "album-1"}}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual([len(call[2]) for call in client.album_calls], [500, 500, 200])
        self.assertEqual({call[1] for call in client.album_calls}, {"album-1"})
        self.assertEqual(sum((call[2] for call in client.album_calls), []), keys)
        self.assertEqual(of_type(events, "album"), [{"type": "album", "v": 1, "album_id": "album-1", "added": 1200}])

    def test_without_split_missing_a_dead_key_fails_the_album_as_before(self):
        # The Windows and Android apps read `album` as "every key went in".
        client = FakeClient(dead_keys={"k1"})
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k0", "k1"], "album": {"id": "album-1"}}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_INTERNAL)
        self.assertEqual(len(client.album_calls), 1)
        self.assertEqual(of_type(events, "missing_media"), [])

    def test_dead_keys_are_split_out_and_every_live_key_is_still_added(self):
        keys = [f"k{i}" for i in range(1200)]
        client = FakeClient(dead_keys={"k7", "k900"})
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": keys, "album": SPLIT_ALBUM}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        live = [key for key in keys if key not in ("k7", "k900")]
        accepted = sum((call[2] for call in client.album_calls if not set(call[2]) & client.dead_keys), [])
        self.assertEqual(accepted, live)
        self.assertEqual(of_type(events, "missing_media"), [{"type": "missing_media", "v": 1, "media_keys": ["k7", "k900"]}])
        self.assertEqual(of_type(events, "album"), [{"type": "album", "v": 1, "album_id": "album-1", "added": 1198, "media_keys": live}])
        self.assertEqual(keys_outside_request(client, keys), [])
        # About two calls per halving for each dead key.
        self.assertLess(len(client.album_calls), 3 + 2 * 2 * 10)

    def test_one_dead_key_among_live_ones_adds_the_live_ones_and_reports_only_it(self):
        # Liveness comes from the request's own adds: once one goes in, a
        # key refused on its own is a dead key, to be uploaded again.
        client = FakeClient(dead_keys={"gone"})
        keys = ["k0", "gone", "k2", "k3"]
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": keys, "album": SPLIT_ALBUM}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(of_type(events, "missing_media"), [{"type": "missing_media", "v": 1, "media_keys": ["gone"]}])
        self.assertEqual(of_type(events, "album"), [{"type": "album", "v": 1, "album_id": "album-1", "added": 3,
                                                     "media_keys": ["k0", "k2", "k3"]}])
        self.assertEqual(keys_outside_request(client, keys), [], "a key the album already holds was sent")

    def test_a_dead_key_refused_before_any_add_still_counts_once_one_goes_in(self):
        client = FakeClient(dead_keys={"gone"})
        keys = ["gone", "k1"]
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": keys, "album": SPLIT_ALBUM}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(of_type(events, "missing_media")[0]["media_keys"], ["gone"])
        self.assertEqual(of_type(events, "album")[0]["media_keys"], ["k1"])
        self.assertEqual(keys_outside_request(client, keys), [])

    def test_a_deleted_album_reads_its_keys_back_alive_and_fails_with_none_missing(self):
        # Every add refused, and each refused key reads back alive: it is the
        # album that refuses. Nothing is reported missing (nothing is uploaded
        # again or re-added), and no photo the album holds is ever sent.
        for keys in (["k0"], ["k0", "k1", "k2"], [f"k{i}" for i in range(500)]):
            client = FakeClient(album_gone=True)
            code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": keys, "album": SPLIT_ALBUM}, client)

            self.assertEqual(code, gpmc_bridge.EXIT_INTERNAL, keys[:3])
            self.assertEqual(of_type(events, "missing_media"), [], keys[:3])
            self.assertEqual(of_type(events, "album"), [], keys[:3])
            self.assertIn("404", events[-1]["message"])
            self.assertEqual(keys_outside_request(client, keys), [], keys[:3])
            self.assertLessEqual(len(client.album_calls), gpmc_bridge.ALBUM_REFUSAL_BUDGET + 1)
            self.assertLessEqual(len(client.read_calls), gpmc_bridge.ALBUM_READ_BUDGET)
            self.assertTrue(set(client.read_calls) <= set(keys))

    def test_a_lone_dead_key_is_read_back_missing_with_no_add_outside_the_request(self):
        # Review of feat/53-guards, MAJOR 3: with the probe gone, a request
        # whose only key is dead failed the album every run and the photo was
        # never uploaded again. A read-only lookup of the refused key settles
        # it: never a re-add.
        for keys, dead in ((["gone"], {"gone"}), (["k0", "k1", "k2"], {"k0", "k1", "k2"})):
            client = FakeClient(dead_keys=dead)
            code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": keys, "album": SPLIT_ALBUM}, client)

            self.assertEqual(code, gpmc_bridge.EXIT_OK, keys)
            self.assertEqual(of_type(events, "missing_media"), [{"type": "missing_media", "v": 1, "media_keys": keys}])
            self.assertEqual(sorted(client.read_calls), sorted(keys))
            self.assertEqual(keys_outside_request(client, keys), [])
            self.assertEqual({key for call in client.album_calls for key in call[2]}, set(keys), "only the request's own keys were added")

    def test_keys_that_cannot_be_read_back_are_never_reported_missing(self):
        for error in (FakeHTTPError(403), RuntimeError("no answer")):
            client = FakeClient(dead_keys={"gone"}, read_error=error)
            code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["gone"], "album": SPLIT_ALBUM}, client)

            self.assertEqual(code, gpmc_bridge.EXIT_INTERNAL)
            self.assertEqual(of_type(events, "missing_media"), [])
            self.assertIn("404", events[-1]["message"], "the album's own refusal is what the app hears")

    def test_once_an_add_goes_in_nothing_is_read_back(self):
        client = FakeClient(dead_keys={"gone"})
        run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k0", "gone"], "album": SPLIT_ALBUM}, client)
        self.assertEqual(client.read_calls, [])

    def test_reads_are_bounded(self):
        keys = [f"k{i}" for i in range(gpmc_bridge.ALBUM_READ_BUDGET + 10)]
        client = FakeClient(dead_keys=set(keys))
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": keys, "album": SPLIT_ALBUM}, client)

        self.assertEqual(len(client.read_calls), gpmc_bridge.ALBUM_READ_BUDGET)
        self.assertEqual(sorted(of_type(events, "missing_media")[0]["media_keys"]), sorted(client.read_calls))
        self.assertEqual(code, gpmc_bridge.EXIT_INTERNAL, "keys left unread keep the refusal the album's")

    def test_no_album_call_ever_sends_a_key_its_request_is_not_adding(self):
        scenarios = [
            ({"dead_keys": {"k3", "k8"}}, [f"k{i}" for i in range(10)], SPLIT_ALBUM),
            ({"dead_keys": {"k0"}}, ["k0", "k1"], dict(SPLIT_ALBUM, probe_media_keys=["m1", "m2", "m3"])),
            ({"album_gone": True}, ["k0", "k1", "k2"], dict(SPLIT_ALBUM, probe_media_keys=["m1", "m2", "m3"])),
            ({"dead_keys": {"gone"}}, ["gone", "k1", "k2", "k3"], {"name": "Trip", "split_missing": True}),
            ({}, ["k0", "k1"], {"id": "album-1"}),
        ]
        for options, keys, album in scenarios:
            client = FakeClient(**options)
            run({"command": "add-to-album", "auth_data": AUTH, "media_keys": keys, "album": album}, client)
            self.assertTrue(client.album_calls, options)
            self.assertEqual(keys_outside_request(client, keys), [], options)

        client = FakeClient(dead_keys={"key-a.jpg"})
        run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg", "b.jpg"), "album": dict(SPLIT_ALBUM, name="Trip")}, client)
        self.assertEqual(keys_outside_request(client, ["key-a.jpg", "key-b.jpg"]), [])

    def test_probe_keys_from_an_older_app_are_accepted_and_ignored(self):
        client = FakeClient()
        album = {"id": "album-1", "split_missing": True, "probe_media_keys": ["1", "2", "3", "4"]}
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k"], "album": album}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(client.album_calls, [("id", "album-1", ["k"])])

    def test_a_new_album_is_created_from_the_first_live_keys(self):
        client = FakeClient(dead_keys={"gone"})
        album = {"name": "Trip", "split_missing": True}
        _, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["gone", "k1", "k2", "k3"], "album": album}, client)

        self.assertEqual([call for call in client.album_calls if call[0] == "name" and "gone" not in call[2]], [("name", "Trip", ["k1"])])
        self.assertIn(("id", "album-new", ["k2", "k3"]), client.album_calls)
        self.assertEqual(of_type(events, "missing_media")[0]["media_keys"], ["gone"])
        self.assertEqual(of_type(events, "album"), [{"type": "album", "v": 1, "album_id": "album-new", "added": 3, "media_keys": ["k1", "k2", "k3"]}])

    def test_no_album_is_made_when_every_key_is_gone(self):
        client = FakeClient(dead_keys={"k1", "k2"})
        album = {"name": "Trip", "split_missing": True}
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1", "k2"], "album": album}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(of_type(events, "album"), [])
        self.assertEqual(of_type(events, "missing_media")[0]["media_keys"], ["k1", "k2"])

    def test_refusals_are_capped_and_what_was_settled_is_still_reported(self):
        keys = [f"k{i}" for i in range(500)]
        client = FakeClient(dead_keys=set(keys))
        album = {"name": "Trip", "split_missing": True}
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": keys, "album": album}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_INTERNAL)
        self.assertLessEqual(len(client.album_calls), gpmc_bridge.ALBUM_REFUSAL_BUDGET + 1)
        self.assertTrue(of_type(events, "missing_media"))
        self.assertEqual(events[-1]["type"], "fatal")

    def test_an_error_after_creating_the_album_still_reports_its_id(self):
        # Without the id the app would create a second album with this name.
        client = FakeClient(dead_keys={"gone"}, append_error=FakeHTTPError(429))
        album = {"name": "Trip", "split_missing": True}
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["gone", "k1", "k2", "k3"], "album": album}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_RATE_LIMIT)
        self.assertEqual([event["type"] for event in events[-3:]], ["missing_media", "album", "fatal"])
        self.assertEqual(of_type(events, "album")[0], {"type": "album", "v": 1, "album_id": "album-new", "added": 1, "media_keys": ["k1"]})

    def test_a_stop_while_halving_reports_what_went_in_first(self):
        stop = gpmc_bridge.StopSignal()
        calls = []

        def stop_on_fourth_call():
            calls.append(1)
            if len(calls) == 4:
                stop.request()

        # Calls: all ten (refused), k0-k4 (refused), k0-k1, k2-k4 (refused).
        client = FakeClient(dead_keys={"k3", "k8"}, on_append=stop_on_fourth_call)
        keys = [f"k{i}" for i in range(10)]
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": keys, "album": SPLIT_ALBUM}, client, stop=stop)

        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(len(calls), 4)
        self.assertEqual(of_type(events, "album"), [{"type": "album", "v": 1, "album_id": "album-1", "added": 2, "media_keys": ["k0", "k1"]}])
        self.assertEqual(events[-1], {"type": "stopped", "v": 1})

    def test_a_passing_503_on_an_album_append_is_tried_again(self):
        waits = []
        client = FakeClient(flaky=[503, 503])
        with mock.patch.object(gpmc_bridge, "_sleep", waits.append):
            code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1"], "album": {"id": "album-1"}}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(len(client.album_calls), 3)
        self.assertEqual(sum(waits), 2.0 + 5.0)
        self.assertEqual(of_type(events, "album"), [{"type": "album", "v": 1, "album_id": "album-1", "added": 1}])

    def test_a_new_album_is_created_after_a_passing_500(self):
        waits = []
        client = FakeClient(flaky=[500])
        album = {"name": "Trip", "split_missing": True}
        with mock.patch.object(gpmc_bridge, "_sleep", waits.append):
            code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1"], "album": album}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(client.album_calls, [("name", "Trip", ["k1"]), ("name", "Trip", ["k1"])])
        self.assertEqual(of_type(events, "album")[0]["album_id"], "album-new")

    def test_a_create_is_sent_once_when_the_app_says_not_to_retry_it(self):
        # Google may have made the album before it answered 503, and the
        # Android app asks the person instead of risking a second one.
        waits = []
        client = FakeClient(flaky=[503])
        album = {"name": "Trip", "split_missing": True, "retry_create": False}
        with mock.patch.object(gpmc_bridge, "_sleep", waits.append):
            code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1"], "album": album}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_INTERNAL)
        self.assertEqual((client.album_calls, waits), ([("name", "Trip", ["k1"])], []))
        self.assertEqual(of_type(events, "album"), [])
        self.assertIn("503", events[-1]["message"])

    def test_appends_are_still_retried_when_only_the_create_is_not(self):
        client = FakeClient(flaky=[503])
        album = {"id": "album-1", "split_missing": True, "retry_create": False}
        with mock.patch.object(gpmc_bridge, "_sleep", lambda seconds: None):
            code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1"], "album": album}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(len(client.album_calls), 2)
        self.assertEqual(of_type(events, "album")[0]["media_keys"], ["k1"])

    def test_a_dead_key_is_still_split_out_of_a_create_that_is_not_retried(self):
        client = FakeClient(dead_keys={"gone"})
        album = {"name": "Trip", "split_missing": True, "retry_create": False}
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["gone", "k1"], "album": album}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(of_type(events, "missing_media")[0]["media_keys"], ["gone"])
        self.assertEqual(of_type(events, "album")[0]["media_keys"], ["k1"])

    def test_an_album_call_that_keeps_failing_gives_up_as_before(self):
        client = FakeClient(flaky=[503, 503, 503, 503])
        with mock.patch.object(gpmc_bridge, "_sleep", lambda seconds: None):
            code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1"], "album": {"id": "album-1"}}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_INTERNAL)
        self.assertEqual(len(client.album_calls), 4)
        self.assertIn("503", events[-1]["message"])

    def test_a_rate_limit_is_left_to_the_app_not_retried(self):
        waits = []
        client = FakeClient(flaky=[429])
        with mock.patch.object(gpmc_bridge, "_sleep", waits.append):
            code, _, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1"], "album": {"id": "album-1"}}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_RATE_LIMIT)
        self.assertEqual((len(client.album_calls), waits), (1, []))

    def test_a_dropped_connection_is_not_retried_here(self):
        waits = []
        client = FakeClient(append_error=ConnectionError("Connection aborted."))
        with mock.patch.object(gpmc_bridge, "_sleep", waits.append):
            code, _, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1"], "album": {"id": "album-1"}}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_NETWORK)
        self.assertEqual((len(client.album_calls), waits), (1, []))

    def test_a_stop_while_waiting_mid_split_reports_what_went_in_first(self):
        # Batch 1 goes in, batch 2 meets a 503, and the app stops during the
        # wait: the album event for batch 1 must come before `stopped`.
        stop = gpmc_bridge.StopSignal()
        keys = [f"k{i}" for i in range(600)]
        client = FakeClient()
        album = {"name": "Trip", "split_missing": True}

        def fail_second_call():
            if len(client.album_calls) == 2:
                client.flaky.append(503)

        client.on_append = fail_second_call
        with mock.patch.object(gpmc_bridge, "_sleep", lambda seconds: stop.request()):
            code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": keys, "album": album}, client, stop=stop)

        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual([event["type"] for event in events[-2:]], ["album", "stopped"])
        self.assertEqual(of_type(events, "album")[0]["media_keys"], keys[:500])

    def test_a_dead_key_is_not_waited_on(self):
        waits = []
        client = FakeClient(dead_keys={"gone"})
        with mock.patch.object(gpmc_bridge, "_sleep", waits.append):
            run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["gone", "k1"], "album": SPLIT_ALBUM}, client)
        self.assertEqual(waits, [])

    def test_a_stop_during_a_retry_wait_stops_the_bridge(self):
        stop = gpmc_bridge.StopSignal()
        client = FakeClient(flaky=[503])
        with mock.patch.object(gpmc_bridge, "_sleep", lambda seconds: stop.request()):
            code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1"], "album": {"id": "album-1"}}, client, stop=stop)

        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(len(client.album_calls), 1)
        self.assertEqual(events[-1], {"type": "stopped", "v": 1})

    def test_retries_in_one_request_are_capped(self):
        attempts = []

        def flaky_call(**kwargs):
            attempts.append(kwargs)
            if len(attempts) % 2:
                raise FakeHTTPError(503)
            return "ok"

        call = gpmc_bridge._album_caller(None)
        with mock.patch.object(gpmc_bridge, "_sleep", lambda seconds: None):
            for _ in range(gpmc_bridge.ALBUM_RETRY_BUDGET):
                self.assertEqual(call(flaky_call), "ok")
            with self.assertRaises(FakeHTTPError):
                call(flaky_call)

    def test_upload_album_step_hands_dead_keys_back(self):
        client = FakeClient(dead_keys={"key-a.jpg"})
        album = dict(SPLIT_ALBUM, name="Trip")
        _, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg", "b.jpg"), "album": album}, client)

        self.assertEqual(len(of_type(events, "item")), 2)
        self.assertEqual(of_type(events, "missing_media")[0]["media_keys"], ["key-a.jpg"])
        self.assertEqual(of_type(events, "album"), [{"type": "album", "v": 1, "album_id": "album-1", "added": 1, "media_keys": ["key-b.jpg"]}])
        self.assertEqual(of_type(events, "album_failed"), [])

    def test_an_item_can_skip_the_hash_check_alone(self):
        client = FakeClient()
        request_items = items("a.jpg", "b.jpg")
        request_items[0]["force"] = True
        run({"command": "upload", "auth_data": AUTH, "items": request_items}, client)

        forced = {next(iter(call["target"].values()))["filename"]: call["force_upload"] for call in client.upload_calls}
        self.assertEqual(forced, {"a.jpg": True, "b.jpg": False})

    def test_album_failure_does_not_undo_the_uploads(self):
        client = FakeClient(album_error=RuntimeError("500 backend"))
        code, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg"), "album": {"name": "Trip"}}, client)

        self.assertEqual(code, 0)
        self.assertEqual(len(of_type(events, "item")), 1)
        self.assertEqual(of_type(events, "album_failed"), [{"type": "album_failed", "v": 1, "message": "500 backend"}])

    def test_no_album_call_when_nothing_uploaded(self):
        client = FakeClient(failing={"a.jpg"})
        run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg"), "album": {"name": "Trip"}}, client)
        self.assertEqual(client.album_calls, [])

    def test_auth_failure_is_fatal_before_any_upload(self):
        client = FakeClient(auth_error=FakeHTTPError(403))
        code, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg")}, client)

        self.assertEqual(code, gpmc_bridge.EXIT_AUTH)
        self.assertIsNone(client.upload_kwargs)
        self.assertEqual(events, [{"type": "fatal", "v": 1, "kind": "auth", "message": "403 Client Error"}])

    def test_only_a_definite_no_counts_as_refused(self):
        # The app throws away a refused credential, so a busy Google or a bug
        # must not look like a refusal.
        cases = [
            (FakeHTTPError(401), "auth"),
            (RuntimeError("Auth response does not contain bearer token"), "auth"),
            (FakeHTTPError(503), "network"),
            (FakeHTTPError(501), "network"),
            (FakeHTTPError(505), "network"),
            (FakeHTTPError(520), "network"),
            (FakeHTTPError(599), "network"),
            (FakeHTTPError(408), "network"),
            (FakeHTTPError(400), "internal"),
            (FakeHTTPError(429), "rate_limit"),
            (type("RetryError", (Exception,), {})("max retries"), "network"),
            (RuntimeError("something odd"), "internal"),
        ]
        for error, kind in cases:
            _, events, _ = run({"command": "check-auth", "auth_data": AUTH}, FakeClient(auth_error=error))
            self.assertEqual(events[0]["kind"], kind, repr(error))

    def test_a_credential_missing_fields_is_refused(self):
        _, events, _ = run({"command": "check-auth", "auth_data": AUTH}, factory_error=KeyError("client_sig"))
        self.assertEqual(events[0]["kind"], "auth")

    def test_rate_limit_while_signing_in_is_its_own_kind(self):
        code, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg")}, FakeClient(auth_error=FakeHTTPError(429)))
        self.assertEqual(code, gpmc_bridge.EXIT_RATE_LIMIT)
        self.assertEqual(events, [{"type": "fatal", "v": 1, "kind": "rate_limit", "message": "429 Client Error"}])

    def test_unreachable_network_is_not_an_auth_failure(self):
        code, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg")}, factory_error=ConnectionError("no route"))

        self.assertEqual(code, gpmc_bridge.EXIT_NETWORK)
        self.assertEqual(events[0]["kind"], "network")

    def test_an_answer_cut_short_is_a_network_failure(self):
        # requests' ChunkedEncodingError is not one of its ConnectionErrors;
        # under urllib3 2 it is also what a body shorter than its
        # Content-Length raises.
        class ChunkedEncodingError(OSError):
            pass

        code, events, _ = run({"command": "upload", "auth_data": AUTH, "items": items("a.jpg")},
                              factory_error=ChunkedEncodingError("Connection broken: IncompleteRead"))

        self.assertEqual(code, gpmc_bridge.EXIT_NETWORK)
        self.assertEqual(events[0]["kind"], "network")


class OtherCommandTests(unittest.TestCase):
    def test_check_auth_reports_the_account(self):
        client = FakeClient()
        code, events, _ = run({"command": "check-auth", "auth_data": AUTH}, client)
        self.assertEqual(code, 0)
        self.assertEqual(events, [{"type": "auth", "v": 1, "email": "someone@example.com"}])
        self.assertEqual(client.api.hash_lookups, [bytes(20)])

    def test_check_auth_fails_when_photos_refuses_the_account(self):
        client = FakeClient()
        client.api = FakeApi(photos_error=FakeHTTPError(401))
        code, events, _ = run({"command": "check-auth", "auth_data": AUTH}, client)
        self.assertEqual(code, gpmc_bridge.EXIT_AUTH)
        self.assertEqual(events[0]["kind"], "auth")
        self.assertIn("Google Photos refused the account", events[0]["message"])

    def test_email_is_fully_decoded(self):
        auth = "Email=some.one%2Btag%40gmail.com&Token=aas_et%2Fx&androidId=1"
        _, events, _ = run({"command": "check-auth", "auth_data": auth}, FakeClient())
        self.assertEqual(events[0]["email"], "some.one+tag@gmail.com")

    def test_add_to_album_uses_media_keys_directly(self):
        client = FakeClient()
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1", "k2"], "album": {"name": "Trip"}}, client)

        self.assertEqual(code, 0)
        self.assertEqual(client.album_calls, [("name", "Trip", ["k1", "k2"])])
        self.assertEqual(of_type(events, "album")[0]["album_id"], "album-new")

    def test_add_to_album_rate_limit_is_its_own_kind(self):
        client = FakeClient(album_error=FakeHTTPError(429))
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1"], "album": {"id": "a"}}, client)
        self.assertEqual(code, gpmc_bridge.EXIT_RATE_LIMIT)
        self.assertEqual(events[-1]["kind"], "rate_limit")

    def test_add_to_album_failure_is_fatal(self):
        client = FakeClient(album_error=RuntimeError("500"))
        code, events, _ = run({"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k1"], "album": {"id": "a"}}, client)
        self.assertEqual(code, gpmc_bridge.EXIT_INTERNAL)
        self.assertEqual(events[-1]["type"], "fatal")

    def test_malformed_requests_are_rejected(self):
        bad = [
            {"command": "upload", "auth_data": AUTH},
            {"command": "upload", "auth_data": AUTH, "items": [{"id": "x"}]},
            {"command": "upload", "auth_data": "", "items": items("a.jpg")},
            {"command": "upload", "auth_data": AUTH, "items": items("a.jpg"), "quality": "best"},
            {"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k"], "album": {}},
            {"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k"], "album": {"id": "a", "split_missing": "yes"}},
            {"command": "add-to-album", "auth_data": AUTH, "media_keys": ["k"], "album": {"name": "a", "retry_create": "no"}},
            {"command": "upload", "auth_data": AUTH, "items": [dict(items("a.jpg")[0], force="yes")]},
            {"command": "explode"},
        ]
        for request in bad:
            code, events, _ = run(request, FakeClient())
            self.assertEqual(code, gpmc_bridge.EXIT_REQUEST, request)
            self.assertEqual(events[0]["kind"], "request", request)


def archive(keys):
    return {"command": "archive", "auth_data": AUTH, "dedup_keys": keys}


# 2026-12-30: one more than Google's 500 a call, so there is a second chunk.
TWO_CHUNKS = [f"dedup-{i}" for i in range(501)]


class ArchiveTests(unittest.TestCase):
    def test_keys_are_archived_and_reported(self):
        client = FakeClient()
        code, events, _ = run(archive(["a", "b"]), client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(client.archive_calls, [(["a", "b"], True)])
        self.assertEqual(events, [{"type": "archived", "v": 1, "dedup_keys": ["a", "b"]}])

    def test_keys_go_in_chunks_of_500_each_reported_on_its_own(self):
        client = FakeClient()
        code, events, _ = run(archive(TWO_CHUNKS), client)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual([keys for keys, _ in client.archive_calls], [TWO_CHUNKS[:500], TWO_CHUNKS[500:]])
        self.assertEqual([e["dedup_keys"] for e in of_type(events, "archived")], [TWO_CHUNKS[:500], TWO_CHUNKS[500:]])

    def test_a_repeated_key_is_sent_once_in_the_order_given(self):
        client = FakeClient()
        run(archive(["b", "a", "b", "c", "a"]), client)

        self.assertEqual(client.archive_calls, [(["b", "a", "c"], True)])

    def test_a_refused_chunk_is_reported_and_the_next_one_still_goes(self):
        for status in (400, 404):
            with self.subTest(status):
                client = FakeClient(archive_errors=[FakeHTTPError(status)])
                with self.assertLogs("gpmc_bridge", "ERROR") as log:
                    code, events, _ = run(archive(TWO_CHUNKS), client)

                self.assertEqual(code, gpmc_bridge.EXIT_OK)
                self.assertEqual(of_type(events, "archive_failed"),
                                 [{"type": "archive_failed", "v": 1, "dedup_keys": TWO_CHUNKS[:500], "message": f"{status} Client Error"}])
                self.assertEqual([e["dedup_keys"] for e in of_type(events, "archived")], [TWO_CHUNKS[500:]])
                self.assertEqual(of_type(events, "fatal"), [])
                self.assertNotIn("dedup-", "\n".join(log.output))

    def test_any_other_failure_ends_the_run_and_keeps_what_was_reported(self):
        cases = [
            (FakeHTTPError(429), "rate_limit", gpmc_bridge.EXIT_RATE_LIMIT),
            (FakeHTTPError(401), "auth", gpmc_bridge.EXIT_AUTH),
            (FakeHTTPError(403), "auth", gpmc_bridge.EXIT_AUTH),
            # 408 is a request that timed out, not a no to these keys.
            (FakeHTTPError(408), "network", gpmc_bridge.EXIT_NETWORK),
            (FakeHTTPError(503), "network", gpmc_bridge.EXIT_NETWORK),
            (ConnectionError("Connection aborted."), "network", gpmc_bridge.EXIT_NETWORK),
            (RuntimeError("unexpected"), "internal", gpmc_bridge.EXIT_INTERNAL),
        ]
        keys = [f"dedup-{i}" for i in range(1001)]
        for error, kind, exit_code in cases:
            with self.subTest(str(error)):
                client = FakeClient(archive_errors=[None, error])
                with self.assertLogs("gpmc_bridge", "ERROR"):
                    code, events, _ = run(archive(keys), client)

                self.assertEqual(code, exit_code)
                self.assertEqual(len(client.archive_calls), 2)
                self.assertEqual([e["dedup_keys"] for e in of_type(events, "archived")], [keys[:500]])
                self.assertEqual(of_type(events, "archive_failed"), [])
                self.assertEqual((events[-1]["type"], events[-1]["kind"]), ("fatal", kind))

    def test_bad_keys_are_a_request_error_before_signing_in(self):
        bad = [{"command": "archive", "auth_data": AUTH}, archive([]), archive("a"), archive(["a", 1]), archive(["a", ""])]
        for request in bad:
            with self.subTest(request.get("dedup_keys", "missing")):
                code, events, calls = run(request, FakeClient())

                self.assertEqual(code, gpmc_bridge.EXIT_REQUEST)
                self.assertEqual(events[0]["kind"], "request")
                self.assertEqual(calls, [])

    def test_a_stop_before_the_next_chunk_ends_in_stopped(self):
        # What SIGTERM does between calls raises at once; a stop only noted
        # (no raise reached the loop) must still send nothing more.
        for name, ask in (("raised", gpmc_bridge.StopSignal.request),
                          ("noted", lambda stop: setattr(stop, "requested", True))):
            with self.subTest(name):
                stop = gpmc_bridge.StopSignal()
                client = FakeClient()
                code, events, _ = run(archive(TWO_CHUNKS), client, stop=stop,
                                      on_event=lambda event: event["type"] == "archived" and ask(stop))

                self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
                self.assertEqual(len(client.archive_calls), 1)
                self.assertEqual([e["dedup_keys"] for e in of_type(events, "archived")], [TWO_CHUNKS[:500]])
                self.assertEqual(events[-1], {"type": "stopped", "v": 1})


class ProcessTests(unittest.TestCase):
    """main() over a real pipe: stdout must carry nothing but protocol lines."""

    def bridge(self, request):
        script = Path(gpmc_bridge.__file__)
        return subprocess.run([sys.executable, "-I", str(script)], input=json.dumps(request), capture_output=True, text=True, timeout=60)

    def test_version_answers_without_auth(self):
        proc = self.bridge({"command": "version"})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = [json.loads(line) for line in proc.stdout.splitlines()]
        self.assertEqual(len(lines), 1)
        self.assertEqual(lines[0]["type"], "version")
        self.assertEqual(lines[0]["protocol"], gpmc_bridge.PROTOCOL_VERSION)

    def test_garbage_on_stdin_is_a_request_error(self):
        proc = subprocess.run([sys.executable, "-I", gpmc_bridge.__file__], input="{not json", capture_output=True, text=True, timeout=60)
        self.assertEqual(proc.returncode, gpmc_bridge.EXIT_REQUEST)
        self.assertEqual(json.loads(proc.stdout)["kind"], "request")

    def test_stray_prints_go_to_stderr(self):
        # gpmc logs through rich, whose console writes to stdout; inside
        # protocol_stdout() that must land on stderr instead.
        code = (
            "import sys; sys.path.insert(0, sys.argv[1]); import gpmc_bridge\n"
            "with gpmc_bridge.protocol_stdout() as out:\n"
            "    print('rich console noise')\n"
            "    out.write('{}\\n')\n"
        )
        proc = subprocess.run([sys.executable, "-I", "-c", code, str(Path(gpmc_bridge.__file__).parent)], capture_output=True, text=True, timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout, "{}\n")
        self.assertIn("rich console noise", proc.stderr)


class FailureLogPathTests(unittest.TestCase):
    def test_native_logged_path_matches_posix_result_key(self):
        path = Path("fixture photos") / "retry.jpg"
        handler = gpmc_bridge.FailureLog()
        record = logging.LogRecord("gpmc", logging.ERROR, "", 0,
                                   f"Error uploading file {path}: 429 Client Error", (), None)
        handler.emit(record)
        self.assertEqual(handler.reasons[gpmc_bridge._path_key(str(path))], "429 Client Error")


if __name__ == "__main__":
    unittest.main()
