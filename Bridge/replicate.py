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
import re
import tempfile
import threading
import time
import uuid
from collections.abc import Callable, Iterable
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace
from typing import Any, NamedTuple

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


def normalise_email(email: str) -> str:
    """Lower case; for Gmail and Googlemail, which treat dots and a +suffix in
    the local part as nothing, the canonical form of the same mailbox."""
    address = email.strip().lower()
    local, _, domain = address.rpartition("@")
    if domain in ("gmail.com", "googlemail.com"):
        return local.split("+", 1)[0].replace(".", "") + "@gmail.com"
    return address


def account_id(email: str | None) -> str:
    """The first 16 hex of SHA-256 of the normalised address ("" when none):
    enough to tell two accounts apart, nothing that names one. Two spellings of
    one Gmail mailbox give one id, so the same-account check cannot be passed
    by writing the address with a dot."""
    if not email:
        return ""
    return hashlib.sha256(normalise_email(email).encode("utf-8")).hexdigest()[:16]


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


_ALTERNATE = re.compile(r"\d+-\d+\Z")
_STRINGIFIED = re.compile(r"[{}\[\]'\", ]")


def _is_key(value: Any) -> bool:
    """A key or id as a string, not a dict gpmc turned into "{'8': ...}"."""
    return isinstance(value, str) and bool(value) and not _STRINGIFIED.search(value)


def _utf8(value: Any) -> Any:
    """Bytes (what a gpmc whose schema is not pinned may hand back) as text."""
    if isinstance(value, bytes):
        try:
            return value.decode("utf-8")
        except UnicodeDecodeError:
            return None
    return value


def _alternates(node: Any, fields: Iterable[str]) -> bool:
    """Whether blackboxprotobuf filed a field the snapshot reads under an
    alternate-type key ("5-1": the field arrived with a second wire type)."""
    return isinstance(node, dict) and any(_ALTERNATE.match(key) and key.split("-")[0] in fields for key in node)


def _alternate_count(node: dict[str, Any], fields: Iterable[str]) -> int:
    return sum(1 for key in node if _ALTERNATE.match(key) and key.split("-")[0] in fields)


def _entries(value: Any) -> list[Any]:
    # A repeated group of one decodes as a dict, of several as a list.
    return [value] if isinstance(value, dict) else value if isinstance(value, list) else []


# Body fields of a media item the snapshot reads (the list is beside
# gpmc_bridge.LIBRARY_PAGE_TYPE), the alternate-type check inside each, and the
# paths that must hold an int. The scalars are not pinned in the typedef (a
# fixed64 leaf would read as 0 under a pinned int), so the int test here is
# what catches a scalar that came back as a dict or bytes.
_ITEM_BODY = ("1", "4", "5", "7", "10", "13", "16", "21", "29", "31", "35", "39")
_ITEM_INNER = {"1": ("1",), "13": ("1",), "21": ("1",), "16": ("3",), "29": ("1",), "31": ("1",), "35": ("2",), "39": ("1",)}
_ITEM_INTS = (("7",), ("10",), ("16", "3"), ("29", "1"), ("31", "1"), ("35", "2"), ("39", "1"))


def _item_unreadable(entry: Any) -> bool:
    body = entry.get("2") if isinstance(entry, dict) else None
    if (not isinstance(body, dict) or _alternates(entry, ("1", "2")) or entry.get("1") is None  # gpmc drops an item without a key
            or _alternates(body, _ITEM_BODY) or any(_alternates(body.get(field), inner) for field, inner in _ITEM_INNER.items())):
        return True
    if any(_alternates(prop, ("1",)) for prop in _entries(body.get("5"))):
        return True
    # gpmc's _to_int turns a dict or bytes into 0, which would read as "not locked".
    return any(value is not None and type(value) is not int for value in (_nested(body, *path) for path in _ITEM_INTS))


def _media_key(entry: Any) -> str | None:
    """The media key of a library row when it can be trusted as one."""
    if not isinstance(entry, dict) or _alternates(entry, ("1",)):
        return None
    key = _utf8(entry.get("1"))
    return key if _is_key(key) else None


def _own_dedup(entry: Any) -> str | None:
    """The row's dedup key read from the pinned paths: 21.1, else the content
    hash at 13.1. gpmc takes the FIRST key of field 21 that starts with "1"
    (measured on a probe: a row whose field 21 held a field 12 ahead of the
    field 1 gave the unhashed value of 12), so this is read here instead."""
    body = entry.get("2") if isinstance(entry, dict) else None
    if not isinstance(body, dict):
        return None
    dedup = _utf8(_nested(body, "21", "1"))
    if _is_key(dedup):
        return dedup
    digest = _nested(body, "13", "1")
    return dedup_of_sha1(digest) if isinstance(digest, bytes) and digest else None


def _deletion_unreadable(entry: Any) -> bool:
    """A deletion row (field 9) whose type-1 shape (9.1.1 = 1, key at 9.1.2.1)
    did not come back as pinned. Other types are ignored, as gpmc ignores them."""
    first = entry.get("1") if isinstance(entry, dict) else None
    if not isinstance(first, dict) or _alternates(entry, ("1",)) or _alternates(first, ("1",)):
        return True
    kind = first.get("1")
    if type(kind) is not int:
        return True
    return kind == 1 and (_alternates(first, ("2",)) or _alternates(first.get("2"), ("1",)) or not _is_key(_utf8(_nested(first, "2", "1"))))


def record_shape(value: Any, limit: int = 160) -> list[str]:
    """Diagnosis only: the layout of an album record, never its text.

    Whether an album is shared is somewhere in its record, and which field says
    so is not measured (the top-level field numbers are the same for an album
    the owner shared and one that is private: 2026-12-21, 7 against 197 on a
    real account). This is what a snapshot keeps to find it: every path with
    the kind of value there. A number below 1,000 is kept as it is, since a flag
    or an enum is what is looked for; a larger one may be a time or an account
    id and is kept as "number". Text and bytes are kept as a length, so no
    title, name or address is in it.
    """
    out: list[str] = []

    def walk(node: Any, path: str, depth: int) -> None:
        if len(out) >= limit:
            return
        if isinstance(node, dict) and depth < 8:
            for name in sorted(node, key=str):
                walk(node[name], f"{path}.{name}" if path else str(name), depth + 1)
        elif isinstance(node, list) and depth < 8:
            out.append(f"{path}=list({len(node)})")
            for index, child in enumerate(node[:3]):
                walk(child, f"{path}[{index}]", depth + 1)
        elif isinstance(node, bool):
            out.append(f"{path}={int(node)}")
        elif isinstance(node, int):
            out.append(f"{path}={node}" if 0 <= node < 1000 else f"{path}=number")
        elif isinstance(node, (bytes, bytearray)):
            out.append(f"{path}=bytes({len(node)})")
        elif isinstance(node, str):
            out.append(f"{path}=text({len(node)})")
        else:
            out.append(f"{path}={type(node).__name__}")

    walk(value, "", 0)
    return out


# The value of field 2.14.1 of an album's record on an album nobody else can see.
PRIVATE_ALBUM = 1
# The only other value read so far: on every album shared by link or by invitation.
SHARED_ALBUM = 2


def is_shared(album: Any) -> bool:
    """Whether a target album may be one other people can see. Nothing is ever
    added to such an album, and it is never matched by title.

    Measured 2026-12-21 on reads of three real accounts: field 2.14.1 of the
    album's record is 2 on the seven albums the owner of one account had shared
    (known from the web) and 1 on its other 197, and 1 on all 834 albums of the
    other two accounts. On three test albums the same day it read 2 after
    sharing by a link, 2 after an invitation with no link, and 1 again after
    each was made private. So an album is private only when that field is
    exactly 1; any other value, and a record without it, reads as shared.

    The count of members with no item in the account's library (`others`) was
    the test before, and it is wrong both ways. It is zero on an album the
    owner has shared, so such an album was filled after a title confirmation.
    And it is above zero on private albums: six of 213 to 3,267 photos on one of
    those accounts held 1 to 10 such members, every one a photo the reference
    holds in its own library, and each got a second album. It also moves with a
    run's own copies, which is why two rules built on it were withdrawn.

    It is kept for two things. A read of 0.9.1 or earlier has no sharing
    state, and is judged by the count as it was (an album that has `shape`,
    which only a read that also writes the state has, and no state is not such
    a read and is shared). And an album joined from another person has not
    been read with a record of its own (those reads had none for them, so they
    had no title and were never candidates): should one come with a private
    state, an album with a tenth or more such members is still held. The
    private albums measured had at most 0.66%. That second test is a floor,
    not a proof: a run copies the reference's photos into the library, so a
    joined album whose photos the reference also holds would fall under the
    tenth once more than nine tenths of them had been copied.
    """
    if not isinstance(album, dict):
        return True
    others = album.get("others", 0)
    if "sharing" not in album:
        return "shape" in album or not (type(others) is int and others <= 0)
    if not private_record(album):
        return True
    if type(others) is not int or others < 0:
        return True
    return others > 0 and 10 * others >= len(album.get("members") or {})


def sharing_unread(album: Any) -> bool:
    """Whether a target album's sharing state could not be read, as against
    read and found shared: the state is there and is not one of the two
    numbers ever read (1 and 2), or the album has `shape` and no state at all.

    Such an album is shared for every purpose above, and it also stops every
    creation on its account. A shared album only loses its place as a title
    candidate, and the reference album of that title gets a private album
    beside it; done for an album that is only unread, that is a second album
    of the same photos, and if the field ever moved it would be one for every
    album of a matching title (measured on one day, 2026-12-21, on three
    accounts; the decoder may also file it under another key).
    """
    if not isinstance(album, dict):
        return True
    if "sharing" not in album:
        return "shape" in album
    # A number that is neither of the two ever read is no more a reading than null is.
    return type(album["sharing"]) is not int or album["sharing"] not in (PRIVATE_ALBUM, SHARED_ALBUM)


