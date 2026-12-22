"""The sign-in canary's verdicts, retries and issue writing, without network access."""

import base64
import importlib.util
import io
import json
import logging
import os
from pathlib import Path
import socket
import sys
import tempfile
import types
import unittest
from unittest.mock import patch
import warnings

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Bridge"))
import icloud_bridge  # noqa: E402

SCRIPT = Path(__file__).resolve().parents[1] / "icloud-sign-in-canary.py"
spec = importlib.util.spec_from_file_location("icloud_canary", SCRIPT)
canary = importlib.util.module_from_spec(spec)
spec.loader.exec_module(canary)


# Stand-ins matched by class name, as the bridge matches the provider's errors.
class PyiCloudFailedLoginException(Exception):
    pass


class PyiCloudServiceUnavailableException(Exception):
    pass


class PyiCloudConnectionErrorException(Exception):
    pass


class PyiCloudAPIResponseException(Exception):
    def __init__(self, code):
        super().__init__("private response text")
        self.code = code


def failed_login(cause_code):
    error = PyiCloudFailedLoginException("private message")
    error.__cause__ = PyiCloudAPIResponseException(cause_code)
    return error


class ClassifyTests(unittest.TestCase):
    def test_a_rejected_made_up_account_past_the_first_step_is_healthy(self):
        self.assertEqual(canary.classify(failed_login("401"), 200), "healthy")

    def test_a_503_or_any_5xx_is_a_refusal(self):
        self.assertEqual(canary.classify(PyiCloudServiceUnavailableException(), 503), "refused")
        self.assertEqual(canary.classify(PyiCloudAPIResponseException("502"), 200), "refused")
        # The provider wraps a 500 from the second step in a failed login.
        self.assertEqual(canary.classify(failed_login("500"), 200), "refused")
        self.assertEqual(canary.classify(KeyError("salt"), 500), "refused")

    def test_a_failed_login_from_the_first_step_is_not_healthy(self):
        # A blocking page at signin/init also ends as a failed login.
        self.assertEqual(canary.classify(failed_login("403"), 403), "unexpected")
        self.assertEqual(canary.classify(failed_login("401"), None), "unexpected")

    def test_connection_errors_and_timeouts_are_network(self):
        for error in (PyiCloudConnectionErrorException(), ConnectionResetError(), TimeoutError(),
                      type("ReadTimeout", (Exception,), {})()):
            self.assertEqual(canary.classify(error, None), "network", type(error).__name__)

    def test_a_first_step_still_refused_with_400_is_a_refusal(self):
        # Apple's 400 and -900007 has no salt; the bridge calls that a refusal too.
        self.assertEqual(canary.classify(KeyError("salt"), 400), "refused")

    def test_anything_else_and_a_successful_sign_in_are_unexpected(self):
        self.assertEqual(canary.classify(KeyError("salt"), 200), "unexpected")
        self.assertEqual(canary.classify(KeyError("c"), 400), "unexpected")
        self.assertEqual(canary.classify(ModuleNotFoundError("pyicloud_ipd"), None), "unexpected")
        self.assertEqual(canary.classify(None, 200), "unexpected")

    def test_exit_codes_are_distinct(self):
        self.assertEqual(canary.EXIT["healthy"], 0)
        self.assertEqual(len(set(canary.EXIT.values())), 4)
        # 1 and 2 are a crash and a usage error, never a verdict.
        self.assertFalse({1, 2} & set(canary.EXIT.values()))


def refused_503():
    return PyiCloudServiceUnavailableException(), [503]


