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
import hashlib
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


def check_replicate(folder: Path, system_log: str) -> None:
    """The engine inside the app: what its debug hook saw, the plan the engine
    wrote, and that no file name or album title left the app's own files."""
    result = load(folder / "result.json")
    check("error" not in result, f"the hook ran to the end ({result.get('error')})")
    version = result["version"]
    check(version["code"] == 0 and version["events"] == ["version"], f"version answered ({version['code']}, {version['events']})")
    check(version.get("protocol") == 1 and version.get("gpmc") == "0.9.0" and str(version.get("python")).startswith("3.13."),
          f"CPython {version.get('python')} with gpmc {version.get('gpmc')}, protocol {version.get('protocol')}")
    planned = result["plan"]
    check(planned["code"] == 0 and planned["events"] == ["plan", "done"], f"a plan was made ({planned['code']}, {planned['events']})")
    summary = load(folder / "plan.json")["summary"]
    expected = {"copy": 2, "albums_create": 1, "album_adds": 1, "archive": 1, "favourite": 1, "trash": 0}
    check({name: summary.get(name) for name in expected} == expected,
          f"the plan copies both photos with their album, archive state and favourite ({summary})")
    stopped = result["stop"]
    check(stopped["code"] == 5 and stopped["events"] == ["plan", "stopped"],
          f"a stop while the engine was reading ended the request ({stopped['code']}, {stopped['events']})")
    log = (folder / "replicate.log").read_text(encoding="utf-8")
    check(all(f" {command}\n" in log for command in ("version", "replicate-plan")), "the engine's log marks each request")
    check("E2E replicate finished" in system_log, "the system log that was read has the app's own line")
    private = [name for name in ("private-holiday", "Private Trip Title") if name in system_log]
    check(not private, f"no file name or album title is in the system log ({private})")


def check_archive(chats: set, photos: set, there: set, library: dict, archived: list, log: list, on: bool) -> None:
    """Archive requests: only for chat items that are no Photos item and were
    not in Google before, only after that item's album add, and each item once
    across all the runs."""
    calls = [(index, entry) for index, entry in enumerate(log) if "actions" in entry.get("body", {})]
    if not on:
        check(not calls and not archived, f"with the switch off nothing is archived ({len(calls)} requests)")
        return
    check(all(entry["status"] == 200 and set(entry["body"]["actions"]) == {1} for _, entry in calls),
          f"every archive request was accepted and archives ({len(calls)})")
    sent = [sha1 for _, entry in calls for sha1 in entry["body"]["sha1"]]
    check(set(sent) == chats and set(archived) == chats, f"the {len(chats)} chat items are archived ({len(set(sent))})")
    check(not photos & set(sent), "the photo that is in the Photos library too is not")
    check(not there & set(sent), "nor is the one Google already had")
    check(len(sent) == len(set(sent)), f"none was asked for a second time ({len(sent)} keys, {len(set(sent))} items)")
    filed: set = set()
    early = []
    for entry in log:
        body = entry.get("body", {})
        if "actions" in body:
            early += [sha1 for sha1 in body["sha1"] if library[sha1] not in filed]
        elif "album" in body and entry.get("status") == 200:
            filed.update(body.get("keys", []))
    check(not early, f"each was in its album before the request ({len(early)} too early)")


def check_overlap(support: Path, state: dict, albums: dict, library: dict, puts: list, log: list, album: str,
                  system_log: str) -> None:
    """A batch's uploads begin before the one before is committed (by the
    order in the fake's log, which held that commit), with one album, one
    upload an item, nothing left staged and timing lines of numbers only."""
    commits = [index for index, entry in enumerate(log) if "items" in (entry.get("body") or {})]
    starts = [(index, entry["body"]["sha1"]) for index, entry in enumerate(log)
              if entry.get("method") == "POST" and entry.get("path") == UPLOAD_PATH]
    check(len(commits) > 1, f"the run had more than one batch ({len(commits)} commits)")
    inside = {item["sha1"] for item in log[commits[0]]["body"]["items"]}
    early = [sha1 for index, sha1 in starts if index < commits[0] and sha1 not in inside]
    check(bool(early), f"the next batch began before the first was committed ({len(early)} uploads of {len(inside)} held)")
    check(len(puts) == len(library), f"each item's bytes went up once ({len(puts)} uploads, {len(library)} items)")
    keys = {record["mediaKey"] for record in state.get("uploaded", {}).values()}
    check(keys == set(library.values()), f"each is recorded with its key ({len(keys)})")
    named = [entry for entry in albums.values() if entry["name"] == album]
    check(len(named) == 1 and len(albums) == 1, f"one Google album, made once ({len(albums)})")
    mirror = next(iter(state.get("mirrors", {}).values()), {})
    check(len(named[0]["media_keys"]) == len(mirror.get("addedAssetIDs", [])) > 20,
          f"it holds what the record says, from more than one batch ({len(named[0]['media_keys'])})")
    staging = support.parent.parent / "Caches" / support.name / "Staging"
    left = [path for path in staging.rglob("*") if path.is_file()] if staging.exists() else []
    check(not left, f"no staged file is left ({len(left)})")
    lines = [line.split("timing ", 1)[1].split() for line in system_log.splitlines() if "timing " in line]
    check(any(fields[0] == "batch" for fields in lines) and any(fields[0] == "run" for fields in lines),
          f"the system log has timing lines for batches and the run ({len(lines)})")
    odd = [field for fields in lines for field in fields[1:] if not field.partition("=")[2].isdigit()]
    check(not odd, f"they hold whole numbers only ({odd[:3]})")