def private_record(record: Any) -> bool:
    """Whether an album's record says nobody else can see it: `sharing` is the plain number 1."""
    return isinstance(record, dict) and type(record.get("sharing")) is int and record["sharing"] == PRIVATE_ALBUM


class PageScan(NamedTuple):
    collections: list[dict[str, Any]]
    # Rows (items, collections, deletions) and page levels that could not be read.
    undecoded: int
    # The media keys of the item rows that could not be read but whose key could:
    # the snapshot files them as unreadable instead of trusting gpmc's defaults.
    unreadable: set[str]
    # media key -> dedup key read from the pinned path, where gpmc's differs it is wrong.
    dedups: dict[str, str]


def scan_page(page: Any) -> PageScan:
    """What gpmc's parser does not give for one library page: the albums, the
    rows it mis-read, and the dedup keys it took from the wrong field.

    Collections are sync field 3 under root 1; gpmc 0.9.0 has the parser for
    them commented out, and the field numbers are the ones that comment
    records: key d["1"], album id d["4"]["2"]["3"], title d["2"]["5"], total
    d["2"]["7"], type d["2"]["8"]. `undecoded` counts, never guesses: an item,
    collection or deletion whose key, id, title, total or type is not what the
    pinned schema (gpmc_bridge.LIBRARY_PAGE_TYPE) gives, or that carries an
    alternate-type key at a level read here, and so does an alternate-type key
    on the page itself or on its sync root (a clash there renames the whole
    root or the whole row list, and gpmc then sees an empty page). Such a
    collection is left out of the albums. Such an item still reaches gpmc's
    parser with gpmc's defaults (unlocked, not trashed, maybe the wrong
    canonical flag), so its media key is returned in `unreadable` and the
    snapshot files it as an item nothing may touch.
    """
    root = page.get("1") if isinstance(page, dict) else None
    if not isinstance(root, dict):
        return PageScan([], 1, set(), {})
    undecoded = _alternate_count(page, ("1",)) + _alternate_count(root, ("1", "2", "3", "9"))
    unreadable: set[str] = set()
    dedups: dict[str, str] = {}
    rows = root.get("2")
    if rows is not None and not isinstance(rows, (dict, list)):
        undecoded += 1
    for entry in _entries(rows):
        key = _media_key(entry)
        if _item_unreadable(entry):
            undecoded += 1
            if key:
                unreadable.add(key)
        own = _own_dedup(entry)
        if key and own:
            dedups[key] = own
    deletions = root.get("9")
    if deletions is not None and not isinstance(deletions, (dict, list)):
        undecoded += 1
    undecoded += sum(1 for entry in _entries(deletions) if _deletion_unreadable(entry))
    found = []
    for entry in _entries(root.get("3")):
        details = _nested(entry, "2") or ({} if isinstance(entry, dict) else None)
        reference = _nested(entry, "4", "2")
        fields = details if isinstance(details, dict) else {}
        title, total, kind = _utf8(fields.get("5", "")), fields.get("7", 0), fields.get("8", 0)
        key, album_id = _utf8(_nested(entry, "1")), _utf8(_nested(entry, "4", "2", "3"))
        if (not isinstance(entry, dict) or not isinstance(details, dict) or _alternates(entry, ("1", "2", "4"))
                or _alternates(details, ("5", "7", "8")) or _alternates(reference, ("3",))
                or not isinstance(title, str) or not all(type(n) is int for n in (total, kind))
                or any(value is not None and not _is_key(value) for value in (key, album_id))):
            undecoded += 1
            continue
        ids = [i for i in (key, album_id) if i]
        if not ids:
            undecoded += 1
            continue
        # Diagnosis only (REPLICATE.md: nothing acts on it): the top-level field
        # numbers of the entry, to learn later how a shared album differs.
        fields = sorted(entry, key=lambda name: (int(name.split("-")[0]) if name.split("-")[0].isdigit() else 0, name))
        # The record's own sharing state (see is_shared). Anything but a plain
        # number, or a record where it sits under an alternate-type key, is
        # kept as None, which reads as shared.
        sharing = _nested(entry, "2", "14", "1")
        found.append({"ids": ids, "key": key or ids[0], "title": title, "total": total, "type": kind, "fields": fields,
                      "sharing": sharing if type(sharing) is int else None, "shape": record_shape(entry)})
    return PageScan(found, undecoded, unreadable, dedups)


class SnapshotBuilder:
    """Folds library pages (parsed items, deletions, collections) into a snapshot."""

    def __init__(self) -> None:
        self._items: dict[str, dict[str, Any]] = {}
        # collection id -> {dedup: [entry media key, name, size, time]}
        self._groups: dict[str, dict[str, list[Any]]] = {}
        self._collections: dict[str, dict[str, Any]] = {}
        # Rows the guard could not read: dedup -> the row's own fields. They are
        # filed as items marked "u" (nothing may touch them) unless a readable
        # canonical item has the dedup key.
        self._unreadable: dict[str, dict[str, Any]] = {}
        # collection id -> unreadable rows that name it, so that album reads as partial
        self._unreadable_in: dict[str, int] = {}
        # media key -> where it was filed, so a deletion in a later page can undo it
        self._filed: dict[str, tuple[str, ...]] = {}
        self._unhashed: set[str] = set()
        # Unhashed canonical items (their dedup key is gpmc's media-key fallback),
        # by media key: (name, size, time), to pair with album entries that carry a hash.
        self._unhashed_own: dict[str, tuple[Any, int, int]] = {}
        self.undecoded = 0
        self.pages = 0

    @property
    def count(self) -> int:
        return len(self._items) + sum(len(group) for group in self._groups.values())

    def add_page(self, items: Iterable[Any], deletions: Iterable[str], collections: Iterable[dict[str, Any]], undecoded: int = 0,
                 unreadable: Iterable[str] = (), dedups: dict[str, str] | None = None) -> None:
        self.pages += 1
        self.undecoded += undecoded
        unreadable = set(unreadable)
        dedups = dedups or {}
        for collection in collections:
            for identifier in collection["ids"]:
                self._collections[identifier] = collection
        for media_key in deletions:
            self._unfile(media_key)
        for entry in items:
            self._file(entry, unreadable, dedups)

    def _unfile(self, media_key: str) -> None:
        where = self._filed.pop(media_key, None)
        self._unhashed.discard(media_key)
        self._unhashed_own.pop(media_key, None)
        if where is None:
            return
        if where[0] == "item":
            self._items.pop(where[1], None)
        elif where[0] == "unreadable":
            if (self._unreadable.get(where[1]) or {}).get("k") == media_key:
                del self._unreadable[where[1]]
        else:
            self._groups.get(where[1], {}).pop(where[2], None)

    def _file(self, entry: Any, unreadable: set[str], dedups: dict[str, str]) -> None:
        media_key = entry.media_key
        # The dedup key read from the pinned path wins over gpmc's, which takes
        # the first key of field 21 starting with "1".
        dedup = (dedups.get(media_key) if isinstance(media_key, str) else None) or entry.dedup_key
        if not _is_key(media_key) or not _is_key(dedup):
            # A dict gpmc stringified; with the pinned schema this does not
            # happen, and when it does the item is counted, not guessed at.
            self.undecoded += 1
            return
        self._unfile(media_key)
        name, size, time_ = entry.file_name, int(entry.size_bytes or 0), int(entry.utc_timestamp or 0)
        if not is_content_hash(dedup, media_key):
            self._unhashed.add(media_key)
            if media_key not in unreadable and entry.is_canonical:
                self._unhashed_own[media_key] = (name, size, time_)
            return
        if media_key in unreadable:
            # gpmc filed this row with its defaults (unlocked, not trashed, maybe
            # the wrong canonical flag). Whatever it is, nothing may copy, flag,
            # add or trash it, so it is kept as an item marked "u".
            self._unreadable[dedup] = {"k": media_key, "n": name, "s": size, "t": time_}
            self._filed[media_key] = ("unreadable", dedup)
            if entry.collection_id:
                self._unreadable_in[entry.collection_id] = self._unreadable_in.get(entry.collection_id, 0) + 1
            return
        if entry.is_canonical:
            self._items[dedup] = {
                "k": media_key, "n": name, "s": size, "t": time_,
                "a": int(bool(entry.is_archived)), "f": int(bool(entry.is_favorite)), "x": int(bool(entry.trash_timestamp)),
                "q": int(entry.quota_charged_bytes or 0), "l": int(bool(getattr(entry, "is_locked", False)))}
            self._filed[media_key] = ("item", dedup)
        else:
            group = self._groups.setdefault(entry.collection_id or "", {})
            group[dedup] = [media_key, name, size, time_]
            self._filed[media_key] = ("entry", entry.collection_id or "", dedup)

    def build(self, complete: bool, taken_at: str | None = None, account: str = "") -> dict[str, Any]:
        albums: dict[str, dict[str, Any]] = {}
        album_only: dict[str, dict[str, Any]] = {}
        untitled_albums: dict[str, dict[str, Any]] = {}
        untitled = 0
        # An album entry with a hash whose file this account also holds as an
        # unhashed canonical item (same name, size and time) is this account's
        # own photo: gpmc gives such a canonical row the media key as its dedup
        # key, so the hash never matches. Measured by the coordinator on a real
        # account's cache: 7 entries in 5 private albums, 584 unhashed canonical
        # rows in all.
        own_unhashed = set(self._unhashed_own.values())
        for collection_id, group in self._groups.items():
            if not group:
                continue
            collection = self._collections.get(collection_id)
            if not collection or not collection["title"]:
                untitled += 1
                # Kept so the planner can tell which reference albums such an
                # album may be a copy of; they stay out of `albums`.
                untitled_albums[collection_id] = {"total": collection["total"] if collection else len(group),
                                                  "members": {dedup: entry[0] for dedup, entry in group.items()}}
                if collection:
                    untitled_albums[collection_id]["shape"] = collection.get("shape", [])
                continue
            unmatched = [dedup for dedup, entry in group.items()
                         if dedup not in self._items and (entry[1], entry[2], entry[3]) not in own_unhashed]
            # "key" is the id the album calls take (the collection's own, d["1"]);
            # the group id above is whichever of the two ids the entries carry.
            albums[collection_id] = {"title": collection["title"], "total": collection["total"], "type": collection["type"],
                                     "key": collection["key"], "fields": collection["fields"], "shape": collection.get("shape", []),
                                     "sharing": collection.get("sharing"),
                                     # Entries that are not this account's own photos: the album is shared (a joined
                                     # album shows about 139 of 144 on a real account; an album the owner shared out
                                     # shows 0 or 1, so the title confirmation stays the real gate).
                                     # Named as well as counted (diagnosis only, like "shape"): on a real account
                                     # six private albums of 213 to 3,267 photos read with 1 to 10 of these, every
                                     # one a photo the reference holds in its own library (2026-12-21).
                                     "others": len(unmatched), "unmatched": unmatched,
                                     "members": {dedup: entry[0] for dedup, entry in group.items()}}
            if self._unreadable_in.get(collection_id):
                # Rows that name this album and could not be read: it is partial whatever its total says.
                albums[collection_id]["unreadable"] = self._unreadable_in[collection_id]
            for dedup, entry in group.items():
                # Members with no canonical item (someone else's photo in a
                # shared album, or this account's own unhashed one): the copy
                # needs a name, a size and a time, and the members map only
                # keeps the album entry's media key.
                if dedup not in self._items and dedup not in album_only:
                    album_only[dedup] = {"n": entry[1], "s": entry[2], "t": entry[3]}
        items = dict(self._items)
        unreadable = 0
        for dedup, row in self._unreadable.items():
            if dedup not in items:
                items[dedup] = {**row, "a": 0, "f": 0, "x": 0, "q": 0, "l": 0, "u": 1}
                unreadable += 1
        return {"v": SCHEMA, "taken_at": taken_at or _now(), "complete": bool(complete) and self.undecoded == 0, "account": account, "items": items,
                "albums": albums, "album_only": album_only, "untitled": untitled, "untitled_albums": untitled_albums,
                "unhashed": len(self._unhashed),
                "undecoded": self.undecoded, "locked": sum(item["l"] for item in items.values()), "unreadable": unreadable}