class RunTests(unittest.TestCase):
    def run_with(self, *outcomes):
        attempt = iter(outcomes)
        directories, pauses = [], []

        def once(directory):
            directories.append(directory)
            self.assertTrue(directory.is_dir())
            return next(attempt)

        result = canary.settle(once, pause=pauses.append)
        self.assertEqual(len(set(directories)), 1)
        self.assertFalse(directories[0].exists())
        return result, len(directories), pauses

    def test_one_job_sends_at_most_eight_first_steps(self):
        self.assertEqual(canary.ATTEMPTS, 2)
        self.assertEqual(canary.ATTEMPTS * icloud_bridge.SIGN_IN_INIT_ATTEMPTS, 8)

    def test_healthy_settles_at_once(self):
        result, tries, pauses = self.run_with((failed_login("401"), [200]))
        self.assertEqual(result, ("healthy", "PyiCloudFailedLoginException", [200]))
        self.assertEqual((tries, pauses), (1, []))

    def test_every_first_step_is_kept_and_the_last_one_decides(self):
        result, tries, _ = self.run_with((failed_login("401"), [400, 200]))
        self.assertEqual(result, ("healthy", "PyiCloudFailedLoginException", [400, 200]))
        self.assertEqual(tries, 1)

    def test_a_lasting_failure_settles_after_two_tries_with_a_pause(self):
        lasting = (KeyError("salt"), [400] * 4)
        result, tries, pauses = self.run_with(lasting, lasting)
        self.assertEqual(result, ("refused", "KeyError", [400] * 8))
        self.assertEqual((tries, pauses), (2, [canary.PAUSE_SECONDS]))

    def test_the_first_503_ends_the_job(self):
        # A rate limit answers 503 to everything; asking again only prolongs it.
        for outcome, statuses in ((refused_503(), [503]),
                                  ((PyiCloudServiceUnavailableException(), [400, 503]), [400, 503]),
                                  # However a later provider reports a first-step 503.
                                  ((KeyError("salt"), [503]), [503]),
                                  # A 503 from a later step leaves the first step's 200.
                                  ((PyiCloudServiceUnavailableException(), [200]), [200])):
            result, tries, pauses = self.run_with(outcome)
            self.assertEqual((result[0], result[2]), ("refused", statuses))
            self.assertEqual((tries, pauses), (1, []))

    def test_a_refusal_outranks_a_later_network_failure(self):
        lost = (PyiCloudConnectionErrorException(), [])
        result, _, _ = self.run_with((KeyError("salt"), [400] * 4), lost)
        self.assertEqual(result, ("refused", "KeyError", [400] * 4 + [None]))
        result, _, _ = self.run_with(lost, lost)
        self.assertEqual(result, ("network", "PyiCloudConnectionErrorException", [None, None]))

    def test_a_healthy_second_try_clears_the_first(self):
        result, tries, _ = self.run_with((KeyError("salt"), [400] * 4), (failed_login("401"), [200]))
        self.assertEqual((result[0], tries), ("healthy", 2))

    def test_attempt_records_every_first_step_and_nothing_else(self):
        base = "https://idmsa.apple.com/appleauth/auth/signin/"
        answers = iter([400, 200, 401])

        class Session:
            def send(self, request, **kwargs):
                return types.SimpleNamespace(status_code=next(answers))

        def make_service(account, password, cookie_dir):
            session = Session()
            for step in ("init", "init", "complete?isRememberMeEnabled=true"):
                session.send(types.SimpleNamespace(url=base + step))
            raise failed_login("401")

        original = Session.send
        with patch.dict(sys.modules, {"requests": types.SimpleNamespace(Session=Session),
                                      "icloud_bridge": types.SimpleNamespace(make_service=make_service)}):
            error, statuses = canary.attempt_sign_in(Path("cookies"))
        self.assertIsInstance(error, PyiCloudFailedLoginException)
        self.assertEqual(statuses, [400, 200])
        self.assertIs(Session.send, original)

    def run_main(self, settled, environment=None):
        with patch.object(canary, "load_provider"), \
                patch.object(canary, "settle", return_value=settled), \
                patch.dict(os.environ, {"GITHUB_OUTPUT": "", **(environment or {})}), \
                patch("sys.stdout", new_callable=io.StringIO) as printed:
            return canary.main([]), printed.getvalue()

    def test_one_line_gives_the_class_name_and_every_first_step(self):
        with tempfile.TemporaryDirectory() as folder:
            output = Path(folder) / "outputs"
            code, printed = self.run_main(("healthy", "PyiCloudFailedLoginException", [400, None, 200]),
                                          {"GITHUB_OUTPUT": str(output)})
            self.assertEqual(code, 0)
            self.assertEqual(printed, "healthy: PyiCloudFailedLoginException (signin/init 400, none, 200)\n")
            self.assertEqual(output.read_text(),
                             "verdict=healthy\nexception=PyiCloudFailedLoginException\n"
                             "statuses=400, none, 200\n")

    def test_each_verdict_returns_its_exit_code(self):
        for verdict, code in canary.EXIT.items():
            self.assertEqual(self.run_main((verdict, "KeyError", [None]))[0], code)

    def test_nothing_the_provider_logs_or_warns_is_printed(self):
        def noisy(cookie_dir):
            logging.getLogger("pyicloud_ipd.base").critical("private account text")
            logging.getLogger("elsewhere").error("private response text")
            warnings.warn("private warning text")
            return failed_login("401"), [200]

        with patch.object(canary, "load_provider"), patch.object(canary, "attempt_sign_in", noisy), \
                patch.dict(os.environ, {"GITHUB_OUTPUT": ""}), warnings.catch_warnings(), \
                patch("sys.stdout", new_callable=io.StringIO) as printed, \
                patch("sys.stderr", new_callable=io.StringIO) as errors:
            warnings.simplefilter("always")
            self.assertEqual(canary.main([]), 0)
        self.assertNotIn("private", printed.getvalue() + errors.getvalue())

    def test_a_broken_install_stops_before_any_attempt(self):
        with patch.dict(sys.modules, {"pyicloud_ipd": None}), \
                patch.object(canary, "attempt_sign_in") as attempt, \
                patch("sys.stdout", new_callable=io.StringIO) as printed:
            with self.assertRaises(ImportError):
                canary.main([])
        attempt.assert_not_called()
        self.assertEqual(printed.getvalue(), "")

    def test_the_account_is_made_up(self):
        self.assertTrue(canary.ACCOUNT.endswith("@example.com"))


