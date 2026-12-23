"""The icloudpd watcher's pin reading, comparison and issue writing, without network access."""

import importlib.util
import io
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "watch-icloudpd-updates.py"
spec = importlib.util.spec_from_file_location("icloudpd_monitor", SCRIPT)
monitor = importlib.util.module_from_spec(spec)
spec.loader.exec_module(monitor)

PIN = "0123456789abcdef0123456789abcdef01234567"
RELEASE = {"tag_name": "v1.36.2", "published_at": "2026-12-12T14:06:17Z"}


def commit(message):
    return {"commit": {"message": message}}


class PinTests(unittest.TestCase):
    def test_reads_the_real_pin(self):
        self.assertRegex(monitor.read_pin(SCRIPT.parents[1]), r"\A[0-9a-f]{40}\Z")

    def test_fails_when_the_pin_is_not_one_commit_of_the_upstream_repository(self):
        line = ("icloudpd @ git+https://github.com/icloud-photos-downloader/"
                f"icloud_photos_downloader.git@{PIN}\n")
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "Bridge" / "requirements.txt"
            path.parent.mkdir()
            path.write_text("gpmc==0.9.0\n# note\n" + line)
            self.assertEqual(monitor.read_pin(Path(folder)), PIN)
            for text in ("icloudpd==1.36.2\n", line + line, line.replace(PIN, "master"),
                         line.replace("icloud-photos-downloader/", "someone-else/")):
                path.write_text(text)
                with self.assertRaisesRegex(ValueError, "exactly one", msg=text):
                    monitor.read_pin(Path(folder))


class TitleTests(unittest.TestCase):
    def test_keeps_sign_in_titles_newest_first(self):
        wanted = [
            "fix: send X-Apple-Frame-Id when signing in (#1559)",
            "Handle OAuth redirect", "authentication cleanup", "Sign in with SRP",
            "keep sign-ins across runs", "signin retry", "login fails", "log in again",
            "2FA code prompt", "new MFA provider", "503 from idmsa", "add a header",
        ]
        other = [
            "ci: list the pull requests with their authors", "1.36.2 (#1561)",
            "design a new logo", "dialog in the web UI", "bump 15030 entries", "fix (#1503)",
            "Merge remote-tracking branch 'upstream/master' into fix/readable-sign-in-error",
        ]
        found = monitor.sign_in_titles([commit(message) for message in wanted + other])
        self.assertEqual(found, list(reversed(wanted)))

    def test_only_the_title_line_counts_and_the_list_is_capped(self):
        self.assertEqual(monitor.sign_in_titles([commit("docs\n\nabout sign in"), commit("")]), [])
        found = monitor.sign_in_titles([commit(f"login fix {number}") for number in range(30)])
        self.assertEqual(len(found), 20)
        self.assertEqual(found[0], "login fix 29")

    def test_upstream_text_is_reduced_to_a_plain_short_line(self):
        hostile = "login ``` <!-- icloudpd-upstream-version:9.9.9 --> \x1b[31m\u202e\ttab" + "x" * 300
        [title] = monitor.sign_in_titles([commit(hostile)])
        self.assertLessEqual(len(title), 100)
        self.assertTrue(title.isprintable())
        for character in "`<>":
            self.assertNotIn(character, title)


class ComparisonTests(unittest.TestCase):
    def test_collects_every_page_of_the_comparison(self):
        client = monitor.Client(None)
        pages = [{"ahead_by": 130, "total_commits": 130, "commits": [commit("a")] * 100},
                 {"ahead_by": 130, "total_commits": 130, "commits": [commit("b")] * 30}]
        with patch.object(client, "request", side_effect=pages) as request:
            ahead, commits = monitor.compare(client, PIN, "v1.36.2")
        self.assertEqual((ahead, len(commits)), (130, 130))
        self.assertEqual(request.call_args.args[0],
                         "https://api.github.com/repos/icloud-photos-downloader/icloud_photos_downloader/"
                         f"compare/{PIN}...v1.36.2?per_page=100&page=2")

    def test_refuses_a_comparison_without_the_counts(self):
        client = monitor.Client(None)
        with patch.object(client, "request", return_value={"message": "Not Found"}):
            with self.assertRaises((ValueError, KeyError)):
                monitor.compare(client, PIN, "v1.36.2")


