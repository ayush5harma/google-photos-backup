"""The iOS adapter, against the fake Google of the bridge tests.

    python3 -B -m unittest discover -s iOS/Python/tests

The tests that need the pinned packages themselves run when they are there:
in IOS_APP_PACKAGES, else where scripts/fetch-ios-python.sh puts them."""
import json
import logging
import os
import pathlib
import subprocess
import sys
import tempfile
import textwrap
import threading
import unittest
from unittest.mock import patch

ROOT = pathlib.Path(__file__).resolve().parents[3]
PATHS = [str(ROOT / "Bridge"), str(ROOT / "Bridge/tests"), str(ROOT / "iOS/Python")]
sys.path[:0] = PATHS
import gpmc_bridge  # noqa: E402
import ios_bridge  # noqa: E402
import replicate  # noqa: E402
from replicate_world import Account, HTTPError, SourceClient, TargetClient, parse_world  # noqa: E402

APP_PACKAGES = pathlib.Path(os.environ.get("IOS_APP_PACKAGES") or ROOT / "iOS/Python/Support/app_packages")


class Request:
    """One ios_bridge.run with the two pipes the Swift side holds."""

    def __init__(self, case):
        self.events = []
        self.events_read, self.events_write = os.pipe()
        self.cancel_read, self.cancel_write = os.pipe()
        self.log = case.log
        case.addCleanup(self._close)

    def cancel(self):
        os.write(self.cancel_write, b"\x01")

    def run(self, payload, factory):
        def read():
            with os.fdopen(self.events_read, "rb", closefd=False) as stream:
                for line in stream:
                    self.events.append(json.loads(line))
        reader = threading.Thread(target=read)
        reader.start()
        body = payload if isinstance(payload, str) else json.dumps(payload)
        try:
            return ios_bridge.run(body, self.events_write, self.cancel_read, str(self.log), client_factory=factory)
        finally:
            os.close(self.events_write)
            self.events_write = None
            reader.join(10)

    def of(self, kind):
        return [event for event in self.events if event["type"] == kind]

    def _close(self):
        for fd in (self.events_read, self.events_write, self.cancel_read, self.cancel_write):
            if fd is not None:
                os.close(fd)


