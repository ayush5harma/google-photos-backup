#!/usr/bin/env python3
"""Assertions for scripts/ios-e2e.sh, one scenario at a time.

Reads the fake Google's GET /_state answer and request log, and the app's
own files (accounts.json, the account's state file, history.json,
events.json) from its simulator container. Prints one line per check and
exits non-zero on the first failure. It names no file, address or key in
its output beyond counts and the album title the script chose.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

UPLOAD_PATH = "/data/upload/uploadmedia/interactive"


def load(path: Path) -> object:
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)


def check(condition: bool, text: str) -> None:
    print(f"  {'ok  ' if condition else 'FAIL'} {text}")
    if not condition:
        sys.exit(1)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--scenario", required=True,
                        choices=["first", "second", "background", "third", "albums", "picked"])
    # The simulator's library comes with sample photos of its own (six on
    # iOS 27.0, 2026-11-26), so the script knows only the ones it added.
    parser.add_argument("--at-least", type=int, required=True, help="assets the script added to the simulator library")
    parser.add_argument("--album", required=True)
    parser.add_argument("--server-state", type=Path, required=True)
    parser.add_argument("--server-log", type=Path, required=True)
    parser.add_argument("--support", type=Path, required=True, help="the app's Application Support folder")
    # The "albums" scenario: what the fake and the app's record must hold now.
    parser.add_argument("--library", type=int, help="items in the fake's library")
    parser.add_argument("--in-album", type=int, help="items in the fake's album")
    parser.add_argument("--held", type=int, help="items the record holds for an answer")
    parser.add_argument("--skipped", type=int, help="items the record only knows of")
    args = parser.parse_args()

    server = load(args.server_state)
    library: dict[str, str] = server["library"]
    albums: dict[str, dict] = server["albums"]
    log = [json.loads(line) for line in args.server_log.read_text(encoding="utf-8").splitlines() if line.strip()]
    puts = [entry for entry in log if entry.get("method") == "PUT" and entry.get("status") == 200]

    index = load(args.support / "accounts.json")
    accounts = [account for account in index["accounts"] if not account.get("removed")]
    history = load(args.support / "history.json")
    runs = history["runs"] if isinstance(history, dict) else history
    events = load(args.support / "events.json")
    events = events["events"] if isinstance(events, dict) else events

    print(f"scenario {args.scenario}:")
    check(len(accounts) == 1, f"one account signed in ({len(accounts)})")
    state = load(args.support / accounts[0]["stateFile"])
    uploaded: dict[str, dict] = state.get("uploaded", {})
    keys = {record["mediaKey"] for record in uploaded.values()}

    if args.scenario == "albums":
        named = [(key, album) for key, album in albums.items() if album["name"] == args.album]
        check(len(named) == 1, f"one Google album named {args.album!r} ({len(named)})")
        mirror = next((m for m in state.get("mirrors", {}).values() if m.get("googleAlbumID") == named[0][0]), {})
        check(len(library) == args.library and keys == set(library.values()),
              f"{args.library} items uploaded and recorded ({len(library)}, {len(keys)})")
        check(len(named[0][1]["media_keys"]) == args.in_album, f"the album holds {args.in_album} ({len(named[0][1]['media_keys'])})")
        check(len(mirror.get("addedAssetIDs", [])) == args.in_album, "the record has the same ones as added")
        check(len(mirror.get("heldAssetIDs") or []) == args.held, f"{args.held} held ({len(mirror.get('heldAssetIDs') or [])})")
        check(len(mirror.get("knownAssetIDs") or []) == args.skipped,
              f"{args.skipped} skipped ({len(mirror.get('knownAssetIDs') or [])})")
        check(not mirror.get("approvedAssetIDs"), "nothing approved is still waiting to go in")
        if args.held:
            check(any("Add them or skip them on the Overview" in event["message"] for event in events),
                  "the timeline says where to answer")
        return 0

    if args.scenario == "picked":
        finished = [run for run in runs if run.get("finishedAt")]
        names = [item["name"] for entry in log if isinstance(entry.get("body"), dict)
                 for item in entry["body"].get("items", []) if item.get("key")]
        check(len(library) == 3 and keys == set(library.values()), f"the three picks and nothing else went up ({len(library)})")
        check(len(puts) == 3, f"three uploads ({len(puts)})")
        check("IMG_E2E_PICK.jpg" in names, "the item PhotoKit cannot see went up from the picker's file")
        check(not albums and not state.get("mirrors"), "no album was made or linked")
        check(state.get("selectedAlbumIDs") == ["all-photos"], "the album selection is unchanged")
        check(len(finished) == 1 and finished[0].get("trigger") == "picker" and finished[0].get("uploaded") == 3,
              f"one run, for the chosen photos ({[(run.get('trigger'), run.get('uploaded')) for run in finished]})")
        picked = args.support.parents[2] / "tmp" / "PickedFiles"
        check(not [path for path in picked.rglob("*") if path.is_file()], "no picker file is left behind")
        return 0

    expected = len(uploaded)
    check(expected >= args.at_least, f"the app recorded at least the {args.at_least} added items ({expected})")
    check(len(library) == expected, f"the fake holds as many items as the app recorded ({len(library)})")
    check(keys == set(library.values()), "every recorded key is one the fake issued, and every issued key is recorded")
    check(len(keys) == len(uploaded), "no two assets share a key")

    named = [album for album in albums.values() if album["name"] == args.album]
    check(len(named) == 1, f"one Google album named {args.album!r} ({len(named)})")
    # The photo added for the background scenario is not in the album the
    # first launch made from the library; it goes to All Photos only.
    in_album = expected - 1 if args.scenario in ("background", "third") else expected
    album_keys = set(named[0]["media_keys"])
    check(album_keys <= keys and len(album_keys) == in_album, f"the album holds {in_album} items ({len(album_keys)})")
    mirrored = [mirror for mirror in state.get("mirrors", {}).values() if mirror.get("googleAlbumID") in albums]
    check(len(mirrored) == 1 and len(mirrored[0].get("addedAssetIDs", [])) == in_album,
          "the app's record links the album with every asset added")

    # The simulator's Photos library can report a change while it settles after
    # media is added, and the app then starts a "New in Photos" run that finds
    # nothing to do (CI on iOS 26.2, 2026-12-20: twice, 2 s and 67 s after the
    # first run, never on the two runs that passed). That run is the app doing
    # what it should, so it is not one of the runs a scenario counts.
    def settling(run: dict) -> bool:
        return run.get("trigger") == "libraryChange" and not any(run.get(key) for key in ("uploaded", "existing", "failed"))

    finished = [run for run in runs if run.get("finishedAt") and not settling(run)]
    latest = finished[0]  # RunHistory keeps the newest first.
    check("completed" in (latest.get("outcome") or {}), f"the latest run completed ({latest.get('outcome')})")
    check(any("Photos run finished" in event["message"] for event in events), "events.json has the finished run")

    if args.scenario in ("first", "third"):
        check(len(puts) == expected, f"each asset's bytes went up once ({len(puts)} uploads)")
        check(latest.get("uploaded") == expected, f"the run counted {expected} uploads ({latest.get('uploaded')})")
    if args.scenario == "second":
        check(len(finished) == 2, f"two runs in the history ({len(finished)})")
        check(len(puts) == expected, f"no bytes went up again ({len(puts)} uploads in all)")
        check(latest.get("uploaded", 0) == 0, f"the second run uploaded nothing ({latest.get('uploaded', 0)})")
    if args.scenario == "background":
        check(latest.get("trigger") == "background", f"the latest run was the background task's ({latest.get('trigger')})")
        check(latest.get("uploaded") == 1, f"it uploaded the one new photo ({latest.get('uploaded')})")
        check(len(finished) == 3, f"three runs in the history, no second run at launch ({len(finished)})")
        check(len(puts) == expected, f"only the new photo's bytes went up ({len(puts)} uploads in all)")
        completed = [event for event in events if "background task completed (success: true)" in event["message"]]
        check(len(completed) == 1, "the task completed once, after its run")
    if args.scenario == "third":
        statuses = [entry.get("status") for entry in log]
        check(statuses.count(429) >= 2, f"the fake answered 429 at least twice ({statuses.count(429)})")
        # The fake logs each decoded commit under "body": "batch" and each
        # item's "key". --fail-batch answers every batch without keys, so
        # each item must have been committed alone (commitOne) with a key.
        commits = [entry["body"] for entry in log if isinstance(entry.get("body"), dict) and "items" in entry["body"]]
        refused = [body for body in commits if body.get("batch") and not any(item["key"] for item in body["items"])]
        alone = [body for body in commits if not body.get("batch") and body["items"][0]["key"]]
        check(len(refused) >= 1, f"the fake refused batched commits ({len(refused)})")
        check(len(alone) == expected, f"each item was then committed alone with a key ({len(alone)})")
        held = [event for event in events if "uploads wait" in event["message"] or "slow down" in event["message"]]
        check(len(held) >= 1, "the timeline shows Google's hold")
    return 0


if __name__ == "__main__":
    sys.exit(main())