def no_network(*args, **kwargs):
    raise AssertionError("this test must not open a connection")


@unittest.skipUnless(os.environ.get("CANARY_SITE_PACKAGES"),
                     "set CANARY_SITE_PACKAGES to the installed requirements")
class PinnedProviderTests(unittest.TestCase):
    """The real library and bridge against a stubbed transport: Apple is never asked."""

    @classmethod
    def setUpClass(cls):
        sys.path.insert(0, os.environ["CANARY_SITE_PACKAGES"])

    def run_canary(self, *first_step):
        import requests

        answers = iter(first_step)
        sent = []

        def reply(status, body, request):
            response = requests.Response()
            response.status_code, response.url, response.request = status, request.url, request
            response.headers["Content-Type"] = "application/json"
            response._content = json.dumps(body).encode()
            return response

        def send(adapter, request, **kwargs):
            sent.append(request.url)
            if "/signin/complete" in request.url:
                return reply(401, {"serviceErrors": [{"code": "-20101"}]}, request)
            assert request.url.endswith("/signin/init"), "unexpected request"
            status = next(answers)
            if status != 200:
                return reply(status, {"serviceErrors": [{"code": "-900007"}]}, request)
            encoded = base64.b64encode(bytes([2]) * 256).decode()
            return reply(200, {"salt": encoded, "b": encoded, "c": "c", "iteration": 1,
                               "protocol": "s2k"}, request)

        with patch.object(socket.socket, "connect", no_network), \
                patch.object(socket, "getaddrinfo", no_network), \
                patch.object(requests.adapters.HTTPAdapter, "send", send):
            canary.load_provider()
            result = canary.settle(canary.attempt_sign_in, pause=lambda seconds: None)
        return result, sum("/signin/init" in url for url in sent)

    def test_one_refusal_then_accepted_is_healthy_after_two_first_steps(self):
        result, first_steps = self.run_canary(400, 200)
        self.assertEqual(result, ("healthy", "PyiCloudFailedLoginException", [400, 200]))
        self.assertEqual(first_steps, 2)

    def test_a_lasting_400_stops_at_eight_first_steps(self):
        result, first_steps = self.run_canary(*[400] * 20)
        self.assertEqual(result, ("refused", "KeyError", [400] * 8))
        self.assertEqual(first_steps, 8)

    def test_a_503_is_asked_once(self):
        result, first_steps = self.run_canary(*[503] * 20)
        self.assertEqual(result, ("refused", "PyiCloudServiceUnavailableException", [503]))
        self.assertEqual(first_steps, 1)


