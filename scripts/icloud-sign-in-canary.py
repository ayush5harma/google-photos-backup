#!/usr/bin/env python3
"""Ask Apple to sign in a made-up account, to see that the sign-in step is still accepted.

2026-12-22: Apple began answering the first sign-in step with 503 around 11
December and nothing here noticed for 11 days, because saved sessions kept
working. An unknown account that gets past that step and is then turned down
shows that the requests the apps send are still accepted. No real account is
ever used, and the keychain is never touched.

Default mode signs in and prints one line. --report opens the alarm issue from
CANARY_VERDICT, CANARY_EXCEPTION and CANARY_STATUS, so the job that may write
issues never runs the third-party sign-in library.
"""

from __future__ import annotations

import argparse
import contextlib
import datetime
import importlib.util
import logging
import os
from pathlib import Path
import re
import sys
import tempfile
import time
from typing import Callable, Iterator
from urllib.error import HTTPError
from urllib.parse import urlsplit
import warnings

SCRIPTS = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("gpmc_monitor", SCRIPTS / "watch-gpmc-updates.py")
_gpmc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_gpmc)
# The same fixed-host, no-redirect GitHub client the gpmc watcher uses.
Client = _gpmc.MetadataClient

ACCOUNT = "canary-no-such-account@example.com"
PASSWORD = "not-a-real-password"
EXIT = {"healthy": 0, "refused": 10, "network": 11, "unexpected": 12}
NETWORK_ERRORS = {"PyiCloudConnectionErrorException", "ConnectionError", "Timeout",
                  "ConnectTimeout", "ReadTimeout", "TimeoutError"}
ATTEMPTS = 3
PAUSE_SECONDS = 20
MARKER = "<!-- icloud-sign-in-canary -->"
TITLES = {
    "refused": "iCloud sign-in canary: Apple refused the sign-in step",
    "unexpected": "iCloud sign-in canary: the sign-in step failed in an unexpected way",
}


def classify(error: BaseException | None, init_status: int | None = None) -> str:
    """The verdict for what make_service raised and how signin/init answered.

    A failed login alone does not mean the first step was accepted: the
    provider also raises it for a refusal at signin/init and wraps a 500 from
    the second step in it. So healthy needs a 200 from signin/init as well.
    """
    if error is None:
        return "unexpected"
    names = {cls.__name__ for cls in type(error).__mro__}
    if names & NETWORK_ERRORS:
        return "network"
    codes = [init_status, getattr(error, "code", None), getattr(error.__cause__, "code", None)]
    if "PyiCloudServiceUnavailableException" in names or any(
            str(code).isdigit() and 500 <= int(code) <= 599 for code in codes):
        return "refused"
    if "PyiCloudFailedLoginException" in names and init_status == 200:
        return "healthy"
    return "unexpected"


@contextlib.contextmanager
def observe_init(statuses: list[int]) -> Iterator[None]:
    """Record the HTTP status of signin/init; the exception does not carry it."""
    import requests

    original = requests.Session.send

    def send(session, request, **kwargs):
        response = original(session, request, **kwargs)
        if urlsplit(request.url).path.endswith("/signin/init"):
            statuses.append(response.status_code)
        return response

    requests.Session.send = send
    try:
        yield
    finally:
        requests.Session.send = original


def attempt_sign_in(cookie_dir: Path) -> tuple[BaseException | None, int | None]:
    statuses: list[int] = []
    try:
        sys.path.insert(0, str(SCRIPTS.parent / "Bridge"))
        import icloud_bridge

        with observe_init(statuses):
            icloud_bridge.make_service(ACCOUNT, PASSWORD, cookie_dir)
    except Exception as error:
        return error, statuses[-1] if statuses else None
    return None, statuses[-1] if statuses else None


def settle(once: Callable[[Path], tuple[BaseException | None, int | None]],
           pause: Callable[[float], None] = time.sleep) -> tuple[str, str, list[int | None]]:
    """Sign in until healthy, or give the last of a few attempts.

    Also returns signin/init's status for every attempt made, so a log shows
    how often Apple turns one down.

    2026-12-22: signin/init answered one made-up sign-in with 400 and the next
    with 200 (upstream icloudpd #1499 describes Apple doing this), so one bad
    answer of any kind is not an alarm. The attempts share a directory, as a
    user's second try does.
    """
    statuses: list[int | None] = []
    with tempfile.TemporaryDirectory() as folder:
        for attempt in range(ATTEMPTS):
            if attempt:
                pause(PAUSE_SECONDS)
            error, status = once(Path(folder))
            statuses.append(status)
            verdict = classify(error, status)
            if verdict == "healthy":
                break
    return verdict, type(error).__name__ if error is not None else "NoException", statuses