def check_whatsapp(folder: Path, albums: dict, library: dict, puts: list, state: dict, hashes: list,
                   private_text: str, archived: list, log: list, archive_on: bool) -> None:
    """One Google album per chat that is on, holding exactly that chat's files
    by their bytes; nothing of a chat that is off or hidden; no chat name,
    number or file name in the app's records or the system log."""
    manifest = load(folder / "manifest.json")
    data = folder / "group.net.whatsapp.WhatsApp.shared" / "Message"

    def digest(path: str, kind: str) -> str:
        return hashlib.new(kind, (data / path).read_bytes()).hexdigest()

    wanted = manifest["albums"]
    check(len(albums) == len(wanted), f"one album per chat that is on and no other ({len(albums)})")
    for name, paths in wanted.items():
        matched = [album for album in albums.values() if album["name"] == name]
        check(len(matched) == 1, f"one Google album named {name!r} ({len(matched)})")
        expected = {library.get(digest(path, "sha1")) for path in paths}
        check(None not in expected and set(matched[0]["media_keys"]) == expected,
              f"it holds that chat's {len(expected)} files ({len(matched[0]['media_keys'])})")
    check(not [path for path in manifest["absent"] if digest(path, "sha1") in library],
          "nothing of a chat that is off or hidden went up")
    there = {digest(path, "sha1") for path in manifest["existing"]}
    check(not there & {entry["body"]["sha1"] for entry in puts}, "what Google already had was not sent again")
    sent_items = len(library) - len(there)
    check(len(puts) == sent_items, f"each other item's bytes went up once ({len(puts)} uploads, {sent_items} items)")
    # In the order the fake took them: False for a Photos item, True for a chat's.
    photos = {digest(path, "sha1") for path in manifest["photos"]}
    chats = {digest(path, "sha1") for paths in wanted.values() for path in paths} - photos - there
    check(photos <= set(library), "the Photos library's file went up as a Photos item")
    check_archive(chats, photos, there, library, archived, log, archive_on)
    order = [entry["body"]["sha1"] in chats for entry in puts]
    check(order.count(False) > 0 and order == sorted(order),
          f"all {order.count(False)} Photos uploads went before the {order.count(True)} from chats")
    ids = {"whatsapp:" + digest(path, "sha256") for paths in wanted.values() for path in paths}
    records = state.get("uploaded", {})
    check(ids <= set(records), f"the record has all {len(ids)} chat items")
    marked = {key for key, record in records.items() if record.get("archived")}
    own = {"whatsapp:" + digest(path, "sha256") for paths in wanted.values() for path in paths
           if digest(path, "sha1") not in photos | there}
    check(marked == (own if archive_on else set()), f"the record says which were archived ({len(marked)})")
    linked = [key for key in state.get("mirrors", {}) if key.startswith("whatsapp-chat:")]
    check(len(linked) == len(wanted), f"the record remembers each chat's album ({len(linked)})")
    # The file is a list of stamp, hash, stamp, hash.
    opened = len({path for paths in wanted.values() for path in paths})
    check(len(hashes) == 2 * opened,
          f"only the {opened} files of chats that are on were hashed ({len(hashes) // 2})")
    leaked = [word for word in manifest["private"] if word in private_text]
    check(not leaked, f"no chat name, number or file name in the records or the system log ({leaked})")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--scenario", required=True,
                        choices=["first", "second", "background", "third", "albums", "picked", "refresh", "held",
                                 "shortcut", "replicate", "whatsapp", "whatsapp-locked", "overlap"])
    # The simulator's library comes with sample photos of its own (six on
    # iOS 27.0, 2026-11-26), so the script knows only the ones it added.
    parser.add_argument("--at-least", type=int, help="assets the script added to the simulator library")
    parser.add_argument("--album")
    parser.add_argument("--server-state", type=Path)
    parser.add_argument("--server-log", type=Path)
    parser.add_argument("--support", type=Path, required=True, help="the app's Application Support folder")
    # The "albums" scenario: what the fake and the app's record must hold now.
    parser.add_argument("--library", type=int, help="items in the fake's library")
    parser.add_argument("--in-album", type=int, help="items in the fake's album")
    parser.add_argument("--held", type=int, help="items the record holds for an answer")
    parser.add_argument("--skipped", type=int, help="items the record only knows of")
    parser.add_argument("--system-log", type=Path,
                        help="the replicate, whatsapp and overlap scenarios: the simulator's log of the app")
    parser.add_argument("--whatsapp", type=Path, help="the whatsapp scenarios: the made-up folder's parent")
    parser.add_argument("--archive", choices=["on", "off"], default="on", help="the whatsapp scenarios: the archive switch")
    # The "refresh", "held" and "shortcut" scenarios.
    parser.add_argument("--uploads", type=int, help="successful uploads the fake has seen in all")
    parser.add_argument("--runs", type=int, help="finished runs in the history")
    args = parser.parse_args()
    if args.scenario == "replicate":
        if not args.system_log:
            parser.error("--system-log is needed")
        print("scenario replicate:")
        check_replicate(args.support / "e2e-replicate", args.system_log.read_text(encoding="utf-8", errors="replace"))
        return 0
    if None in (args.at_least, args.album, args.server_state, args.server_log):
        parser.error("--at-least, --album, --server-state and --server-log are needed")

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

    # The simulator's Photos library can report a change while it settles after
    # media is added, and the app then starts a "New in Photos" run that finds
    # nothing to do (CI on iOS 26.2, 2026-12-20: twice, 2 s and 67 s after the
    # first run, never on the two runs that passed). That run is the app doing
    # what it should, so it is not one of the runs a scenario counts.
    def settling(run: dict) -> bool:
        return run.get("trigger") == "libraryChange" and not any(run.get(key) for key in ("uploaded", "existing", "failed"))

    print(f"scenario {args.scenario}:")
    check(len(accounts) == 1, f"one account signed in ({len(accounts)})")
    state = load(args.support / accounts[0]["stateFile"])
    uploaded: dict[str, dict] = state.get("uploaded", {})
    keys = {record["mediaKey"] for record in uploaded.values()}

    if args.scenario == "overlap":
        if not args.system_log:
            parser.error("--system-log is needed")
        check_overlap(args.support, state, albums, library, puts, log, args.album,
                      args.system_log.read_text(encoding="utf-8", errors="replace"))
        return 0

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

    if args.scenario in ("whatsapp", "whatsapp-locked"):
        if not args.whatsapp or not args.system_log:
            parser.error("--whatsapp and --system-log are needed")
        names = ("events.json", "history.json", "whatsapp.json", "whatsapp-hashes.json", accounts[0]["stateFile"])
        records = [args.support / name for name in names]
        private_text = "".join(path.read_text(encoding="utf-8") for path in records)
        system_log = args.system_log.read_text(encoding="utf-8", errors="replace")
        # Without this the leak check below would pass on a log with nothing in it.
        check("WhatsApp folder" in system_log, "the system log that was read has the app's own line")
        private_text += system_log
        check_whatsapp(args.whatsapp, albums, library, puts, state, load(args.support / "whatsapp-hashes.json"), private_text,
                       server.get("archived", []), log, args.archive == "on")
        latest = [run for run in runs if run.get("finishedAt") and not settling(run)][0]
        check("completed" in (latest.get("outcome") or {}), f"the latest run completed ({latest.get('outcome')})")
        left = [event for event in events if "WhatsApp was left for later" in event["message"]]
        if args.scenario == "whatsapp-locked":
            check(len(left) == 1, f"the timeline says once that WhatsApp was left for later ({len(left)})")
        else:
            check(not left, "WhatsApp was read")
        return 0

    if args.scenario in ("refresh", "held", "shortcut"):
        finished = [run for run in runs if run.get("finishedAt") and not settling(run)]
        check(len(puts) == args.uploads, f"{args.uploads} uploads in all ({len(puts)})")
        check(len(library) == args.uploads and keys == set(library.values()), f"each is recorded with its key ({len(library)})")
        check(len(finished) == args.runs, f"{args.runs} runs in the history ({[run.get('trigger') for run in finished]})")
        latest = finished[0]
        if args.scenario == "refresh":
            check(latest.get("trigger") == "background" and latest.get("uploaded") == 1,
                  f"the app refresh task's own run sent the new photo ({latest.get('trigger')}, {latest.get('uploaded')})")
        if args.scenario == "held":
            asked = [event["message"] for event in events if "E2E: next background request in" in event["message"]]
            minutes = [int(message.split(" in ")[1].split()[0]) for message in asked]
            check(len(minutes) == 1 and 660 < minutes[0] <= 720, f"the next run is asked for about 12 hours out ({minutes} min)")
        if args.scenario == "shortcut":
            # Stored as "automation" with a key of its own, so that an older
            # build can still read the history (RunRecord).
            check(latest.get("shortcut") is True and latest.get("uploaded") == 1,
                  f"the intent's run sent the held photo ({latest.get('trigger')}, {latest.get('uploaded')})")
            answers = [event["message"] for event in events if "E2E: shortcut answered" in event["message"]]
            check(len(answers) == 1 and "Sent 1 item" in answers[0], f"the intent says what it sent ({answers})")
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