def snapshot_counts(snapshot: dict[str, Any]) -> dict[str, Any]:
    live = [item for item in snapshot["items"].values() if not item["x"]]
    return {"items": len(snapshot["items"]), "albums": len(snapshot["albums"]),
            "entries": sum(len(album["members"]) for album in snapshot["albums"].values()),
            "archived": sum(item["a"] for item in live), "favourites": sum(item["f"] for item in live),
            "trashed": len(snapshot["items"]) - len(live), "untitled": snapshot["untitled"], "unhashed": snapshot["unhashed"],
            "undecoded": snapshot["undecoded"], "locked": snapshot["locked"], "unreadable": snapshot["unreadable"],
            "shared_albums": sum(1 for album in snapshot["albums"].values() if is_shared(album)),
            "complete": snapshot["complete"], "quota_bytes": sum(item["q"] for item in live)}


# ---------------------------------------------------------------------------
# Planner (pure)


def plan_replicate(source: dict[str, Any], target: dict[str, Any], ledger: dict[str, Any] | None,
                   scopes: dict[str, bool]) -> dict[str, Any]:
    """Snapshots, a ledger and the scopes in; the plan out. Changes none of its inputs.

    Locked Folder items (flag "l") are the reference account's private
    material: a locked reference item is never copied, filed in an album,
    flagged or offered for removal (it counts as present, so its target copy is
    kept), and a locked target item is never changed or trashed either. An
    item marked unreadable ("u": the row did not decode as pinned, so its lock
    and trash flags are unknown) is treated exactly the same way, on both sides.
    """
    src_items, tgt_items = source["items"], target["items"]
    locked_source = {key for key, item in src_items.items() if item.get("l") or item.get("u")}
    locked_target = {key for key, item in tgt_items.items() if item.get("l") or item.get("u")}
    live_source = {key: item for key, item in src_items.items() if not item["x"] and key not in locked_source}
    held = {key for key, item in tgt_items.items() if not item["x"]}
    target_trashed = {key for key, item in tgt_items.items() if item["x"]}
    source_albums = {sid: album for sid, album in source["albums"].items() if album["title"] and album["members"]}
    albums_on = scopes.get("albums", True)
    # A target whose read was partial may hide albums it already has, and the
    # planner would create them again on every run.
    # So may one with an album whose sharing state could not be read: that
    # album is not filled, and whether it is the reference album's counterpart
    # is not known (see sharing_unread).
    unread = any(sharing_unread(album) for album in target["albums"].values())
    album_hold = "target_incomplete" if not target.get("complete", False) or unread else None
    # An album without a title may be the target's copy of a reference album,
    # and creating that one again would make a second album of the same photos.
    # Only an untitled album that could be that copy is a reason to hold an
    # album: one with at least half of its own photos in the album (2026-12-20:
    # one untitled album blocked two unrelated ones; 2026-12-21, a read of
    # another real account: an untitled album of 71 photos shared 1 to 9 of
    # them with six albums of 213 to 3,257 and is a copy of none). Readable
    # members only: what the snapshot could not read cannot make an album look
    # like a copy.
    untitled_members = [set(album.get("members") or {}) for album in (target.get("untitled_albums") or {}).values()]
    # A snapshot written by 0.9.0 counts untitled albums without listing them,
    # so there is nothing to compare: that keeps 0.9.0's hold on every creation.
    if album_hold is None and target.get("untitled", 0) > 0 and not isinstance(target.get("untitled_albums"), dict):
        album_hold = "target_untitled"
    removals_hold = None if source.get("complete", False) else "source_incomplete"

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

    album_entries = (_plan_albums(source_albums, target["albums"], ledger, (held | copying) - locked_source - locked_target, album_hold,
                                  untitled_members)
                     if albums_on else [])

    archive = {"set": [], "clear": []}
    favourite = {"set": [], "clear": []}
    for flag, name, scope, out in (("a", "archive", "archive", archive), ("f", "favourite", "favourites", favourite)):
        if not scopes.get(scope, True):
            continue
        for key, item in live_source.items():
            if key in locked_target:
                continue
            if key in held:
                if item[flag] and not tgt_items[key][flag]:
                    out["set"].append(key)
                elif not item[flag] and tgt_items[key][flag]:
                    out["clear"].append(key)
            elif key in copying and item[flag]:
                out["set"].append(key)

    removals = {"trash": [], "album": [], "albums_deleted": [], "alarm": False}
    if scopes.get("removals", True) and ledger is not None and removals_hold is None:
        removals = _plan_removals(source, target, ledger, set(live_source) | locked_source, held - locked_target, album_entries, source_albums)

    adds = sum(len(entry["add"]) for entry in album_entries)
    return {
        "v": SCHEMA, "source_taken_at": source.get("taken_at"), "target_taken_at": target.get("taken_at"),
        "source_account": source.get("account", ""), "target_account": target.get("account", ""),
        "copy": copy_entries, "albums": album_entries, "archive": archive, "favourite": favourite, "removals": removals,
        "held": {"removals": removals_hold, "album_create": album_hold},
        "skipped": {"target_trashed": len(trashed_skips), "untitled_albums": source.get("untitled", 0), "unhashed": source.get("unhashed", 0),
                    "locked": sum(1 for key in locked_source if src_items[key].get("l")),
                    "unreadable": sum(1 for key in locked_source if src_items[key].get("u") and not src_items[key].get("l"))},
        "summary": {
            "copy": len(copy_entries), "copy_bytes": sum(entry["size"] for entry in copy_entries),
            "albums_create": sum(1 for e in album_entries if e["target"] is None and e["add"]),
            "albums_fill": sum(1 for e in album_entries if e["target"] is not None and e["add"]),
            "title_fills": sum(1 for e in album_entries if e["matched"] == "title" and e["add"]),
            "title_fill_adds": sum(len(e["add"]) for e in album_entries if e["matched"] == "title"),
            "albums_held_shared": sum(1 for e in album_entries if e["held"] == "target_shared" and e.get("would_add", 0) > 0),
            "albums_held_untitled": sum(1 for e in album_entries if e["held"] == "target_untitled"),
            # How many of the target's albums are behind an album_create hold of the
            # unread kind; the page has no line for it, the plan file does.
            "albums_unread": sum(1 for album in target["albums"].values() if sharing_unread(album)),
            "album_adds": adds, "archive": len(archive["set"]) + len(archive["clear"]),
            "favourite": len(favourite["set"]) + len(favourite["clear"]),
            "trash": len(removals["trash"]), "album_removals": len(removals["album"])},
    }


def _could_be_copy(members: Any, untitled: Any) -> bool:
    """Whether some untitled album has at least half of its own readable
    members among `members`: the test for "this may be that album's copy"."""
    keys = set(members)
    return any(group and 2 * len(keys & group) >= len(group) for group in untitled)


def _plan_albums(source_albums: dict[str, Any], target_albums: dict[str, Any], ledger: dict[str, Any] | None,
                 reachable: set[str], no_create: str | None = None, untitled_members: list[set[str]] = ()) -> list[dict[str, Any]]:
    taken: set[str] = set()
    resolved: dict[str, str | None] = {}
    matched: dict[str, str] = {}
    # Nothing is ever added to an album other people may see, and it is never a
    # title candidate (a source album of that title gets a private album instead).
    shared = {tid for tid, album in target_albums.items() if is_shared(album)}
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
            matched[sid] = "ledger"
            taken.add(mapped)
    for sid in sorted(source_albums, key=lambda s: (-len(source_albums[s]["members"]), s)):
        if sid in resolved:
            continue
        members = source_albums[sid]["members"]
        candidates = [tid for tid, album in target_albums.items()
                      if tid not in taken and tid not in shared and album["title"] == source_albums[sid]["title"]]
        if candidates:
            best = min(candidates, key=lambda tid: (-len(members.keys() & target_albums[tid]["members"].keys()),
                                                    -len(target_albums[tid]["members"]), tid))
            resolved[sid] = best
            matched[sid] = "title"
            taken.add(best)
        else:
            resolved[sid] = None
            matched[sid] = "new"

    entries = []
    for sid in sorted(source_albums, key=lambda s: (-len(source_albums[s]["members"]), s)):
        album, tid = source_albums[sid], resolved[sid]
        have = target_albums[tid]["members"] if tid else {}
        add = [key for key in album["members"] if key not in have and key in reachable]
        if tid is None and (not add or no_create):
            continue
        entry = {"source": sid, "title": album["title"], "target": tid, "add": add,
                 "partial": len(album["members"]) != album["total"] or album.get("unreadable", 0) > 0, "matched": matched[sid], "held": None}
        if tid is None and _could_be_copy(album["members"], untitled_members):
            entry.update(held="target_untitled", add=[], would_add=len(add))
        elif tid in shared:
            entry.update(held="target_shared", add=[], would_add=len(add))
        entries.append(entry)
    return entries


