"""Replicate: bring one Google account in line with another (docs/REPLICATE.md).

Imported by gpmc_bridge.py when a replicate command runs. This file never
imports gpmc_bridge: run as a script the bridge is `__main__`, and a second
import of it under its own name would be a second module with its own
StopRequested and StopSignal, so the commands take the bridge module as `host`
instead. Everything above the "Commands" line is pure (dicts in, dicts out, no
I/O) so the planner can be tested hard.
"""

from __future__ import annotations

import base64
import binascii
import contextlib
import hashlib
import json
import logging
import os
import queue
import tempfile
import threading
import time
import uuid
from collections.abc import Callable, Iterable, Iterator
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace
from typing import Any

SCHEMA = 1
SCOPES = ("photos", "albums", "archive", "favourites", "removals")
# gpmc's content hash: URL-safe base64 of a SHA-1 with the padding stripped.
_DEDUP_LENGTH = 27
# A removal list longer than this (or than 5 percent of the ledger's library,
# whichever is larger) is shown with an alarm: a source that suddenly lost its
# photos should not silently empty the target.
ALARM_FLOOR = 50
ALARM_FRACTION = 0.05
PROGRESS_INTERVAL = 0.5


def _now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def dedup_of_sha1(digest: bytes) -> str:
    """The dedup key of a content hash, as gpmc's urlsafe_base64 writes it."""
    return base64.urlsafe_b64encode(digest).decode("ascii").rstrip("=")


def is_content_hash(dedup_key: str, media_key: str = "") -> bool:
    """Whether a dedup key is a SHA-1 rather than the media key gpmc falls back to."""
    if not isinstance(dedup_key, str) or dedup_key == media_key or len(dedup_key) != _DEDUP_LENGTH:
        return False
    try:
        return len(base64.urlsafe_b64decode(dedup_key + "=")) == 20
    except (binascii.Error, ValueError):
        return False


# ---------------------------------------------------------------------------
# Snapshot assembly (pure)


def _nested(data: Any, *path: str) -> Any:
    for key in path:
        if not isinstance(data, dict) or key not in data:
            return None
        data = data[key]
    return data


def _text(value: Any) -> str:
    if isinstance(value, bytes):
        return value.decode("utf-8", errors="replace")
    return value if isinstance(value, str) else ("" if value is None else str(value))


def _integer(value: Any) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return 0


def page_collections(page: Any) -> list[dict[str, Any]]:
    """The album list of one library page: sync field 3 under root 1.

    gpmc 0.9.0 has the parser for it commented out; the field numbers are the
    ones that comment records: key d["1"], album id d["4"]["2"]["3"], title
    d["2"]["5"], total d["2"]["7"], type d["2"]["8"]. A single entry decodes as
    a dict rather than a list.
    """
    entries = _nested(page, "1", "3")
    if isinstance(entries, dict):
        entries = [entries]
    found = []
    for entry in entries if isinstance(entries, list) else []:
        if not isinstance(entry, dict):
            continue
        ids = [i for i in (_text(entry.get("1")), _text(_nested(entry, "4", "2", "3"))) if i]
        if ids:
            found.append({"ids": ids, "key": _text(entry.get("1")) or ids[0], "title": _text(_nested(entry, "2", "5")), "total": _integer(_nested(entry, "2", "7")),
                          "type": _integer(_nested(entry, "2", "8"))})
    return found