class ReportTests(unittest.TestCase):
    ENV = {"GITHUB_TOKEN": "synthetic-token", "GITHUB_REPOSITORY": "owner/repo", "DRY_RUN": "false",
           "CANARY_VERDICT": "refused", "CANARY_EXCEPTION": "PyiCloudServiceUnavailableException",
           "CANARY_STATUSES": "503"}

    def report(self, issues, **env):
        writes, paths = [], []

        def request(url, payload=None):
            writes.append((url, payload))
            return {"number": 7}

        def pages(path):
            paths.append(path)
            return issues

        with patch.dict(os.environ, {**self.ENV, **env}), \
                patch.object(canary.Client, "request", side_effect=request), \
                patch.object(canary.Client, "pages", side_effect=pages), \
                patch("sys.stdout", new_callable=io.StringIO) as printed:
            self.assertEqual(canary.main(["--report"]), 0)
        self.assertEqual(paths, ["/repos/owner/repo/issues?state=open"])
        return writes, printed.getvalue()

    def test_opens_one_issue_with_the_class_name_and_the_checklist(self):
        writes, _ = self.report([])
        self.assertEqual(len(writes), 1)
        url, payload = writes[0]
        self.assertEqual(url, "https://api.github.com/repos/owner/repo/issues")
        self.assertEqual(payload["title"], "iCloud sign-in canary: Apple refused the sign-in step")
        self.assertTrue(payload["body"].startswith(canary.MARKER + "\n"))
        self.assertIn("`PyiCloudServiceUnavailableException`", payload["body"])
        self.assertIn("- [ ]", payload["body"])
        self.assertIn("rate limit", payload["body"])
        self.assertNotIn("synthetic-token", payload["body"])

    def test_only_the_workflows_own_open_issue_suppresses_another(self):
        bot = {"login": "github-actions[bot]"}
        writes, printed = self.report([{"body": canary.MARKER + "\nseen", "user": bot}])
        self.assertEqual(writes, [])
        self.assertIn("already open", printed)
        # The repository is public: anyone can post the marker.
        writes, _ = self.report([{"body": canary.MARKER, "user": {"login": "someone"}},
                                 {"body": canary.MARKER, "user": None},
                                 {"body": canary.MARKER, "user": bot, "pull_request": {}},
                                 {"body": None, "user": bot}])
        self.assertEqual(len(writes), 1)

    def test_dry_run_writes_nothing(self):
        writes, printed = self.report([], DRY_RUN="true")
        self.assertEqual(writes, [])
        self.assertIn("Would open issue", printed)

    def test_only_alarm_verdicts_and_plain_class_names_are_reported(self):
        for env in ({"CANARY_VERDICT": "healthy"}, {"CANARY_VERDICT": "network"},
                    {"CANARY_EXCEPTION": "x`\n@someone"}, {"CANARY_STATUSES": "503 <!--"},
                    {"CANARY_STATUSES": ""}):
            with patch.dict(os.environ, {**self.ENV, **env}), \
                    patch.object(canary.Client, "request") as request, \
                    patch.object(canary.Client, "pages") as pages:
                with self.assertRaises(ValueError, msg=env):
                    canary.main(["--report"])
            request.assert_not_called()
            pages.assert_not_called()


if __name__ == "__main__":
    unittest.main()