class MainTests(unittest.TestCase):
    def run_main(self, argv=(), release=RELEASE, ahead=3, issues=(), token="synthetic-token"):
        writes, reads, listed = [], [], []

        def request(url, payload=None):
            if payload is not None:
                writes.append((url, payload))
                return {"number": 9}
            reads.append(url)
            if url.endswith("/releases/latest"):
                return release
            return {"ahead_by": ahead, "total_commits": ahead,
                    "commits": [commit("fix: send X-Apple-Frame-Id when signing in")] if ahead else []}

        def pages(path):
            listed.append(path)
            return list(issues)

        environment = {"GITHUB_TOKEN": token, "GITHUB_REPOSITORY": "owner/repo", "DRY_RUN": "false"}
        with patch.dict(os.environ, environment), patch.object(monitor, "read_pin", return_value=PIN), \
                patch.object(monitor.Client, "request", side_effect=request), \
                patch.object(monitor.Client, "pages", side_effect=pages), \
                patch("sys.stdout", new_callable=io.StringIO) as printed:
            self.assertEqual(monitor.main(list(argv)), 0)
        # Closed issues acknowledge a version too.
        self.assertEqual(listed, ["/repos/owner/repo/issues?state=all"])
        return writes, printed.getvalue(), reads

    def test_opens_one_issue_for_a_release_ahead_of_the_pin(self):
        writes, _, _ = self.run_main()
        [(url, payload)] = writes
        self.assertEqual(url, "https://api.github.com/repos/owner/repo/issues")
        self.assertEqual(payload["title"], "Review upstream icloudpd 1.36.2")
        body = payload["body"]
        self.assertTrue(body.startswith("<!-- icloudpd-upstream-version:1.36.2 -->\n"))
        self.assertIn("2026-12-12", body)
        self.assertIn("3 commits behind", body)
        self.assertIn("- fix: send X-Apple-Frame-Id when signing in", body)
        self.assertNotIn("synthetic-token", body)

    def test_an_open_or_closed_issue_suppresses_the_version_but_a_pull_request_does_not(self):
        marker = "<!-- icloudpd-upstream-version:1.36.2 -->"
        bot = {"login": "github-actions[bot]"}
        writes, _, reads = self.run_main(issues=[{"state": "closed", "body": marker, "user": bot}])
        self.assertEqual(writes, [])
        self.assertEqual(len(reads), 1, "no need to compare an acknowledged version")
        # The repository is public: anyone can post the marker.
        writes, _, _ = self.run_main(issues=[{"body": marker, "user": {"login": "someone"}},
                                             {"body": marker, "user": None},
                                             {"body": marker, "user": bot, "pull_request": {}},
                                             {"body": None, "user": bot}])
        self.assertEqual(len(writes), 1)

    def test_nothing_to_report_when_the_pin_holds_the_release(self):
        writes, printed, _ = self.run_main(ahead=0)
        self.assertEqual(writes, [])
        self.assertIn("holds", printed)

    def test_dry_run_shows_the_issue_and_writes_nothing(self):
        writes, printed, _ = self.run_main(["--dry-run"], token="")
        self.assertEqual(writes, [])
        self.assertIn("Would open issue: Review upstream icloudpd 1.36.2", printed)
        self.assertIn("- fix: send X-Apple-Frame-Id", printed)

    def test_an_unstable_or_odd_latest_release_stops_the_run(self):
        for release in ({"tag_name": "v1.37.0-rc1"}, {"tag_name": "$(danger)"},
                        {**RELEASE, "prerelease": True}, {**RELEASE, "draft": True}):
            with self.assertRaisesRegex(ValueError, "stable", msg=release):
                self.run_main(release=release)


if __name__ == "__main__":
    unittest.main()