class SnapshotBuilder:
    """Folds library pages (parsed items, deletions, collections) into a snapshot."""

    def __init__(self) -> None:
        self._items: dict[str, dict[str, Any]] = {}
        # collection id -> {dedup: [entry media key, name, size, time]}
        self._groups: dict[str, dict[str, list[Any]]] = {}
        self._collections: dict[str, dict[str, Any]] = {}
        # media key -> where it was filed, so a deletion in a later page can undo it
        self._filed: dict[str, tuple[str, ...]] = {}
        self._unhashed: set[str] = set()
        self.pages = 0

    @property
    def count(self) -> int:
        return len(self._items) + sum(len(group) for group in self._groups.values())

    def add_page(self, items: Iterable[Any], deletions: Iterable[str], collections: Iterable[dict[str, Any]]) -> None:
        self.pages += 1
        for collection in collections:
            for identifier in collection["ids"]:
                self._collections[identifier] = collection
        for media_key in deletions:
            self._unfile(media_key)
        for entry in items:
            self._file(entry)

    def _unfile(self, media_key: str) -> None:
        where = self._filed.pop(media_key, None)
        self._unhashed.discard(media_key)
        if where is None:
            return
        if where[0] == "item":
            self._items.pop(where[1], None)
        else:
            self._groups.get(where[1], {}).pop(where[2], None)

    def _file(self, entry: Any) -> None:
        media_key = entry.media_key
        self._unfile(media_key)
        if not is_content_hash(entry.dedup_key, media_key):
            self._unhashed.add(media_key)
            return
        if entry.is_canonical:
            self._items[entry.dedup_key] = {
                "k": media_key, "n": entry.file_name, "s": int(entry.size_bytes or 0), "t": int(entry.utc_timestamp or 0),
                "a": int(bool(entry.is_archived)), "f": int(bool(entry.is_favorite)), "x": int(bool(entry.trash_timestamp)),
                "q": int(entry.quota_charged_bytes or 0)}
            self._filed[media_key] = ("item", entry.dedup_key)
        else:
            group = self._groups.setdefault(entry.collection_id or "", {})
            group[entry.dedup_key] = [media_key, entry.file_name, int(entry.size_bytes or 0), int(entry.utc_timestamp or 0)]
            self._filed[media_key] = ("entry", entry.collection_id or "", entry.dedup_key)

    def build(self, complete: bool, taken_at: str | None = None) -> dict[str, Any]:
        albums: dict[str, dict[str, Any]] = {}
        album_only: dict[str, dict[str, Any]] = {}
        untitled = 0
        for collection_id, group in self._groups.items():
            if not group:
                continue
            collection = self._collections.get(collection_id)
            if not collection or not collection["title"]:
                untitled += 1
                continue
            # "key" is the id the album calls take (the collection's own, d["1"]);
            # the group id above is whichever of the two ids the entries carry.
            albums[collection_id] = {"title": collection["title"], "total": collection["total"], "type": collection["type"],
                                     "key": collection["key"], "members": {dedup: entry[0] for dedup, entry in group.items()}}
            for dedup, entry in group.items():
                # Members with no canonical item (someone else's photo in a
                # shared album): the copy needs a name, a size and a time, and
                # the members map only keeps the album entry's media key.
                if dedup not in self._items and dedup not in album_only:
                    album_only[dedup] = {"n": entry[1], "s": entry[2], "t": entry[3]}
        return {"v": SCHEMA, "taken_at": taken_at or _now(), "complete": bool(complete), "items": dict(self._items),
                "albums": albums, "album_only": album_only, "untitled": untitled, "unhashed": len(self._unhashed)}


def snapshot_counts(snapshot: dict[str, Any]) -> dict[str, Any]:
    live = [item for item in snapshot["items"].values() if not item["x"]]
    return {"items": len(snapshot["items"]), "albums": len(snapshot["albums"]),
            "entries": sum(len(album["members"]) for album in snapshot["albums"].values()),
            "archived": sum(item["a"] for item in live), "favourites": sum(item["f"] for item in live),
            "trashed": len(snapshot["items"]) - len(live), "untitled": snapshot["untitled"], "unhashed": snapshot["unhashed"],
            "complete": snapshot["complete"], "quota_bytes": sum(item["q"] for item in live)}


# ---------------------------------------------------------------------------
# Planner (pure)


