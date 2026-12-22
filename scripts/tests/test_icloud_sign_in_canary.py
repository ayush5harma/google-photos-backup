"""The sign-in canary's verdicts, retries and issue writing, without network access."""

import importlib.util
import io
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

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

    def test_anything_else_and_a_successful_sign_in_are_unexpected(self):
        self.assertEqual(canary.classify(KeyError("salt"), 400), "unexpected")
        self.assertEqual(canary.classify(ModuleNotFoundError("pyicloud_ipd"), None), "unexpected")
        self.assertEqual(canary.classify(None, 200), "unexpected")

    def test_exit_codes_are_distinct(self):
        self.assertEqual(canary.EXIT["healthy"], 0)
        self.assertEqual(len(set(canary.EXIT.values())), 4)
        # 1 and 2 are a crash and a usage error, never a verdict.
        self.assertFalse({1, 2} & set(canary.EXIT.values()))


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

    def test_healthy_settles_at_once(self):
        result, tries, pauses = self.run_with((failed_login("401"), 200))
        self.assertEqual(result, ("healthy", "PyiCloudFailedLoginException", [200]))
        self.assertEqual((tries, pauses), (1, []))

    def test_a_single_refusal_of_the_first_step_does_not_alarm(self):
        # Measured 22 December 2026: signin/init answered 400, then 200.
        result, tries, pauses = self.run_with((KeyError("salt"), 400), (failed_login("401"), 200))
        self.assertEqual((result[0], result[2]), ("healthy", [400, 200]))
        self.assertEqual((tries, len(pauses)), (2, 1))

    def test_a_lasting_failure_settles_after_three_tries(self):
        result, tries, pauses = self.run_with(*[(PyiCloudConnectionErrorException(), None)] * 3)
        self.assertEqual((result[0], result[2]), ("network", [None, None, None]))
        self.assertEqual((tries, len(pauses)), (3, 2))

    def test_one_line_gives_the_class_name_and_each_attempts_status(self):
        with tempfile.TemporaryDirectory() as folder:
            output = Path(folder) / "outputs"
            with patch.object(canary, "settle", return_value=("healthy", "PyiCloudFailedLoginException", [400, None, 200])), \
                    patch.dict(os.environ, {"GITHUB_OUTPUT": str(output)}), \
                    patch("sys.stdout", new_callable=io.StringIO) as printed:
                self.assertEqual(canary.main([]), 0)
            self.assertEqual(printed.getvalue(),
                             "healthy: PyiCloudFailedLoginException (signin/init 400, none, 200)\n")
            self.assertEqual(output.read_text(),
                             "verdict=healthy\nexception=PyiCloudFailedLoginException\nstatus=200\n")

    def test_each_verdict_returns_its_exit_code(self):
        for verdict, code in canary.EXIT.items():
            with patch.object(canary, "settle", return_value=(verdict, "KeyError", [None])), \
                    patch.dict(os.environ, {"GITHUB_OUTPUT": ""}), \
                    patch("sys.stdout", new_callable=io.StringIO):
                self.assertEqual(canary.main([]), code)

    def test_the_account_is_made_up(self):
        self.assertTrue(canary.ACCOUNT.endswith("@example.com"))


class ReportTests(unittest.TestCase):
    ENV = {"GITHUB_TOKEN": "synthetic-token", "GITHUB_REPOSITORY": "owner/repo", "DRY_RUN": "false",
           "CANARY_VERDICT": "refused", "CANARY_EXCEPTION": "PyiCloudServiceUnavailableException",
           "CANARY_STATUS": "503"}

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
        self.assertNotIn("synthetic-token", payload["body"])

    def test_an_open_canary_issue_suppresses_another_but_a_pull_request_does_not(self):
        writes, printed = self.report([{"body": canary.MARKER + "\nseen"}])
        self.assertEqual(writes, [])
        self.assertIn("already open", printed)
        writes, _ = self.report([{"body": canary.MARKER, "pull_request": {}}, {"body": None}])
        self.assertEqual(len(writes), 1)

    def test_dry_run_writes_nothing(self):
        writes, printed = self.report([], DRY_RUN="true")
        self.assertEqual(writes, [])
        self.assertIn("Would open issue", printed)

    def test_only_alarm_verdicts_and_plain_class_names_are_reported(self):
        for env in ({"CANARY_VERDICT": "healthy"}, {"CANARY_VERDICT": "network"},
                    {"CANARY_EXCEPTION": "x`\n@someone"}, {"CANARY_STATUS": "503 <!--"}):
            with patch.dict(os.environ, {**self.ENV, **env}), \
                    patch.object(canary.Client, "request") as request, \
                    patch.object(canary.Client, "pages") as pages:
                with self.assertRaises(ValueError, msg=env):
                    canary.main(["--report"])
            request.assert_not_called()
            pages.assert_not_called()


if __name__ == "__main__":
    unittest.main()