def _plan_removals(source: dict[str, Any], target: dict[str, Any], ledger: dict[str, Any], present: set[str],
                   held: set[str], album_entries: list[dict[str, Any]], source_albums: dict[str, Any]) -> dict[str, Any]:
    names = {key: item["n"] for key, item in target["items"].items()}
    library = ledger.get("library", [])
    trash = [{"dedup": key, "name": names.get(key, "")} for key in library if key not in present and key in held]
    pairing = {entry["source"]: entry for entry in album_entries if entry["target"]}
    # An item that goes to the trash leaves the target's albums with it; it is
    # not listed a second time as an album removal.
    trashing = {entry["dedup"] for entry in trash}
    album_removals = []
    for sid, recorded in ledger.get("albums", {}).items():
        entry = pairing.get(sid)
        if entry is None or entry["partial"]:
            continue
        still_there = target["albums"][entry["target"]]["members"]
        for key in recorded.get("members", []):
            if (key not in source_albums[sid]["members"] and key in still_there and key not in trashing
                    and not (target["items"].get(key, {}).get("l") or target["items"].get(key, {}).get("u"))):
                album_removals.append({"source": sid, "target": entry["target"], "title": entry["title"], "dedup": key,
                                       "name": names.get(key, "")})
    deleted = [recorded.get("title", "") for sid, recorded in ledger.get("albums", {}).items() if sid not in source["albums"]]
    alarm = len(trash) > max(ALARM_FLOOR, ALARM_FRACTION * len(library))
    return {"trash": trash, "album": album_removals, "albums_deleted": deleted, "alarm": alarm}


def is_empty(plan: dict[str, Any]) -> bool:
    """Nothing left to do: what planning again after a complete apply gives."""
    # A held album (shared, or possibly the same as an untitled one) is not something a run can do.
    return not any(value for name, value in plan["summary"].items() if name not in ("albums_held_shared", "albums_held_untitled"))


def build_ledger(source: dict[str, Any], plan: dict[str, Any], previous: dict[str, Any] | None, held: set[str],
                 album_members: dict[str, set[str]], album_targets: dict[str, str], written_at: str | None = None,
                 target_complete: bool = True, trashed: Iterable[str] = ()) -> dict[str, Any]:
    """What is now true, for the next run's removals and album pairing.

    `held` is every dedup key the target holds, `album_members` the members of
    each target album by its id, `album_targets` the target album of each source
    album the plan covered (a created album included). A source album the plan
    did not reach keeps its pairing from `previous`; one the source no longer
    has is dropped.

    A removal stays pending until it is applied or stops applying: a trash
    candidate the target still holds keeps its place in `library`, and an
    album-removal candidate keeps its place in that album's `members`, so the
    next plan offers it again. That holds whether or not this run planned it
    (removals scope off, an incomplete source, a trash the reference did not
    confirm). Trashing pops the key from `held`; album removals are never
    applied, as gpmc 0.9.0 has no call for them.

    When the target snapshot is not complete, a key it does not list may only be
    unread, so every previous pending key is carried forward unchanged, except
    the ones `trashed` says this run trashed.
    """
    previous = previous or {}
    albums: dict[str, Any] = {sid: recorded for sid, recorded in (previous.get("albums") or {}).items() if sid in source["albums"]}
    # What the source still has, a locked item included: a missing key is a
    # removal candidate, a key still there is not.
    present = {key for key, item in source["items"].items() if not item["x"] or item.get("l") or item.get("u")}
    applied = set(trashed)
    for entry in plan["albums"]:
        tid = album_targets.get(entry["source"])
        if tid is None:
            continue
        members = source["albums"][entry["source"]]["members"]
        in_target = album_members.get(tid, set())
        kept = [key for key in members if key in in_target]
        kept_set = set(kept)
        # An album member the source dropped and the target still has stays
        # pending, whether or not this run offered it: only an applied removal
        # (or the target losing it) retires it.
        pending = [key for key in (previous.get("albums", {}).get(entry["source"]) or {}).get("members", [])
                   if key not in members and key not in kept_set and key not in applied
                   and (not target_complete or (key in in_target and key in held))]
        pending += [r["dedup"] for r in plan["removals"]["album"] if r["source"] == entry["source"] and r["dedup"] not in kept_set and r["dedup"] in held]
        albums[entry["source"]] = {"target": tid, "title": entry["title"], "members": kept + list(dict.fromkeys(pending))}
    # A key stays in `library` while the source still has it and the target
    # holds it, and while it is a removal candidate the target still holds
    # (previous library keys the source dropped, and this run's trash list):
    # only a trash that happened or the target losing it retires it.
    # A locked or unreadable item is never recorded: its absence later must not read as a removal.
    library = [key for key, item in source["items"].items() if not item["x"] and not item.get("l") and not item.get("u") and key in held]
    seen = set(library)
    for key in [*previous.get("library", []), *(removal["dedup"] for removal in plan["removals"]["trash"])]:
        if key not in present and key not in seen and key not in applied and (key in held or not target_complete):
            seen.add(key)
            library.append(key)
    return {"v": SCHEMA, "written_at": written_at or _now(), "source_account": plan.get("source_account", ""),
            "target_account": plan.get("target_account", ""), "library": library, "albums": albums}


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
    if "untitled_albums" in data and not isinstance(data["untitled_albums"], dict):
        raise error(f"{label} is not a snapshot this bridge wrote")
    data.setdefault("unhashed", 0)
    data.setdefault("undecoded", 0)
    data.setdefault("locked", 0)
    data.setdefault("unreadable", 0)
    data.setdefault("account", "")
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
        scan = scan_page(page)
        builder.add_page(items, deletions, scan.collections, scan.undecoded, scan.unreadable, scan.dedups)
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
    snapshot = builder.build(complete, account=account_id(host._email(request["auth_data"])))
    write_json_atomic(out, snapshot)
    emit(host._event("snapshot_progress", pages=builder.pages, items=builder.count))
    emit(host._event("snapshot", **snapshot_counts(snapshot)))
    emit(host._event("done"))
    return host.EXIT_OK


def _plan_paths(host: Any, request: dict[str, Any]) -> tuple[str, str, str, str]:
    return tuple(_absolute(request, key, host) for key in ("source", "target", "ledger", "out"))  # type: ignore[return-value]


def _check_accounts(ledger: dict[str, Any], source_account: str, target_account: str, error: type[Exception]) -> None:
    """A ledger records what one pair of accounts shares; planned against another
    pair it would offer the wrong items for removal."""
    for side, account in (("source", source_account), ("target", target_account)):
        recorded = ledger.get(f"{side}_account") or ""
        if recorded and recorded != account:
            raise error(f"the ledger belongs to a different {side} account than the {side} snapshot")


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
        _check_accounts(ledger, source["account"], target["account"], host.RequestError)
    plan = plan_replicate(source, target, ledger, scopes)
    write_json_atomic(out, plan)
    emit(host._event("plan", summary=plan["summary"], skipped=plan["skipped"], held=plan["held"], alarm=plan["removals"]["alarm"], path=out))
    emit(host._event("done"))
    return host.EXIT_OK


# ---------------------------------------------------------------------------
# replicate-apply

DEFAULT_THREADS = 4
DEFAULT_MAX_TEMP_BYTES = 2 * 1024**3
BATCH = 500
_TEMP_PREFIX = "replicate-"
# A snapshot's size is Google's metadata, not a promise about the bytes served:
# the SHA-1 comparison is the integrity check, and this only bounds the disk
# a download may fill beyond what was reserved for it.
SIZE_SLACK_FRACTION = 8
SIZE_SLACK_MIN = 8 * 1024**2


class _RateLimited(Exception):
    """Google answered HTTP 429; run() ends the request with fatal rate_limit."""

    def __init__(self) -> None:
        super().__init__("Google answered HTTP 429")
        self.response = SimpleNamespace(status_code=429)


class _NoOriginal(Exception):
    """The answer held no download address that passes the host checks."""


class _NotOriginal(Exception):
    """Addresses were served but none gave bytes whose SHA-1 is the dedup key."""


class _Aborted(BaseException):
    """Another worker ended the copy (a 429), so this one gives up quietly.
    A BaseException like StopRequested: the download helper rewords every
    Exception it sees, and this must pass through it untouched."""