def plan_replicate(source: dict[str, Any], target: dict[str, Any], ledger: dict[str, Any] | None,
                   scopes: dict[str, bool]) -> dict[str, Any]:
    """Snapshots, a ledger and the scopes in; the plan out. Changes none of its inputs."""
    src_items, tgt_items = source["items"], target["items"]
    live_source = {key: item for key, item in src_items.items() if not item["x"]}
    held = {key for key, item in tgt_items.items() if not item["x"]}
    target_trashed = {key for key, item in tgt_items.items() if item["x"]}
    source_albums = {sid: album for sid, album in source["albums"].items() if album["title"] and album["members"]}
    albums_on = scopes.get("albums", True)

    copy_entries: list[dict[str, Any]] = []
    copying: set[str] = set()
    trashed_skips: set[str] = set()
    if scopes.get("photos", True):
        for key, item in sorted(live_source.items(), key=lambda pair: (pair[1]["t"], pair[0])):
            if key in held:
                continue
            if key in target_trashed:
                trashed_skips.add(key)
                continue
            copying.add(key)
            copy_entries.append({"dedup": key, "key": item["k"], "name": item["n"], "size": item["s"], "time": item["t"], "album_only": False})
    if albums_on:
        for sid in sorted(source_albums):
            for key, entry_key in source_albums[sid]["members"].items():
                if key in src_items or key in held or key in copying:
                    continue
                if key in target_trashed:
                    trashed_skips.add(key)
                    continue
                meta = source.get("album_only", {}).get(key, {})
                copying.add(key)
                copy_entries.append({"dedup": key, "key": entry_key, "name": meta.get("n") or key, "size": meta.get("s", 0),
                                     "time": meta.get("t", 0), "album_only": True})

    album_entries = _plan_albums(source_albums, target["albums"], ledger, held | copying) if albums_on else []

    archive = {"set": [], "clear": []}
    favourite = {"set": [], "clear": []}
    for flag, name, scope, out in (("a", "archive", "archive", archive), ("f", "favourite", "favourites", favourite)):
        if not scopes.get(scope, True):
            continue
        for key, item in live_source.items():
            if key in held:
                if item[flag] and not tgt_items[key][flag]:
                    out["set"].append(key)
                elif not item[flag] and tgt_items[key][flag]:
                    out["clear"].append(key)
            elif key in copying and item[flag]:
                out["set"].append(key)

    removals = {"trash": [], "album": [], "albums_deleted": [], "alarm": False}
    if scopes.get("removals", True) and ledger is not None:
        removals = _plan_removals(source, target, ledger, live_source, held, album_entries, source_albums)

    adds = sum(len(entry["add"]) for entry in album_entries)
    return {
        "v": SCHEMA, "source_taken_at": source.get("taken_at"), "target_taken_at": target.get("taken_at"),
        "copy": copy_entries, "albums": album_entries, "archive": archive, "favourite": favourite, "removals": removals,
        "skipped": {"target_trashed": len(trashed_skips), "untitled_albums": source.get("untitled", 0), "unhashed": source.get("unhashed", 0)},
        "summary": {
            "copy": len(copy_entries), "copy_bytes": sum(entry["size"] for entry in copy_entries),
            "albums_create": sum(1 for e in album_entries if e["target"] is None and e["add"]),
            "albums_fill": sum(1 for e in album_entries if e["target"] is not None and e["add"]),
            "album_adds": adds, "archive": len(archive["set"]) + len(archive["clear"]),
            "favourite": len(favourite["set"]) + len(favourite["clear"]),
            "trash": len(removals["trash"]), "album_removals": len(removals["album"])},
    }


def _plan_albums(source_albums: dict[str, Any], target_albums: dict[str, Any], ledger: dict[str, Any] | None,
                 reachable: set[str]) -> list[dict[str, Any]]:
    taken: set[str] = set()
    resolved: dict[str, str | None] = {}
    # Ledger pairings first, so a title match never takes an album the ledger
    # already gave to another source album.
    # The ledger may hold a target by the id create_album returned, which a later
    # snapshot knows as the album's "key" rather than as its group id.
    by_reference = {album["key"]: tid for tid, album in target_albums.items() if album.get("key")}
    by_reference.update({tid: tid for tid in target_albums})
    for sid in sorted(source_albums):
        mapped = by_reference.get(((ledger or {}).get("albums", {}).get(sid) or {}).get("target"))
        if mapped is not None and mapped not in taken:
            resolved[sid] = mapped
            taken.add(mapped)
    for sid in sorted(source_albums, key=lambda s: (-len(source_albums[s]["members"]), s)):
        if sid in resolved:
            continue
        members = source_albums[sid]["members"]
        candidates = [tid for tid, album in target_albums.items() if tid not in taken and album["title"] == source_albums[sid]["title"]]
        if candidates:
            best = min(candidates, key=lambda tid: (-len(members.keys() & target_albums[tid]["members"].keys()),
                                                    -len(target_albums[tid]["members"]), tid))
            resolved[sid] = best
            taken.add(best)
        else:
            resolved[sid] = None

    entries = []
    for sid in sorted(source_albums, key=lambda s: (-len(source_albums[s]["members"]), s)):
        album, tid = source_albums[sid], resolved[sid]
        have = target_albums[tid]["members"] if tid else {}
        add = [key for key in album["members"] if key not in have and key in reachable]
        if tid is None and not add:
            continue
        entries.append({"source": sid, "title": album["title"], "target": tid, "add": add,
                        "partial": len(album["members"]) != album["total"]})
    return entries


