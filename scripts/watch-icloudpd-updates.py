#!/usr/bin/env python3
"""Watch icloudpd releases against the pinned commit. Metadata only; no upstream code execution."""

from __future__ import annotations

import argparse
import importlib.util
import os
from pathlib import Path
import re
import sys
from urllib.error import HTTPError

_spec = importlib.util.spec_from_file_location(
    "gpmc_monitor", Path(__file__).resolve().parent / "watch-gpmc-updates.py")
_gpmc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_gpmc)
# The same fixed-host, no-redirect GitHub client and version rules as the gpmc watcher.
Client = _gpmc.MetadataClient

UPSTREAM = "icloud-photos-downloader/icloud_photos_downloader"
PIN_PATTERN = (r"(?m)^icloudpd @ git\+https://github\.com/" + re.escape(UPSTREAM)
               + r"\.git@([0-9a-f]{40})[ \t]*$")
MARKER = re.compile(r"<!-- icloudpd-upstream-version:([0-9.]+(?:post[0-9]+)?) -->")
# "auth" but not "author"; "sign in" and "log in" but not "signing" or "dialog in".
SIGN_IN = re.compile(
    r"(?<![a-z0-9#])(?:auth(?!or(?:s|ed|ing|ship)?\b)|oauth|sign(?:ed|ing|s)?[ -]?ins?(?![a-z])"
    r"|log(?:ged|ging|s)?[ -]?ins?(?![a-z])|2fa|mfa|srp|503(?![0-9])|header)",
    re.IGNORECASE)
# Whose issues acknowledge a version: the repository is public, so anyone else
# could post the marker and hide a release.
ISSUE_AUTHOR = "github-actions[bot]"
TITLE_LINES = 20
TITLE_LENGTH = 100


def read_pin(root: Path) -> str:
    matches = re.findall(PIN_PATTERN, (root / "Bridge/requirements.txt").read_text())
    if len(matches) != 1:
        raise ValueError("Expected exactly one icloudpd commit pin in Bridge/requirements.txt")
    return matches[0]


def plain(text: str) -> str:
    """Upstream text as one short printable line that cannot close a code block or forge a marker."""
    line = (text.splitlines() or [""])[0]
    kept = "".join(c for c in line.replace("\t", " ") if c.isprintable() and c not in "`<>")
    return " ".join(kept.split())[:TITLE_LENGTH]


def sign_in_titles(commits: list[dict]) -> list[str]:
    """Titles about signing in, newest first; merge commits only repeat branch names."""
    titles = (plain(item["commit"]["message"]) for item in reversed(commits))
    return [t for t in titles if not t.startswith("Merge ") and SIGN_IN.search(t)][:TITLE_LINES]


def compare(client, pin: str, tag: str) -> tuple[int, list[dict]]:
    """How many commits the pin is behind the tag, and those commits, oldest first."""
    commits: list[dict] = []
    for page in range(1, 101):
        data = client.request(
            f"https://api.github.com/repos/{UPSTREAM}/compare/{pin}...{tag}?per_page=100&page={page}")
        ahead, total = int(data["ahead_by"]), int(data["total_commits"])
        commits.extend(data["commits"])
        if len(data["commits"]) < 100 or len(commits) >= total:
            return ahead, commits
    raise ValueError("Comparison exceeded 100 pages; refusing an incomplete list")


def issue_body(version: str, tag: str, date: str, pin: str, ahead: int, titles: list[str]) -> str:
    listed = "\n".join(f"- {title}" for title in titles) or "- (none)"
    project = f"https://github.com/{UPSTREAM}"
    return f"""<!-- icloudpd-upstream-version:{version} -->
**icloudpd {version}** was released on {date}. The commit pinned in `Bridge/requirements.txt` (`{pin[:7]}`) is {ahead} commits behind it.

- [Release notes]({project}/releases/tag/{tag})
- [Changes since the pin]({project}/compare/{pin}...{tag})

Commit titles that mention signing in, newest first, at most {TITLE_LINES} (upstream text):

```text
{listed}
```

The pin does not have to follow every release: it also carries the download and clean-up code, which needs a real iCloud library to test.

- [ ] Look for a change in how Apple is signed in to, and whether `Bridge/icloud_bridge.py` needs it (or no longer needs its own patch).
- [ ] If bumping the pin, review the download and delete paths too, and run the bridge tests and desktop packaging checks.
- [ ] Check that the `iCloud sign-in canary` run on the pull request is healthy.

This watcher read GitHub metadata only and did not install or execute anything. Closing this issue acknowledges this version and prevents future duplicates, even if the update is deferred.
"""


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true", help="Inspect metadata without creating issues")
    args = parser.parse_args(argv)
    dry_run = args.dry_run or os.environ.get("DRY_RUN", "false").lower() == "true"
    repository = os.environ.get("GITHUB_REPOSITORY", "ayush5harma/google-photos-backup")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise ValueError("Invalid repository name")
    token = os.environ.get("GITHUB_TOKEN")
    if not dry_run and not token:
        raise ValueError("GITHUB_TOKEN is required to create issues; use --dry-run to inspect metadata")
    pin = read_pin(Path(__file__).resolve().parents[1])
    client = Client(token)
    release = client.request(f"https://api.github.com/repos/{UPSTREAM}/releases/latest")
    tag = release.get("tag_name", "")
    if release.get("draft") or release.get("prerelease") or _gpmc.stable_version(tag) is None:
        raise ValueError("The latest upstream release is not a stable three-part version")
    version = _gpmc.canonical_version(tag)
    issues = client.pages(f"/repos/{repository}/issues?state=all")
    if any(version in MARKER.findall(issue.get("body") or "") for issue in issues
           if "pull_request" not in issue and (issue.get("user") or {}).get("login") == ISSUE_AUTHOR):
        print(f"icloudpd {version} already has an issue.")
        return 0
    ahead, commits = compare(client, pin, tag)
    if ahead <= 0:
        print(f"The pin holds icloudpd {version}; nothing to report.")
        return 0
    date = str(release.get("published_at", ""))[:10]
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", date):
        date = "an unknown date"
    title = f"Review upstream icloudpd {version}"
    body = issue_body(version, tag, date, pin, ahead, sign_in_titles(commits))
    if dry_run:
        print(f"Would open issue: {title}\n\n{body}")
    else:
        issue = client.request(f"https://api.github.com/repos/{repository}/issues",
                               {"title": title, "body": body})
        print(f"Opened issue #{int(issue['number'])} for icloudpd {version}.")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except HTTPError as error:
        print(f"Metadata API failed with HTTP {error.code}; no response body or token logged.", file=sys.stderr)
        sys.exit(1)
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"Update monitor failed: {error}", file=sys.stderr)
        sys.exit(1)