def _check_plan(plan: Any, error: type[Exception], ledger: dict[str, Any] | None = None,
                target: dict[str, Any] | None = None, source: dict[str, Any] | None = None) -> dict[str, Any]:
    def entries(container: Any, name: str, fields: dict[str, type]) -> None:
        listing = container.get(name) if isinstance(container, dict) else None
        if not isinstance(listing, list) or not all(
                isinstance(entry, dict) and all(isinstance(entry.get(field), kind) for field, kind in fields.items()) for entry in listing):
            raise error(f"plan `{name}` is malformed")

    if not isinstance(plan, dict) or plan.get("v") != SCHEMA:
        raise error("plan is not a plan this bridge wrote")
    entries(plan, "copy", {"dedup": str, "key": str, "name": str, "size": int, "time": int})
    entries(plan, "albums", {"source": str, "title": str, "add": list})
    paired = (ledger or {}).get("albums") or {}
    target_albums = (target or {}).get("albums") or {}
    untitled_sets = [set((untitled.get("members") or {}) if isinstance(untitled, dict) else ())
                     for untitled in ((target or {}).get("untitled_albums") or {}).values()]
    # The target reads the planner holds every creation for, and so does
    # this: one that is not complete, one of 0.9.0, which counts untitled
    # albums without listing them, and one with an album whose sharing state
    # could not be read.
    no_creation = target is not None and (not target.get("complete", False) or (
        target.get("untitled", 0) > 0 and not isinstance(target.get("untitled_albums"), dict))
        or any(sharing_unread(album) for album in (target.get("albums") or {}).values()))
    source_albums = (source or {}).get("albums") or {}
    for album in plan["albums"]:
        if album.get("target") is not None and not isinstance(album["target"], str):
            raise error("plan `albums` is malformed")
        # The plan file sits on disk between preview and apply, and `matched`
        # is what lets an album be filled without the title confirmation, so
        # the two shapes that would skip it are refused: a "ledger" entry the
        # ledger does not pair with that album (the ledger may hold the id
        # create_album returned, which the snapshot calls the album's "key"),
        # and a "new" entry that already names a target.
        matched, album_target = album.get("matched"), album.get("target")
        # The planner names a target only by the id the target read files it
        # under. Any other name (the album's second id, which Google accepts
        # too, or an album made since) has no `others` to read here, and would
        # pass the check below as an album of the account's own photos.
        if target is not None and album_target is not None and album_target not in target_albums:
            raise error("plan `albums` names an album the read of this account does not list")
        if matched == "ledger":
            recorded = (paired.get(album["source"]) or {}).get("target") if isinstance(paired.get(album["source"]), dict) else None
            if album_target is None or recorded is None or recorded not in (album_target, (target_albums.get(album_target) or {}).get("key")):
                raise error("plan `albums` has an album marked as paired by the ledger that the ledger does not pair")
        elif matched == "new" and album_target is not None:
            raise error("plan `albums` has a new album that already names a target")
        # A held album gets nothing: no fill, and no creation. A plan file on
        # disk that holds an album and still lists photos for it, or names a
        # target the hold contradicts, is not what the planner wrote.
        held = album.get("held")
        if held is not None:
            if (held not in ("target_shared", "target_untitled") or album["add"]
                    or (held == "target_untitled") != (album_target is None)):
                raise error("plan `albums` has a held album that is not held")
        elif album["add"] and album_target is not None and is_shared(target_albums.get(album_target) or {}):
            # The holds are derived again here, from the reads the plan was
            # made from: a plan file whose hold was taken off would otherwise
            # put photos in an album that holds other people's.
            raise error("plan `albums` adds to an album that holds other people's photos")
        elif album["add"] and album_target is None:
            # The same for a creation: compared with the source album's members
            # as the planner did, or the second album the hold exists to
            # prevent is made. The plan's own list is a subset of those, so it
            # stands in only when no source read was given; with one, an album
            # that read does not list is not an album the planner planned.
            members = (source_albums.get(album["source"]) or {}).get("members")
            if source is not None and not members:
                raise error("plan `albums` creates an album the read of the reference account does not list")
            if no_creation or _could_be_copy(members or [key for key in album["add"] if isinstance(key, str)], untitled_sets):
                raise error("plan `albums` creates an album that the read of this account holds back")
    for name in ("archive", "favourite"):
        for side in ("set", "clear"):
            keys = (plan.get(name) or {}).get(side)
            if not isinstance(keys, list) or not all(isinstance(key, str) for key in keys):
                raise error(f"plan `{name}` is malformed")
    removals = plan.get("removals")
    entries(removals, "trash", {"dedup": str})
    entries(removals, "album", {"dedup": str})
    return plan


def validate_apply(host: Any, request: dict[str, Any]) -> SimpleNamespace:
    """Everything that needs no network: the request, and the four files it names."""
    paths = {key: _absolute(request, key, host) for key in ("plan", "source", "target", "ledger", "work_dir")}
    target_auth = host._require(request, "auth_data", str).strip()
    source_auth = host._require(request, "source_auth_data", str).strip()
    same = account_id(host._email(source_auth))
    if source_auth == target_auth or (same and same == account_id(host._email(target_auth))):
        raise host.RequestError("the reference and the target are the same account")
    threads = request.get("threads", DEFAULT_THREADS)
    if type(threads) is not int or not 1 <= threads <= host.MAX_THREADS:
        raise host.RequestError(f"`threads` must be 1-{host.MAX_THREADS}")
    confirm = request.get("confirm_removals", False)
    if not isinstance(confirm, bool):
        raise host.RequestError("`confirm_removals` must be a boolean")
    allow_title = request.get("allow_title_fills", False)
    if not isinstance(allow_title, bool):
        raise host.RequestError("`allow_title_fills` must be a boolean")
    max_temp = request.get("max_temp_bytes", DEFAULT_MAX_TEMP_BYTES)
    if type(max_temp) is not int or max_temp <= 0:
        raise host.RequestError("`max_temp_bytes` must be a positive integer")
    plan_file = read_json(paths["plan"], "plan", host.RequestError)
    source = _check_snapshot(read_json(paths["source"], "source", host.RequestError), "source", host.RequestError)
    target = _check_snapshot(read_json(paths["target"], "target", host.RequestError), "target", host.RequestError)
    ledger = None
    if os.path.exists(paths["ledger"]):
        ledger = read_json(paths["ledger"], "ledger", host.RequestError)
        if not isinstance(ledger, dict) or ledger.get("v") != SCHEMA:
            raise host.RequestError("ledger is not a ledger this bridge wrote")
    plan = _check_plan(plan_file, host.RequestError, ledger, target, source)
    # The plan, the snapshots, the ledger and the sign-ins must all describe
    # the same pair of accounts, and the plan the snapshots it was made from.
    for side, snapshot, auth in (("source", source, source_auth), ("target", target, target_auth)):
        if plan.get(f"{side}_taken_at") != snapshot.get("taken_at") or (plan.get(f"{side}_account") or "") != snapshot["account"]:
            raise host.RequestError(f"the plan was not made from the {side} snapshot given")
        planned = plan.get(f"{side}_account") or ""
        signed_in = account_id(host._email(auth))
        if signed_in and signed_in != planned:
            raise host.RequestError(f"the {side} sign-in is not the {side} account the plan was made for")
    if ledger is not None:
        _check_accounts(ledger, plan.get("source_account") or "", plan.get("target_account") or "", host.RequestError)
    return SimpleNamespace(plan=plan, source=source, target=target, ledger=ledger, paths=paths, threads=threads, confirm=confirm,
                           allow_title=allow_title, max_temp=max_temp, source_auth=source_auth)


def _describe(host: Any, error: BaseException) -> tuple[str, bool, bool]:
    """(message, retryable, rate limited) of a failed copy step, worded here:
    the provider's own text can carry a signed download URL."""
    if isinstance(error, _NoOriginal):
        return "Google gave no original download for this item", False, False
    if isinstance(error, _NotOriginal):
        return "Google's download for this item is not the original file", False, False
    status = host._http_status(error) or getattr(error, "status", None)
    if status == 429:
        return "Google answered HTTP 429", True, True
    if isinstance(error, host.DownloadFailed):
        return str(error), error.retryable, False
    if type(error) is ValueError:
        return str(error), False, False
    if status == 404:
        return "Google no longer has this item", False, False
    if host._is_network_error(error) or host._is_transient_status(status):
        return "network error talking to Google", True, False
    if isinstance(error, (KeyError, TypeError, IndexError)):
        return "Google gave no original download for this item", False, False
    return "the call failed", False, False


def run_apply(host: Any, ctx: SimpleNamespace, request: dict[str, Any], client: Any, client_factory: Any,
              emit: Callable[[dict[str, Any]], None], stop: Any, failures: Any, keep_sessions: bool) -> int:
    timeout = request.get("timeout", host.DEFAULT_TIMEOUT)
    try:
        # A serve session's ClientCache keeps this second client apart from the first.
        source_client = host._connect({"auth_data": ctx.source_auth, "timeout": timeout}, getattr(client_factory, "also", client_factory))
    except host.RequestError:
        raise
    except Exception as error:
        kind, code = host._classify(error, during_auth=True)
        logging.getLogger(__name__).exception("the reference account's sign-in failed")
        emit(host._event("fatal", kind=kind, message=f"the reference account's sign-in failed ({kind})"))
        return code
    applier = _Applier(host, ctx, client, source_client, emit, stop, failures)
    with contextlib.ExitStack() as scope:
        scope.enter_context(host._kept_sessions(client, keep_sessions))
        applier.run(lambda: host._batched_commits(client, ctx.threads, keep_sessions))
    return host.EXIT_OK