def _plan_removals(source: dict[str, Any], target: dict[str, Any], ledger: dict[str, Any], live_source: dict[str, Any],
                   held: set[str], album_entries: list[dict[str, Any]], source_albums: dict[str, Any]) -> dict[str, Any]:
    names = {key: item["n"] for key, item in target["items"].items()}
    library = ledger.get("library", [])
    trash = [{"dedup": key, "name": names.get(key, "")} for key in library if key not in live_source and key in held]
    pairing = {entry["source"]: entry for entry in album_entries if entry["target"]}
    album_removals = []
    for sid, recorded in ledger.get("albums", {}).items():
        entry = pairing.get(sid)
        if entry is None or entry["partial"]:
            continue
        still_there = target["albums"][entry["target"]]["members"]
        for key in recorded.get("members", []):
            if key not in source_albums[sid]["members"] and key in still_there:
                album_removals.append({"source": sid, "target": entry["target"], "title": entry["title"], "dedup": key,
                                       "name": names.get(key, "")})
    deleted = [recorded.get("title", "") for sid, recorded in ledger.get("albums", {}).items() if sid not in source["albums"]]
    alarm = (not source.get("complete", False)) or len(trash) > max(ALARM_FLOOR, ALARM_FRACTION * len(library))
    return {"trash": trash, "album": album_removals, "albums_deleted": deleted, "alarm": alarm}


def is_empty(plan: dict[str, Any]) -> bool:
    """Nothing left to do: what planning again after a complete apply gives."""
    return not any(plan["summary"].values())


def build_ledger(source: dict[str, Any], plan: dict[str, Any], previous: dict[str, Any] | None, held: set[str],
                 album_members: dict[str, set[str]], album_targets: dict[str, str], written_at: str | None = None) -> dict[str, Any]:
    """What is now true, for the next run's removals and album pairing.

    `held` is every dedup key the target holds, `album_members` the members of
    each target album by its id, `album_targets` the target album of each source
    album the plan covered (a created album included). A source album the plan
    did not reach keeps its pairing from `previous`; one the source no longer
    has is dropped.
    """
    albums: dict[str, Any] = {sid: recorded for sid, recorded in ((previous or {}).get("albums") or {}).items() if sid in source["albums"]}
    for entry in plan["albums"]:
        tid = album_targets.get(entry["source"])
        if tid is None:
            continue
        members = source["albums"][entry["source"]]["members"]
        albums[entry["source"]] = {"target": tid, "title": entry["title"], "members": [key for key in members if key in album_members.get(tid, ())]}
    library = [key for key, item in source["items"].items() if not item["x"] and key in held]
    return {"v": SCHEMA, "written_at": written_at or _now(), "library": library, "albums": albums}


def parse_scopes(value: Any, error: type[Exception]) -> dict[str, bool]:
    if value is None:
        return {name: True for name in SCOPES}
    if not isinstance(value, dict) or set(value) - set(SCOPES) or not all(isinstance(flag, bool) for flag in value.values()):
        raise error(f"`scopes` must map any of {list(SCOPES)} to booleans")
    return {name: value.get(name, True) for name in SCOPES}


# ---------------------------------------------------------------------------
# Files


def write_json_atomic(path: str | os.PathLike[str], data: Any) -> None:
    """Write 0600 through a temp file in the same folder and a rename, so a
    reader (or a kill) never sees half a file. These hold private titles."""
    destination = Path(path)
    destination.parent.mkdir(parents=True, exist_ok=True)
    handle, temp = tempfile.mkstemp(prefix=destination.name + ".", suffix=".tmp", dir=destination.parent)
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            json.dump(data, out, separators=(",", ":"))
            out.flush()
            os.fsync(out.fileno())
        # mkstemp already makes the file 0600; stated so Windows, where the
        # mode is mostly ignored, and a future change both keep it.
        os.chmod(temp, 0o600)
        os.replace(temp, destination)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(temp)
        raise