def issue_body(verdict: str, exception: str, status: str, today: str) -> str:
    return f"""{MARKER}
The daily canary signs in a made-up account. On {today} (UTC) it did not get the ordinary "no such account" answer:

- Verdict: `{verdict}`
- Exception class: `{exception}`
- HTTP status of `signin/init`: `{status}`

New iCloud sign-ins in the released Mac and Windows apps are probably failing. Saved sessions may well keep working, so users who are already signed in would not notice.

- [ ] Look at upstream [issues](https://github.com/icloud-photos-downloader/icloud_photos_downloader/issues?q=sort%3Aupdated-desc) and [releases](https://github.com/icloud-photos-downloader/icloud_photos_downloader/releases) for a sign-in fix.
- [ ] Bump the `icloudpd` pin in `Bridge/requirements.txt`, or patch `Bridge/icloud_bridge.py`.
- [ ] Open a pull request and check that the `iCloud sign-in canary` run on it is healthy.
- [ ] Release the apps.

See `docs/dependency-updates.md`. No further issue is opened while this one is open; close it once sign-in works again.
"""


def report(dry_run: bool) -> int:
    verdict = os.environ.get("CANARY_VERDICT", "")
    exception = os.environ.get("CANARY_EXCEPTION", "")
    status = os.environ.get("CANARY_STATUS", "")
    if verdict not in TITLES:
        raise ValueError("Only a refused or unexpected verdict opens an issue")
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]{0,80}", exception):
        raise ValueError("Expected a plain exception class name")
    if not re.fullmatch(r"[0-9]{3}|none", status):
        raise ValueError("Expected an HTTP status or none")
    repository = os.environ.get("GITHUB_REPOSITORY", "ayush5harma/google-photos-backup")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise ValueError("Invalid repository name")
    token = os.environ.get("GITHUB_TOKEN")
    if not dry_run and not token:
        raise ValueError("GITHUB_TOKEN is required to create issues; use --dry-run to inspect")
    client = Client(token)
    issues = client.pages(f"/repos/{repository}/issues?state=open")
    if any("pull_request" not in issue and MARKER in (issue.get("body") or "") for issue in issues):
        print("A canary issue is already open.")
    elif dry_run:
        print(f"Would open issue: {TITLES[verdict]}")
    else:
        today = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
        issue = client.request(
            f"https://api.github.com/repos/{repository}/issues",
            {"title": TITLES[verdict], "body": issue_body(verdict, exception, status, today)},
        )
        print(f"Opened issue #{int(issue['number'])}.")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--site-packages", help="Directory holding the pinned sign-in library")
    parser.add_argument("--report", action="store_true", help="Open the alarm issue for a verdict")
    parser.add_argument("--dry-run", action="store_true", help="With --report, write nothing")
    args = parser.parse_args(argv)
    if args.report:
        return report(args.dry_run or os.environ.get("DRY_RUN", "false").lower() == "true")
    if args.site_packages:
        sys.path.insert(0, str(Path(args.site_packages).resolve()))
    # The provider logs request and error text; only class names may be printed.
    logging.disable(logging.CRITICAL)
    warnings.simplefilter("ignore")
    try:
        verdict, exception, statuses = settle(attempt_sign_in)
    finally:
        logging.disable(logging.NOTSET)
    print(f"{verdict}: {exception} (signin/init {', '.join(str(s or 'none') for s in statuses)})")
    outputs = os.environ.get("GITHUB_OUTPUT")
    if outputs:
        with open(outputs, "a", encoding="utf-8") as handle:
            handle.write(f"verdict={verdict}\nexception={exception}\nstatus={statuses[-1] or 'none'}\n")
    return EXIT[verdict]


if __name__ == "__main__":
    try:
        sys.exit(main())
    except HTTPError as error:
        print(f"GitHub API failed with HTTP {error.code}; no response body or token logged.", file=sys.stderr)
        sys.exit(1)
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"Canary failed: {type(error).__name__}", file=sys.stderr)
        sys.exit(1)