class _Applier:
    def __init__(self, host: Any, ctx: SimpleNamespace, client: Any, source_client: Any, emit: Callable[[dict[str, Any]], None],
                 stop: Any, failures: Any) -> None:
        self.host, self.ctx, self.client, self.source_client = host, ctx, client, source_client
        self.emit, self.stop, self.failures = emit, stop, failures
        self.plan, self.source, self.target = ctx.plan, ctx.source, ctx.target
        self.throttle = _Throttle()
        self.lock = threading.Lock()
        self.counts = {"copied": 0, "existing": 0, "failed": 0, "albums_created": 0, "albums_filled": 0, "albums_failed": 0,
                       "album_adds": 0, "archived": 0, "unarchived": 0, "favourited": 0, "unfavourited": 0, "trashed": 0,
                       "removals_unconfirmed": 0, "title_fills_unconfirmed": 0, "flags_failed": 0, "removals_still_in_reference": 0, "removals_unchecked": 0, "album_removals_unsupported": 0,
                       "albums_adopted": 0}
        self.bytes_down = self.bytes_up = 0
        self.trashed: set[str] = set()
        # What the target holds now, by dedup key, with the media key calls need.
        self.held = {key: item["k"] for key, item in self.target["items"].items() if not item["x"]}
        self.album_members = {tid: set(album["members"]) for tid, album in self.target["albums"].items()}
        # A pairing the owner has not confirmed (matched by title alone) is
        # neither filled nor written to the ledger, so it is "title" again next run.
        self.unconfirmed = {entry["source"] for entry in self.plan["albums"] if self._title_only(entry)}
        self.album_targets = {entry["source"]: entry["target"] for entry in self.plan["albums"]
                              if entry["target"] is not None and entry["source"] not in self.unconfirmed}
        self.abort = threading.Event()
        self.rate_limited = False
        self.live_files: set[str] = set()
        self.reserved = 0
        self.space = threading.Condition()

    def _title_only(self, entry: dict[str, Any]) -> bool:
        # Only a pairing the ledger recorded (checked against the ledger file in
        # _check_plan) is filled without the allowance; a missing or unknown
        # `matched` is a title match.
        return entry["target"] is not None and entry.get("matched") != "ledger" and not self.ctx.allow_title

    @staticmethod
    def _reported(entry: dict[str, Any]) -> str:
        """`matched` as the events say it: an entry with a target the ledger
        did not vouch for is a title match whatever the plan file called it."""
        if entry.get("target") is None:
            return "new"
        return "ledger" if entry.get("matched") == "ledger" else "title"

    # -- shared pieces ------------------------------------------------------

    def progress(self, phase: str, done: int, total: int, force: bool = False) -> None:
        if self.throttle.due(force):
            with self.lock:
                down, up = self.bytes_down, self.bytes_up
            self.emit(self.host._event("replicate_progress", phase=phase, done=done, total=total, bytes_down=down, bytes_up=up))

    def check(self) -> None:
        if self.stop.requested:
            self.abort.set()
            raise self.host.StopRequested
        if self.abort.is_set():
            raise _Aborted

    def write_ledger(self) -> None:
        ledger = build_ledger(self.source, self.plan, self.ctx.ledger, set(self.held), self.album_members, self.album_targets,
                              target_complete=bool(self.target.get("complete", False)), trashed=self.trashed)
        write_json_atomic(self.ctx.paths["ledger"], ledger)

    # -- the run ------------------------------------------------------------

    def run(self, batching: Callable[[], Any]) -> None:
        try:
            with batching():
                self.copy()
            self.albums()
            self.flags()
            self.removals()
            self.write_ledger()
        finally:
            self.sweep()
        self.emit(self.host._event("replicate_done", **self.counts))
        self.emit(self.host._event("done"))

    def sweep(self) -> None:
        for path in list(self.live_files):
            with contextlib.suppress(OSError):
                os.unlink(path)
            self.live_files.discard(path)

    # -- 1. copy ------------------------------------------------------------

    def _download(self, entry: dict[str, Any], out: Any, limit: int) -> None:
        """Leave in `out` bytes whose SHA-1 is the item's dedup key, or raise.

        The documented address first, then the others the same answer holds
        (see `_original_candidates`): the hash is the only proof which one is
        the original. A candidate that is refused, too large, short or the
        wrong bytes is dropped and the next one tried, each from the start of
        the file. A 429, a stop and the deadline end the item at once.
        """
        host, log = self.host, logging.getLogger(__name__)
        dedup, expected = entry["dedup"], entry["size"]
        decoded = self.source_client.api.get_download_urls(entry["key"])
        candidates = host._original_candidates(decoded)
        if not candidates:
            log.info("no download address for %s; answer: %s", dedup, " ".join(host._answer_shape(decoded)) or "empty")
            raise _NoOriginal
        outcomes: list[str] = []
        refused: BaseException | None = None
        transient: BaseException | None = None
        wrong = False
        for field, url in candidates:
            suffix = host._host_suffix(url)
            out.seek(0)
            out.truncate()
            digest = hashlib.sha1()

            def sink(chunk: bytes) -> None:
                out.write(chunk)
                digest.update(chunk)
                with self.lock:
                    self.bytes_down += len(chunk)

            try:
                count = host._stream_url(self.source_client, url, sink, self.check, max_bytes=limit, whole=True)
            except host.DownloadFailed as error:
                if error.status == 429:
                    raise
                outcomes.append(f"{field} ({suffix}) {'HTTP %d' % error.status if error.status else 'network error'}")
                refused = refused or error
                transient = transient or (error if error.retryable else None)
                continue
            except ValueError as error:
                if type(error) is not ValueError:
                    raise
                too_big = "exceeds" in str(error)
                outcomes.append(f"{field} ({suffix}) {'larger than expected' if too_big else 'refused'}")
                wrong = wrong or too_big
                refused = refused or error
                continue
            if dedup_of_sha1(digest.digest()) == dedup:
                if field != "1.5.2.6":
                    log.info("original for %s came from field %s (%s)", dedup, field, suffix)
                return
            wrong = True
            outcomes.append(f"{field} ({suffix}) " + (f"{count} of {expected} bytes" if 0 < expected and count < expected else "hash differs"))
        log.info("no original for %s: %s; answer: %s", dedup, "; ".join(outcomes), " ".join(host._answer_shape(decoded)) or "empty")
        # A candidate that failed in transit may have been the right one: that
        # stays retryable. Only when addresses answered with other bytes is the
        # item not an original Google will give.
        if transient is not None:
            raise transient
        if wrong or refused is None:
            raise _NotOriginal
        raise refused

    def copy(self) -> None:
        host = self.host
        entries = self.plan["copy"]
        work = Path(host._filesystem_path(self.ctx.paths["work_dir"]))
        work.mkdir(parents=True, exist_ok=True)
        # A kill leaves its half-written files; nothing else of ours lives here.
        for stale in work.glob(_TEMP_PREFIX + "*.part"):
            with contextlib.suppress(OSError):
                stale.unlink()
        self.work = work
        total, finished = len(entries), [0]
        threads = self.ctx.threads
        down_pool = ThreadPoolExecutor(max_workers=threads, thread_name_prefix="replicate-down")
        up_pool = ThreadPoolExecutor(max_workers=threads, thread_name_prefix="replicate-up")
        uploads: list[Any] = []
        uploads_lock = threading.Lock()
        flags = host.upload_flags("original")

        def finish(entry: dict[str, Any], status: str | None, media_key: str | None = None, message: str = "",
                   retryable: bool = False) -> None:
            with self.lock:
                finished[0] += 1
                if status:
                    self.counts["copied" if status == "uploaded" else "existing"] += 1
                    self.held[entry["dedup"]] = media_key  # type: ignore[assignment]
                else:
                    self.counts["failed"] += 1
            if status:
                self.emit(host._event("replicate_item", dedup=entry["dedup"], media_key=media_key, status=status))
            else:
                # Every failed copy leaves this one line. The hash mismatch and
                # the upload refusal reached finish() without it, so the real
                # run's seventh failure (a hash mismatch) had no line at all.
                logging.getLogger(__name__).info("copy of %s failed: %s", entry["dedup"], message)
                self.emit(host._event("replicate_item_failed", dedup=entry["dedup"], name=entry["name"], message=message, retryable=retryable))
            self.progress("copy", finished[0], total)

        def fail(entry: dict[str, Any], error: BaseException) -> None:
            message, retryable, limited = _describe(host, error)
            if limited:
                self.rate_limited = True
                self.abort.set()
                return
            finish(entry, None, message=message, retryable=retryable)

        def reserve_space(amount: int) -> bool:
            with self.space:
                # One file larger than the bound still goes, alone.
                while not self.abort.is_set() and self.reserved > 0 and self.reserved + amount > self.ctx.max_temp:
                    if self.stop.requested:
                        self.abort.set()
                    self.space.wait(0.25)
                if self.abort.is_set():
                    return False
                self.reserved += amount
                return True

        def release_space(amount: int) -> None:
            with self.space:
                self.reserved -= amount
                self.space.notify_all()

        def discard(path: str) -> None:
            with contextlib.suppress(OSError):
                os.unlink(path)
            self.live_files.discard(path)

        def send(entry: dict[str, Any], path: str, amount: int) -> None:
            try:
                self.check()
                skipped: list[bool] = []
                key = host._path_key(path)
                result = self.client.upload(
                    target={Path(host._filesystem_path(path)): {"hash": None, "filename": entry["name"] or entry["dedup"]}},
                    **flags,
                    threads=1,
                    force_upload=False,
                    progress_callback=lambda event: skipped.append(True) if event.get("phase") == "skipped" else None,
                )
                media_key = {host._path_key(k): v for k, v in result.items()}.get(key)
                reason = self.failures.reasons.pop(key, "")
                if isinstance(media_key, str) and media_key:
                    with self.lock:
                        self.bytes_up += os.path.getsize(path)
                    finish(entry, "existing" if skipped else "uploaded", media_key)
                    return
                status = host._status_in(reason)
                if status == 429:
                    raise _RateLimited
                if status is not None and status >= 400:
                    message, retryable = f"Google refused the upload (HTTP {status})", host._is_retryable_failure(reason)
                else:
                    retryable = host._is_retryable_failure(reason)
                    message = "network error while uploading" if retryable else "the upload failed"
                finish(entry, None, message=message, retryable=retryable)
            except (_Aborted, host.StopRequested):
                pass
            except _RateLimited:
                self.rate_limited = True
                self.abort.set()
            except Exception as error:
                fail(entry, error)
            finally:
                discard(path)
                release_space(amount)

        def fetch(entry: dict[str, Any]) -> None:
            size = entry["size"]
            amount = min(size, self.ctx.max_temp) if size > 0 else self.ctx.max_temp
            if not reserve_space(amount):
                return
            path = str(work / f"{_TEMP_PREFIX}{uuid.uuid4().hex}.part")
            self.live_files.add(path)
            handed_over = False
            try:
                self.check()
                handle = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_BINARY", 0), 0o600)
                with os.fdopen(handle, "wb") as out:
                    limit = size + max(size // SIZE_SLACK_FRACTION, SIZE_SLACK_MIN) if size > 0 else self.ctx.max_temp
                    self._download(entry, out, limit)
                if entry["time"] > 0:
                    os.utime(path, (entry["time"] / 1000, entry["time"] / 1000))
                self.check()
                with uploads_lock:
                    uploads.append(up_pool.submit(send, entry, path, amount))
                handed_over = True
            except (_Aborted, host.StopRequested):
                pass
            except Exception as error:
                fail(entry, error)
            finally:
                if not handed_over:
                    discard(path)
                    release_space(amount)

        try:
            # A sliding window, not every fetch up front: with 56,000 queued
            # futures each pass over them cost 48 ms (measured), and nothing
            # waits behind the disk bound but the window itself.
            remaining = iter(entries)
            window = 2 * threads
            fetching: list[Any] = []
            while True:
                fetching = [future for future in fetching if not future.done()]
                while len(fetching) < window and not self.abort.is_set():
                    entry = next(remaining, None)
                    if entry is None:
                        break
                    fetching.append(down_pool.submit(fetch, entry))
                with uploads_lock:
                    uploads[:] = [future for future in uploads if not future.done()]
                    pending = fetching + uploads
                if not pending:
                    break
                wait(pending, timeout=0.25, return_when=FIRST_COMPLETED)
                if self.stop.requested:
                    self.abort.set()
                    raise host.StopRequested
                self.progress("copy", finished[0], total)
        finally:
            if self.stop.requested:
                self.abort.set()
            down_pool.shutdown(wait=False, cancel_futures=True)
            up_pool.shutdown(wait=False, cancel_futures=True)
        if self.rate_limited:
            raise _RateLimited
        self.progress("copy", finished[0], total, force=True)

    # -- 2. albums ----------------------------------------------------------

    def albums(self) -> None:
        host = self.host
        entries = self.plan["albums"]
        # Creates that failed with a 5xx before Google said whether the album
        # exists: not retried in place (a retry could make a second album),
        # reconciled by title once the phase is over.
        deferred: list[tuple[dict[str, Any], list[str]]] = []
        total = len(entries)
        for number, entry in enumerate(entries):
            if self.stop.requested:
                raise host.StopRequested
            # A held album is never created or filled, whatever its entry lists.
            keys = [] if entry.get("held") else [self.held[dedup] for dedup in entry["add"] if dedup in self.held]
            target_id = entry["target"]
            if entry["source"] in self.unconfirmed:
                if entry["add"]:
                    self.counts["title_fills_unconfirmed"] += 1
                self.emit(host._event("replicate_album", source=entry["source"], target=target_id, title=entry["title"], created=False, added=0,
                                      matched=self._reported(entry), held="title_unconfirmed"))
            elif not keys:
                # Nothing to put in; an existing pairing is still recorded.
                self.emit(host._event("replicate_album", source=entry["source"], target=target_id, title=entry["title"], created=False, added=0,
                                      matched=self._reported(entry), held=entry.get("held")))
            elif target_id is None:
                self._record_album(entry, {"name": entry["title"], "split_missing": True}, keys, defer=deferred)
            else:
                api_id = (self.target["albums"].get(target_id) or {}).get("key") or target_id
                self._record_album(entry, {"id": api_id, "split_missing": True}, keys)
            self.progress("albums", number + 1, total)
        if deferred:
            self._settle_deferred(deferred)
        self.progress("albums", total, total, force=True)

    def _record_album(self, entry: dict[str, Any], album: dict[str, Any], keys: list[str], *,
                      defer: list[tuple[dict[str, Any], list[str]]] | None = None, adopted: bool = False,
                      final_failure_retryable: bool = False) -> bool:
        """Fill (or create) one album, record the outcome in the ledger and the
        events. True when it settled (even in failure), False when a create was
        deferred."""
        host = self.host
        target_id = entry["target"]
        key_to_dedup = {key: dedup for dedup, key in self.held.items()}
        # A stop must not land between Google creating the album and the
        # ledger hearing its id, or the next run would create a second one.
        with self.stop.critical():
            creating = "name" in album
            album_id, added, failure = self._fill(album, keys)
            if defer is not None and failure is not None and failure[2] is None and album_id is None and not added and failure[3]:
                defer.append((entry, keys))
                return False
            created = creating and album_id is not None
            final_id = target_id if target_id is not None else album_id
            if final_id is not None:
                self.album_targets[entry["source"]] = final_id
                self.album_members.setdefault(final_id, set()).update(key_to_dedup[key] for key in added if key in key_to_dedup)
                if created:
                    self.counts["albums_created"] += 1
                elif added:
                    self.counts["albums_filled"] += 1
                self.counts["album_adds"] += len(added)
            self.write_ledger()
            if failure is None:
                extra = {"adopted": True} if adopted else {}
                self.emit(host._event("replicate_album", source=entry["source"], target=final_id, title=entry["title"], created=created,
                                      added=len(added), matched="new" if adopted else self._reported(entry), **extra))
            else:
                self.counts["albums_failed"] += 1
                self.emit(host._event("replicate_album_failed", source=entry["source"], title=entry["title"], message=failure[0],
                                      retryable=failure[1] or final_failure_retryable))
            if failure is not None and failure[2]:
                raise failure[2]
        return True

    def _settle_deferred(self, deferred: list[tuple[dict[str, Any], list[str]]]) -> None:
        """Walk the target's collections once more and adopt an album of the
        same title that the target snapshot did not have; create only the ones
        still missing, once, and leave a second failure for the next run."""
        host = self.host
        try:
            collections, sound, built = self._read_collections()
        except (host.StopRequested, _RateLimited):
            raise
        except Exception as error:
            message, _, limited = _describe(host, error)
            if limited:
                raise _RateLimited from error
            if host._classify(error)[0] in ("rate_limit", "auth"):
                raise
            # Not knowing whether the album exists: creating again risks the
            # duplicate, so each is left for the next run (a fresh snapshot
            # finds it by title).
            for entry, _keys in deferred:
                self.counts["albums_failed"] += 1
                self.emit(host._event("replicate_album_failed", source=entry["source"], title=entry["title"], message=message, retryable=True))
            return
        if not sound:
            # An entry that could not be read may have been the album: creating
            # again could make the duplicate this walk exists to prevent.
            for entry, _keys in deferred:
                self.counts["albums_failed"] += 1
                self.emit(host._event("replicate_album_failed", source=entry["source"], title=entry["title"],
                                      message="the target's albums could not be read completely", retryable=True))
            return
        snapshot_ids = {identifier for album_id, album in self.target["albums"].items() for identifier in (album_id, album.get("key")) if identifier}
        adopted_ids: set[str] = set()
        for number, (entry, keys) in enumerate(deferred):
            if self.stop.requested:
                raise host.StopRequested
            # Not an album the snapshot had, nor one this run made or adopted
            # already (two source albums may share a title).
            known = snapshot_ids | set(self.album_targets.values()) | adopted_ids
            same_title = [c for c in collections if c["title"] == entry["title"] and not known.intersection(c["ids"])]
            # What a failed create can have left behind is an album of this
            # title holding at most the keys it sent and none of anyone else's
            # photos; anything else is somebody's album and is never filled.
            # The record's own sharing state is asked as well: the read
            # leaves out an album with no entries, so an empty album shared to
            # collect other people's photos is in neither `snapshot_ids` nor
            # `built`, and only its record tells it from one this run made.
            match = [c for c in same_title if c["total"] <= len(keys) and private_record(c)
                     and not any(i in built and (built[i].get("others", 0) > 0 or is_shared(built[i])) for i in c["ids"])]
            # Several fit (two source albums of one title): the one holding exactly what was sent is the one.
            match = [c for c in match if c["total"] == len(keys)] if len([c for c in match if c["total"] == len(keys)]) == 1 else match
            if same_title and len(match) != 1:
                self.counts["albums_failed"] += 1
                self.emit(host._event("replicate_album_failed", source=entry["source"], title=entry["title"], retryable=True,
                                      message="an album of this title exists that this run did not make and cannot be taken for it"))
            elif match:
                match = match[0]
                adopted_ids.update(match["ids"])
                self.counts["albums_adopted"] += 1
                adopted_entry = {**entry, "target": match["key"]}
                self._record_album(adopted_entry, {"id": match["key"], "split_missing": True}, keys, adopted=True)
            else:
                self._record_album(entry, {"name": entry["title"], "split_missing": True}, keys, final_failure_retryable=True)
            self.progress("albums", number + 1, len(deferred))

    def _read_collections(self) -> tuple[list[dict[str, Any]], bool, dict[str, dict[str, Any]]]:
        """Every collection the target has now, whether the read is trustworthy
        (False when an entry could not be decoded or the pager repeated a
        token, in which case an album may have been missed), and the albums as
        a snapshot would build them, to see whose photos an album holds."""
        host = self.host
        found: list[dict[str, Any]] = []
        api = self.client.api
        parse = host._db_update_parser()
        builder = SnapshotBuilder()
        page = api.get_library_state("")
        seen: set[str] = set()
        while True:
            scan = scan_page(page)
            found.extend(scan.collections)
            _, _, items, deletions = parse(page)
            builder.add_page(items, deletions, scan.collections, scan.undecoded, scan.unreadable, scan.dedups)
            resume = _utf8(_nested(page, "1", "1"))
            if not isinstance(resume, str) or not resume:
                return found, builder.undecoded == 0, builder.build(True)["albums"]
            if resume in seen:
                return found, False, {}
            seen.add(resume)
            if self.stop.requested:
                raise host.StopRequested
            page = api.get_library_page_init(resume)

    def _fill(self, album: dict[str, Any], keys: list[str]) -> tuple[
            str | None, list[str], tuple[str, bool, BaseException | None, BaseException | None] | None]:
        """Run the album call; what it did comes back even when it stopped
        part-way. The third item is None on success, else (message, retryable,
        the error when it must end the request, the cause). A create is never
        retried in place (see albums)."""
        host = self.host
        try:
            album_id, added, _missing = host._add_to_album(self.client, keys, album, self.stop, retry_create=False)
            return album_id, added, None
        except host.AlbumIncomplete as partial:
            album_id, added, cause = partial.album_id, partial.added, partial.cause
        except Exception as error:
            album_id, added, cause = album.get("id"), [], error
        message, retryable, limited = _describe(host, cause)
        kind = host._classify(cause)[0]
        # gpmc's classifier files a 5xx under "network". A create that failed
        # with one before anything was added is the deferred case, not the end
        # of the request: the album may or may not exist (see albums).
        deferrable = ("name" in album and album_id is None and not added and not limited
                      and host._is_transient_status(host._http_status(cause)))
        fatal = limited or isinstance(cause, host.StopRequested) or (kind in ("rate_limit", "network", "auth") and not deferrable)
        return album_id, added, (message, retryable, cause if fatal else None, cause if deferrable else None)

    # -- 3. archive and favourites -----------------------------------------

    def _ends_request(self, error: BaseException) -> bool:
        """Whether a failed call ends the request (429, sign-in, network or a
        5xx that outlasted the retries) rather than just this key."""
        _, _, limited = _describe(self.host, error)
        return limited or self.host._classify(error)[0] in ("rate_limit", "network", "auth")

    def _flag_failed(self, dedup: str, error: BaseException) -> None:
        """One key the flag call refused: counted and reported, the run goes on."""
        message, retryable, _ = _describe(self.host, error)
        name = (self.target["items"].get(dedup) or self.source["items"].get(dedup) or {}).get("n", "")
        self.counts["flags_failed"] += 1
        self.emit(self.host._event("replicate_flag_failed", dedup=dedup, name=name, count=1, message=message, retryable=retryable))

    def _set_archived(self, call: Callable[..., Any], keys: list[str], flag: bool) -> int:
        """Archive or unarchive the keys; on a refusal that is not the end of the
        request, halve the batch down to single keys so one bad key does not
        fail its neighbours. Returns how many went through.

        When Google refuses every key (measured as a risk, not on a real run: a
        first run carries about 28,000 archive keys), halving costs about 999
        calls per 500-key batch. So after the whole batch and both halves have
        been refused, three single keys (first, middle, last) are tried; if
        those are refused too the refusal is systematic and the batch fails as
        a whole, with one event carrying a count. Setting a flag twice is
        harmless, so a probe that succeeds is simply sent again."""
        try:
            call(self.client.api.set_archived, dedup_keys=keys, is_archived=flag)
            return len(keys)
        except Exception as error:
            if self._ends_request(error):
                raise
            if len(keys) == 1:
                self._flag_failed(keys[0], error)
                return 0
            return self._halve(call, keys, flag, error, first=True)

    def _try_archived(self, call: Callable[..., Any], keys: list[str], flag: bool) -> BaseException | None:
        if self.stop.requested:
            raise self.host.StopRequested
        try:
            call(self.client.api.set_archived, dedup_keys=keys, is_archived=flag)
            return None
        except Exception as error:
            if self._ends_request(error):
                raise
            return error

    def _halve(self, call: Callable[..., Any], keys: list[str], flag: bool, error: BaseException, first: bool = False) -> int:
        """`keys` as a batch was refused with `error`: settle each half."""
        half = len(keys) // 2
        parts = [keys[:half], keys[half:]]
        attempts = [(part, self._try_archived(call, part, flag)) for part in parts]
        if first and all(failure is not None for _, failure in attempts):
            probes = [keys[0], keys[half], keys[-1]]
            if all(self._try_archived(call, [key], flag) is not None for key in probes):
                self._flag_batch_failed(keys, error)
                return 0
            attempts = [(part, None) if self._try_archived(call, part, flag) is None else (part, error) for part in parts]
        done = 0
        for part, failure in attempts:
            if failure is None:
                done += len(part)
            elif len(part) == 1:
                self._flag_failed(part[0], failure)
            else:
                done += self._halve(call, part, flag, failure)
        return done

    def _flag_batch_failed(self, keys: list[str], error: BaseException) -> None:
        """A whole batch Google refused key by key: one event, with the count."""
        message, retryable, _ = _describe(self.host, error)
        self.counts["flags_failed"] += len(keys)
        self.emit(self.host._event("replicate_flag_failed", dedup=None, name="", count=len(keys), message=message, retryable=retryable))

    def flags(self) -> None:
        host = self.host
        call = host._album_caller(self.stop)
        archive = {side: [k for k in self.plan["archive"][side] if k in self.held] for side in ("set", "clear")}
        favourite = {side: [k for k in self.plan["favourite"][side] if k in self.held] for side in ("set", "clear")}
        total = len(archive["set"]) + len(archive["clear"])
        done = 0
        for side, flag, counter in (("set", True, "archived"), ("clear", False, "unarchived")):
            keys = archive[side]
            for start in range(0, len(keys), BATCH):
                if self.stop.requested:
                    raise host.StopRequested
                batch = keys[start:start + BATCH]
                self.counts[counter] += self._set_archived(call, batch, flag)
                done += len(batch)
                self.progress("archive", done, total)
        self.progress("archive", done, total, force=True)

        total = len(favourite["set"]) + len(favourite["clear"])
        jobs = [(key, True, "favourited") for key in favourite["set"]] + [(key, False, "unfavourited") for key in favourite["clear"]]
        done = 0
        pool = ThreadPoolExecutor(max_workers=self.ctx.threads, thread_name_prefix="replicate-fav")
        try:
            running = {pool.submit(call, self.client.api.set_favorite, dedup_key=key, is_favorite=flag): (key, counter) for key, flag, counter in jobs}
            while running:
                finished, _ = wait(list(running), timeout=0.25, return_when=FIRST_COMPLETED)
                if self.stop.requested:
                    raise host.StopRequested
                for future in finished:
                    key, counter = running.pop(future)
                    try:
                        future.result()
                        self.counts[counter] += 1
                    except Exception as error:
                        if self._ends_request(error):
                            raise
                        self._flag_failed(key, error)
                    done += 1
                self.progress("favourite", done, total)
        finally:
            pool.shutdown(wait=False, cancel_futures=True)
        self.progress("favourite", done, total, force=True)

    # -- 4. removals --------------------------------------------------------

    def removals(self) -> None:
        host = self.host
        trash = [entry["dedup"] for entry in self.plan["removals"]["trash"] if entry["dedup"] in self.held]
        album = self.plan["removals"]["album"]
        # Whatever the plan says, a source snapshot that may be partial never
        # licenses a trash: an item missing from it may only be unread.
        if not self.ctx.confirm or not self.source.get("complete", False):
            self.counts["removals_unconfirmed"] = len(self.plan["removals"]["trash"]) + len(album)
            self.progress("removals", 0, 0, force=True)
            return
        # Defence in depth, whatever the plan file says: a locked target item is
        # never trashed, and neither is a key the source snapshot has live.
        trash = [key for key in trash if not self._untouchable(key) and not self._live_in_source(key)]
        trash = self._confirmed_gone(trash)
        call = host._album_caller(self.stop)
        done = 0
        try:
            for start in range(0, len(trash), BATCH):
                if self.stop.requested:
                    raise host.StopRequested
                batch = trash[start:start + BATCH]
                call(self.client.api.move_remote_media_to_trash, dedup_keys=batch)
                for key in batch:
                    self.held.pop(key, None)
                self.trashed.update(batch)
                self.counts["trashed"] += len(batch)
                done += len(batch)
                self.progress("removals", done, len(trash))
        except BaseException:
            # Batches that went through are recorded as applied, the rest stay pending.
            self.write_ledger()
            raise
        # gpmc 0.9.0 has no call that takes an item out of an album.
        self.counts["album_removals_unsupported"] = len(album)
        self.progress("removals", done, len(trash), force=True)

    def _untouchable(self, dedup: str) -> bool:
        item = self.target["items"].get(dedup) or {}
        return bool(item.get("l") or item.get("u"))

    def _live_in_source(self, dedup: str) -> bool:
        item = self.source["items"].get(dedup)
        return item is not None and not item["x"]

    def _confirmed_gone(self, candidates: list[str]) -> list[str]:
        """The candidates the reference account positively no longer holds.

        The snapshot says the source lacks them; this asks the reference
        itself, by content hash, before anything is trashed. gpmc's
        find_remote_media_by_hash returns the media key when Google answers
        with a match and None otherwise; gpmc reads no trash state from the
        reply, so a match is trusted only when the source snapshot lists the
        item as trashed ("x"). Found and not known trashed: it stays on the
        target and in the ledger, and is counted. A call that failed without
        ending the request leaves the item pending too (removals_unchecked).
        """
        host = self.host
        if not candidates:
            return []
        call = host._album_caller(self.stop)
        api = self.source_client.api

        def ask(dedup: str) -> str | None:
            digest = base64.urlsafe_b64decode(dedup + "=" * (-len(dedup) % 4))
            return call(api.find_remote_media_by_hash, sha1_hash=digest)

        gone: list[str] = []
        pool = ThreadPoolExecutor(max_workers=self.ctx.threads, thread_name_prefix="replicate-ask")
        try:
            asking = {pool.submit(ask, dedup): dedup for dedup in candidates}
            while asking:
                finished, _ = wait(list(asking), timeout=0.25, return_when=FIRST_COMPLETED)
                if self.stop.requested:
                    raise host.StopRequested
                for future in finished:
                    dedup = asking.pop(future)
                    try:
                        found = future.result()
                    except Exception as error:
                        message, _, limited = _describe(host, error)
                        if limited or host._classify(error)[0] in ("rate_limit", "network", "auth"):
                            raise
                        logging.getLogger(__name__).info("could not ask the reference about %s: %s", dedup, message)
                        self.counts["removals_unchecked"] += 1
                        continue
                    if found and not (self.source["items"].get(dedup) or {}).get("x"):
                        self.counts["removals_still_in_reference"] += 1
                    else:
                        gone.append(dedup)
                self.progress("removals", len(candidates) - len(asking), len(candidates))
        finally:
            pool.shutdown(wait=False, cancel_futures=True)
        confirmed = set(gone)
        return [dedup for dedup in candidates if dedup in confirmed]