def read_json(path: str, label: str, error: type[Exception]) -> Any:
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError:
        raise error(f"{label} file does not exist") from None
    except (OSError, ValueError):
        raise error(f"{label} file is not readable JSON") from None


def _check_snapshot(data: Any, label: str, error: type[Exception]) -> dict[str, Any]:
    if (not isinstance(data, dict) or data.get("v") != SCHEMA or not isinstance(data.get("items"), dict)
            or not isinstance(data.get("albums"), dict)):
        raise error(f"{label} is not a snapshot this bridge wrote")
    data.setdefault("album_only", {})
    data.setdefault("untitled", 0)
    data.setdefault("unhashed", 0)
    data.setdefault("complete", False)
    return data


def _absolute(request: dict[str, Any], key: str, host: Any) -> str:
    value = host._require(request, key, str)
    if not os.path.isabs(value):
        raise host.RequestError(f"`{key}` must be an absolute path")
    return value


# ---------------------------------------------------------------------------
# Commands (take the bridge module as `host`, see the top of this file)


class _Throttle:
    """True at most once per interval, and always when forced."""

    def __init__(self, interval: float = PROGRESS_INTERVAL) -> None:
        self._interval = interval
        self._last = 0.0
        self._lock = threading.Lock()

    def due(self, force: bool = False) -> bool:
        now = time.monotonic()
        with self._lock:
            if force or now - self._last >= self._interval:
                self._last = now
                return True
        return False


def validate_snapshot(host: Any, request: dict[str, Any]) -> str:
    return _absolute(request, "out", host)


def run_snapshot(host: Any, request: dict[str, Any], client: Any, emit: Callable[[dict[str, Any]], None], stop: Any,
                 keep_sessions: bool) -> int:
    """Read the whole library (a full initial sync, never a delta: see REPLICATE.md rule 4) into `out`."""
    out = validate_snapshot(host, request)
    parse = host._db_update_parser()
    builder = SnapshotBuilder()
    throttle = _Throttle()
    complete = True

    def absorb(page: Any) -> str:
        _, resume, items, deletions = parse(page)
        builder.add_page(items, deletions, page_collections(page))
        if throttle.due():
            emit(host._event("snapshot_progress", pages=builder.pages, items=builder.count))
        return resume or ""

    with host._kept_sessions(client, keep_sessions):
        # The first page comes from get_library_state, the rest from the init
        # pager: the order gpmc's own Client._cache_init walks them in.
        resume = absorb(client.api.get_library_state(""))
        seen = {resume}
        while resume:
            if stop.requested:
                raise host.StopRequested
            resume = absorb(client.api.get_library_page_init(resume))
            if resume in seen:
                # A pager that hands back a token it already gave would never
                # end; what was read is not the whole library.
                complete = False
                break
            seen.add(resume)
    snapshot = builder.build(complete)
    write_json_atomic(out, snapshot)
    emit(host._event("snapshot_progress", pages=builder.pages, items=builder.count))
    emit(host._event("snapshot", **snapshot_counts(snapshot)))
    emit(host._event("done"))
    return host.EXIT_OK


def _plan_paths(host: Any, request: dict[str, Any]) -> tuple[str, str, str, str]:
    return tuple(_absolute(request, key, host) for key in ("source", "target", "ledger", "out"))  # type: ignore[return-value]


def run_plan(host: Any, request: dict[str, Any], emit: Callable[[dict[str, Any]], None]) -> int:
    """Plan from files alone: no sign-in, no network."""
    source_path, target_path, ledger_path, out = _plan_paths(host, request)
    scopes = parse_scopes(request.get("scopes"), host.RequestError)
    source = _check_snapshot(read_json(source_path, "source", host.RequestError), "source", host.RequestError)
    target = _check_snapshot(read_json(target_path, "target", host.RequestError), "target", host.RequestError)
    ledger = None
    if os.path.exists(ledger_path):
        ledger = read_json(ledger_path, "ledger", host.RequestError)
        if not isinstance(ledger, dict) or ledger.get("v") != SCHEMA:
            raise host.RequestError("ledger is not a ledger this bridge wrote")
    plan = plan_replicate(source, target, ledger, scopes)
    write_json_atomic(out, plan)
    emit(host._event("plan", summary=plan["summary"], skipped=plan["skipped"], alarm=plan["removals"]["alarm"], path=out))
    emit(host._event("done"))
    return host.EXIT_OK