class Case(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dir = pathlib.Path(temp.name)
        self.log = self.dir / "replicate.log"
        self.src, self.dst = Account("ref@example.com"), Account("dst@example.com")
        self.source, self.target = SourceClient(self.src), TargetClient(self.dst)
        parser = patch.object(gpmc_bridge, "_db_update_parser", lambda: parse_world)
        parser.start()
        self.addCleanup(parser.stop)

    def factory(self, auth_data, timeout):
        return self.source if auth_data == self.src.auth else self.target

    def path(self, name):
        return str(self.dir / name)

    def request(self, payload, run=None):
        run = run or Request(self)
        return run.run(payload, self.factory), run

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

    def logged(self):
        return self.log.read_text(encoding="utf-8")


class CommandTests(Case):
    def test_snapshot_plan_and_apply_copy_at_original_quality(self):
        self.src.add_item("a.jpg")
        self.src.add_item("b.jpg")
        serving = self.factory
        # The fake reference only serves downloads: its library is read through a second fake.
        self.factory = lambda auth, timeout: TargetClient(self.src if auth == self.src.auth else self.dst)
        for auth, name in ((self.src.auth, "source"), (self.dst.auth, "target")):
            code, _ = self.request({"command": "snapshot", "auth_data": auth, "out": self.path(name + ".json"), "timeout": 60})
            self.assertEqual(code, 0)
        self.factory = serving
        code, run = self.request({"command": "replicate-plan", "source": self.path("source.json"),
                                  "target": self.path("target.json"), "ledger": self.path("ledger.json"), "out": self.path("plan.json")})
        self.assertEqual(code, 0)
        self.assertEqual(run.of("plan")[0]["summary"]["copy"], 2)
        code, run = self.request({"command": "replicate-apply", "auth_data": self.dst.auth, "source_auth_data": self.src.auth,
                                  "plan": self.path("plan.json"), "source": self.path("source.json"),
                                  "target": self.path("target.json"), "ledger": self.path("ledger.json"), "work_dir": self.path("work")})
        self.assertEqual(code, 0)
        self.assertEqual(run.of("replicate_done")[0]["copied"], 2)
        self.assertEqual(run.events[-1]["type"], "done")
        self.assertEqual(len(self.target.upload_calls), 2)
        for call in self.target.upload_calls:
            self.assertIs(call["saver"], False)
            self.assertIs(call["use_quota"], False)

    def test_version_answers_without_a_sign_in(self):
        self.factory = lambda auth, timeout: self.fail("version signed in")
        code, run = self.request({"command": "version"})
        self.assertEqual(code, 0)
        self.assertEqual([event["type"] for event in run.events], ["version"])
        self.assertEqual(run.events[0]["protocol"], gpmc_bridge.PROTOCOL_VERSION)

    def test_only_the_replicate_commands_and_version_are_accepted(self):
        self.factory = lambda auth, timeout: self.fail("signed in for a refused command")
        for command in ("upload", "check-auth", "add-to-album", "verify-original", "serve", None):
            code, run = self.request({"command": command, "auth_data": self.dst.auth})
            self.assertEqual(code, gpmc_bridge.EXIT_REQUEST, command)
            self.assertEqual([(event["type"], event["kind"]) for event in run.events], [("fatal", "request")], command)

    def test_a_body_that_is_not_a_request_is_refused_without_quoting_it(self):
        for body in ('{"auth_data": "aas_et/secret', '["a"]'):
            code, run = self.request(body)
            self.assertEqual(code, gpmc_bridge.EXIT_REQUEST)
            self.assertNotIn("aas_et", json.dumps(run.events))

    def test_a_broken_reader_ends_the_request(self):
        run = Request(self)
        os.close(run.events_read)
        run.events_read = None
        self.assertEqual(ios_bridge.run('{"command": "version"}', run.events_write, run.cancel_read, str(self.log)),
                         gpmc_bridge.EXIT_STOPPED)


class StopTests(Case):
    """The app's terminate() stands for SIGTERM."""

    def test_a_cancelled_request_never_signs_in(self):
        self.src.add_item("a.jpg")
        made = []
        self.factory = lambda auth, timeout: made.append(auth)
        run = Request(self)
        run.cancel()
        code, run = self.request({"command": "snapshot", "auth_data": self.src.auth, "out": self.path("s.json")}, run)
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(made, [])
        self.assertEqual([event["type"] for event in run.events], ["stopped"])

    def test_the_next_request_is_not_cancelled_by_the_last_one(self):
        run = Request(self)
        run.cancel()
        self.assertEqual(self.request({"command": "version"}, run)[0], gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(self.request({"command": "version"})[0], 0)

    def test_a_cancel_between_library_pages_reads_no_further_page(self):
        self.dst.add_item("a.jpg")
        asked = []
        run = Request(self)
        first = self.target.api.get_library_state
        # parse_world never gives a resume token; this one does.
        parser = patch.object(gpmc_bridge, "_db_update_parser",
                              lambda: lambda raw: ("", raw["1"]["1"], list(raw.get("_items", [])), []))
        parser.start()
        self.addCleanup(parser.stop)

        def state(token=""):
            page = first(token)
            page["1"]["1"] = "p1"
            return page

        def page(token):
            asked.append(token)
            run.cancel()
            return {"1": {"1": f"p{len(asked) + 1}", "3": []}}
        self.target.api.get_library_state = state
        self.target.api.get_library_page_init = page
        code, run = self.request({"command": "snapshot", "auth_data": self.dst.auth, "out": self.path("t.json")}, run)
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(asked, ["p1"])
        self.assertEqual(run.events[-1]["type"], "stopped")
        self.assertFalse(pathlib.Path(self.path("t.json")).exists())

    def test_a_cancel_ends_an_upload_in_flight_before_it_commits(self):
        self.src.add_item("a.jpg")
        run = Request(self)
        outcome = {}

        def upload(target, progress_callback=None, **kwargs):
            run.cancel()
            try:
                progress_callback({"phase": "uploading", "path": "x", "bytes_completed": 1, "bytes_total": 2})
            except BaseException as error:
                outcome["raised"] = type(error)
                raise
            outcome["committed"] = True
            return {}
        self.target.upload = upload
        code, run = self.request(self.apply_request(), run)
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(outcome, {"raised": gpmc_bridge.StopRequested})

    def test_the_upload_watch_comes_off_the_client_when_the_request_ends(self):
        # The watch holds the client through the client's own upload method.
        # Left on, the pair kept each other alive, and the master token with
        # them, until a cycle collection that may never come.
        self.src.add_item("a.jpg")
        self.request(self.apply_request())
        self.assertNotIn("upload", vars(self.source))
        self.assertNotIn("upload", vars(self.target))

    def test_a_client_that_had_its_own_upload_gets_it_back(self):
        self.src.add_item("a.jpg")
        calls = []
        original = self.target.upload

        def mine(*args, **kwargs):
            calls.append(1)
            return original(*args, **kwargs)
        self.target.upload = mine
        self.request(self.apply_request())
        self.assertIs(vars(self.target)["upload"], mine)
        self.assertTrue(calls)

    def test_no_engine_thread_outlives_the_request(self):
        # The app frees the accounts when the call returns: an upload still
        # running then would overlap a backup, or a signed-out account.
        self.src.add_item("a.jpg")
        run = Request(self)
        release, started = threading.Event(), threading.Event()
        finished = []

        def upload(target, progress_callback=None, **kwargs):
            started.set()
            release.wait(10)
            finished.append(True)
            return {}
        self.target.upload = upload

        def cancel():
            started.wait(10)
            run.cancel()
            threading.Timer(0.5, release.set).start()
        threading.Thread(target=cancel).start()
        code, _ = self.request(self.apply_request(), run)
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(finished, [True])
        self.assertEqual([thread.name for thread in threading.enumerate() if thread.name.startswith("replicate-")], [])

    def test_a_cancel_during_the_last_removal_confirmation_trashes_nothing(self):
        # The engine's own stop checks must see the cancel at once, not at the
        # next event, which progress throttling can leave unsent.
        gone = [self.src.add_item(f"{n}.jpg") for n in range(3)]
        self.assertEqual(self.request(self.apply_request())[0], 0)
        for key in gone:
            del self.src.items[key]
        run = Request(self)
        asked = []
        ask = self.source.api.find_remote_media_by_hash

        def confirm(sha1_hash):
            asked.append(sha1_hash)
            if len(asked) == len(gone):
                run.cancel()
            return ask(sha1_hash)
        self.source.api.find_remote_media_by_hash = confirm
        code, run = self.request({**self.apply_request(), "confirm_removals": True}, run)
        self.assertEqual(len(asked), len(gone))
        self.assertEqual([detail for name, detail in self.target.calls if name == "trash"], [])
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(run.events[-1]["type"], "stopped")

    def test_a_cancel_during_an_album_fill_adds_no_further_batch_and_records_the_album(self):
        keys = [self.src.add_item(f"{n}.jpg") for n in range(1200)]
        for key in keys:
            self.dst.items[key] = dict(self.src.items[key], k=f"d-{key}")
        self.src.add_album("Trip", keys)
        run = Request(self)
        self.target.on_album = lambda count, title: run.cancel()
        code, run = self.request(self.apply_request(), run)
        calls = [name for name, detail in self.target.calls if name in ("create_album", "add_media_to_album")]
        self.assertEqual(calls, ["create_album"])
        self.assertEqual(code, gpmc_bridge.EXIT_STOPPED)
        self.assertEqual(run.events[-1]["type"], "stopped")
        recorded = json.loads(pathlib.Path(self.path("ledger.json")).read_text())["albums"]
        self.assertEqual([album["target"] for album in recorded.values()], list(self.dst.albums))


class FailureTests(Case):
    def refuse_uploads(self, status):
        def refuse(*args, **kwargs):
            raise HTTPError(status)
        self.target.api.get_upload_token = refuse

        def upload(target, progress_callback=None, **kwargs):
            # What gpmc 0.9.0 does with a failed upload: logs it, returns {}.
            try:
                self.target.api.get_upload_token("hash", 1)
            except Exception as error:
                logging.getLogger("rich").error(f"Error uploading file {next(iter(target))}: {error}")
            return {}
        self.target.upload = upload

    def test_a_429_that_gpmc_swallows_during_an_upload_holds_the_run(self):
        # gpmc only logs it, so the engine depends on the log record.
        for index in range(5):
            self.src.add_item(f"{index}.jpg")
        self.refuse_uploads(429)
        code, run = self.request(self.apply_request())
        self.assertEqual(code, gpmc_bridge.EXIT_RATE_LIMIT)
        self.assertEqual([event["kind"] for event in run.of("fatal")], ["rate_limit"])
        self.assertEqual(run.of("replicate_done"), [])
        self.assertEqual(run.events[-1]["type"], "fatal")

    def test_another_refused_upload_fails_only_its_item_and_says_why(self):
        self.src.add_item("a.jpg")
        self.refuse_uploads(413)
        code, run = self.request(self.apply_request())
        self.assertEqual(code, 0)
        self.assertEqual(run.of("replicate_item_failed")[0]["message"], "Google refused the upload (HTTP 413)")
        self.assertIn("413 Client Error", self.logged())
        self.assertNotIn("hidden", self.logged())


SECRETS = ("aas_et/AKppINtopsecret", "ya29.a0secretbearer", "SECRETSIGNATURE", "SECRETCOOKIE", "private.person@example.com",
           "secretupload", "secretdownloadpath")


class RedactionTests(Case):
    def test_credentials_addresses_and_signed_urls_are_masked(self):
        text = "\n".join([
            "androidId=deadbeef&Email=private.person%40example.com&Token=aas_et%2FAKppINtopsecret&lang=en",
            "Auth=ya29.a0secretbearer", "Authorization: Bearer ya29.a0secretbearer",
            "{'Auth': 'ya29.a0secretbearer', 'SID': 'SECRETCOOKIE', 'Expiry': '1'}",
            "Set-Cookie: NID=SECRETCOOKIE; path=/", "private.person@example.com",
            "403 Client Error: Forbidden for url: https://lh3.googleusercontent.com/dl/secretdownloadpath=d?sig=SECRETSIGNATURE",
            "Retrying after connection broken: /data/upload/uploadmedia/interactive?upload_id=secretupload",
            "Max retries exceeded with url: /dl/secretdownloadpath (Caused by X)",
        ])
        redacted = ios_bridge.redact(text)
        for secret in SECRETS:
            self.assertNotIn(secret, redacted)
        self.assertNotIn("private.person", redacted)
        self.assertIn("p***@example.com", redacted)
        self.assertIn("https://lh3.googleusercontent.com/<redacted>", redacted)
        self.assertIn("403 Client Error: Forbidden", redacted)

    def test_an_unexpected_error_is_logged_without_its_secrets(self):
        def factory(auth_data, timeout):
            raise RuntimeError("ya29.a0secretbearer at https://x.example/y?sig=SECRETSIGNATURE")
        self.factory = factory
        code, run = self.request({"command": "snapshot", "auth_data": self.src.auth, "out": self.path("s.json")})
        self.assertEqual(code, gpmc_bridge.EXIT_INTERNAL)
        self.assertEqual(run.events[-1]["type"], "fatal")
        self.assertIn("authentication failed", self.logged())
        for secret in ("a0secretbearer", "SECRETSIGNATURE"):
            self.assertNotIn(secret, self.logged())

    def test_the_log_is_private_marks_each_request_and_rotates(self):
        self.log.write_text("x" * (ios_bridge.LOG_LIMIT + 1))
        self.request({"command": "version"})
        self.assertIn("x" * 100, pathlib.Path(str(self.log) + ".1").read_text())
        self.assertRegex(self.logged(), r"^--- \d{4}-\d\d-\d\dT.* version\n")
        self.assertEqual(self.log.stat().st_mode & 0o777, 0o600)

    def test_nothing_reaches_stdout_or_stderr(self):
        # On iOS 3.13 both go to the device's system log.
        child = textwrap.dedent("""
            import json, logging, os, sys, threading, warnings
            sys.path[:0] = json.loads(sys.argv[1])
            import ios_bridge

            ios_bridge.quieten()

            def noisy(*args):
                secret = "ya29.a0secretbearer private.person@example.com"
                print(secret)
                print(secret, file=sys.stderr)
                warnings.warn(secret)
                logging.getLogger("rich").error(secret)
                thread = threading.Thread(target=lambda: int(secret))
                thread.start()
                thread.join()
                raise RuntimeError(secret)

            def request():
                events, cancel = os.pipe(), os.pipe()
                ios_bridge.run(json.dumps({"command": "snapshot", "auth_data": "Email=a@example.com", "out": sys.argv[3]}),
                               events[1], cancel[0], sys.argv[2], client_factory=noisy)

            request()
            # A thread the engine abandoned speaks after the request.
            logging.getLogger("late").warning("ya29.a0secretbearer")
            print("ya29.a0secretbearer")
        """)
        done = subprocess.run([sys.executable, "-I", "-B", "-c", child, json.dumps(PATHS), str(self.log), self.path("s.json")],
                              capture_output=True, timeout=60)
        self.assertEqual((done.returncode, done.stdout, done.stderr), (0, b"", b""))
        log = self.logged()
        self.assertIn("ya29.<redacted>", log)
        self.assertNotIn("a0secretbearer", log)
        self.assertNotIn("private.person", log)


@unittest.skipUnless((APP_PACKAGES / "gpmc").is_dir(), "the pinned packages are not fetched")
class PinnedPackagesTests(unittest.TestCase):
    def run_child(self, code, *args):
        done = subprocess.run([sys.executable, "-I", "-B", "-c", textwrap.dedent(code), json.dumps(PATHS + [str(APP_PACKAGES)]), *args],
                              capture_output=True, timeout=120)
        self.assertEqual(done.returncode, 0, done.stderr.decode())
        return done

    def test_initialize_loads_gpmc_off_the_main_thread_and_leaves_the_signals_alone(self):
        with tempfile.TemporaryDirectory() as folder:
            log = os.path.join(folder, "log")
            self.run_child("""
                import json, signal, sys, threading
                sys.path[:0] = json.loads(sys.argv[1])
                before, register = signal.getsignal(signal.SIGINT), signal.signal
                failures = []

                def start():
                    try:
                        import ios_bridge
                        ios_bridge.initialize(sys.argv[2])
                        assert "gpmc.client" in sys.modules and "replicate" in sys.modules
                    except BaseException as error:
                        failures.append(repr(error))

                thread = threading.Thread(target=start)
                thread.start()
                thread.join()
                assert signal.getsignal(signal.SIGINT) is before, "SIGINT changed"
                assert signal.signal is register
                if failures:
                    sys.__stderr__.write(failures[0])
                    raise SystemExit(1)
            """, log)

    def test_the_real_client_is_built_without_a_word_outside_the_log(self):
        with tempfile.TemporaryDirectory() as folder:
            log = os.path.join(folder, "log")
            done = self.run_child("""
                import json, logging, sys
                sys.path[:0] = json.loads(sys.argv[1])
                import gpmc_bridge, ios_bridge
                ios_bridge.initialize(sys.argv[2])
                # No request: Client signs in only when a token is first asked for.
                auth = "androidId=abc&Email=private.person@example.com&lang=en_US&Token=aas_et/AKppINtopsecret"
                gpmc_bridge.default_client_factory(auth, 5)
                assert gpmc_bridge.missing_gpmc_functions() == []
            """, log)
            self.assertEqual((done.stdout, done.stderr), (b"", b""))
            text = pathlib.Path(log).read_text()
            self.assertIn("User: p***@example.com", text)
            self.assertNotIn("topsecret", text)


if __name__ == "__main__":
    unittest.main()
