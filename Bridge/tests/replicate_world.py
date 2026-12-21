"""Two in-memory Google accounts and clients over them, for the Replicate tests.

An Account holds what a snapshot would read (items, albums, album-only items)
plus the bytes of each item. SourceClient serves downloads from it the way the
bridge expects (get_download_urls, then a credential-free session.get);
TargetClient takes uploads, album calls and flag calls. Every call is recorded
in `calls`, in order, so a test can read the order of the phases.
"""

import hashlib
import logging
import threading
import time
from pathlib import Path
from types import SimpleNamespace

import replicate

DOWNLOAD = "https://lh3.googleusercontent.com/dl/"


class HTTPError(Exception):
    def __init__(self, status, text=""):
        super().__init__(f"{status} Client Error: {text or 'x'} for url: https://secret.example/signed?token=hidden")
        self.response = SimpleNamespace(status_code=status)


class Account:
    def __init__(self, email):
        self.email = email
        self.items = {}   # dedup -> snapshot item dict
        self.data = {}    # dedup -> bytes
        self.albums = {}  # group id -> {"title", "key", "members": {dedup: entry key}, "total"}
        self.only = {}    # dedup -> {"n", "s", "t"} (album-only)
        self.only_data = {}
        self.counter = 0

    @property
    def auth(self):
        return f"androidId=abc&Email={self.email}&lang=en_US&Token=secret-{self.email}"

    def add_item(self, name, content=None, *, time_ms=1_700_000_000_000, archived=0, favourite=0, trashed=0, size=None, locked=0):
        content = content if content is not None else f"content of {name}".encode() * (size or 1)
        dedup = replicate.dedup_of_sha1(hashlib.sha1(content).digest())
        self.counter += 1
        self.items[dedup] = {"k": f"{self.email}-mk-{self.counter}", "n": name, "s": len(content), "t": time_ms, "a": archived,
                             "f": favourite, "x": trashed, "q": 0, "l": locked}
        self.data[dedup] = content
        return dedup

    def add_album(self, title, members, only=(), total=None, paired=()):
        """`members` are dedup keys of items here; `only` are names of album-only items
        (other people's photos), except the names in `paired`: this account's own photos
        that carry a hash on the album entry while its canonical row is unhashed, which
        a snapshot must not count as someone else's."""
        self.counter += 1
        album_id = f"{self.email}-album-{self.counter}"
        entries = {dedup: f"entry-{album_id}-{dedup[:6]}" for dedup in members}
        for name in only:
            content = f"shared {name}".encode()
            dedup = replicate.dedup_of_sha1(hashlib.sha1(content).digest())
            self.only[dedup] = {"n": name, "s": len(content), "t": 1_600_000_000_000}
            self.only_data[dedup] = content
            entries[dedup] = f"only-{album_id}-{dedup[:6]}"
        # Stated, not derived: the number a snapshot of this album must report.
        others = sum(1 for name in only if name not in paired)
        self.albums[album_id] = {"title": title, "key": album_id, "type": 1, "members": entries, "others": others,
                                 "total": len(entries) if total is None else total}
        return album_id

    def snapshot(self, complete=True):
        return {"v": 1, "taken_at": "2026-12-20T00:00:00Z", "complete": complete,
                "account": replicate.account_id(self.email), "items": {k: dict(v) for k, v in self.items.items()},
                # The sharing state the pages carry. Unlike the real read this lists an album
                # without entries; a test that needs it left out takes it out of the file.
                "albums": {a: {**v, "members": dict(v["members"]), "others": v.get("others", 0), "sharing": v.get("sharing", 1)}
                           for a, v in self.albums.items()},
                "album_only": {k: dict(v) for k, v in self.only.items()}, "untitled": 0, "unhashed": 0, "undecoded": 0,
                "locked": sum(1 for v in self.items.values() if v.get("l"))}

    def blob_by_key(self, media_key):
        for dedup, item in self.items.items():
            if item["k"] == media_key:
                return self.data[dedup]
        for album in self.albums.values():
            for dedup, entry in album["members"].items():
                if entry == media_key and dedup in self.only_data:
                    return self.only_data[dedup]
        return None


def download_url(token):
    """A signed-looking address the fake serves from `SourceClient.served[token]`."""
    return f"{DOWNLOAD}{token}?secret=signed"


class _Response:
    def __init__(self, status, data, on_chunk=None):
        self.status_code, self.data, self.headers, self.on_chunk = status, data, {}, on_chunk

    def iter_content(self, size):
        for start in range(0, len(self.data), size):
            if self.on_chunk:
                self.on_chunk()
            yield self.data[start:start + size]
        if not self.data and self.on_chunk:
            self.on_chunk()

    def close(self):
        pass


class _Session:
    def __init__(self, api):
        self.api = api
        self.headers, self.cookies, self.adapters = {"X-Leak": "yes"}, {"c": "1"}, {}

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False

    def get(self, url, **kwargs):
        assert not self.headers and not self.cookies, "a download must carry no credentials"
        assert url.startswith(DOWNLOAD), url
        key = url[len(DOWNLOAD):].split("?")[0]
        self.api.client.calls.append(("download", key))
        return self.api.client.serve(key)


class _SourceApi:
    def __init__(self, client):
        self.client = client
        self.bearer_token = "token"

    def get_download_urls(self, media_key):
        if media_key in self.client.url_errors:
            raise self.client.url_errors[media_key]
        if media_key in self.client.answers:
            return self.client.answers[media_key]
        return {"1": {"5": {"2": {"6": f"{DOWNLOAD}{media_key}?secret=signed"}}}}

    def _new_session(self):
        return _Session(self)

    def find_remote_media_by_hash(self, sha1_hash):
        """The media key when the reference account still holds the content (trashed or not:
        gpmc reads no trash state from the reply), else None."""
        self.client.calls.append(("find", sha1_hash))
        if self.client.find_error:
            raise self.client.find_error
        dedup = replicate.dedup_of_sha1(sha1_hash)
        item = self.client.account.items.get(dedup)
        if dedup in self.client.found_elsewhere:
            return "elsewhere-key"
        return item["k"] if item else None


class SourceClient:
    """The reference account: serves originals."""

    def __init__(self, account):
        self.account = account
        self.api = _SourceApi(self)
        self.calls = []
        self.url_errors = {}
        # media key -> the whole get_download_urls answer to give instead of the
        # documented 1.5.2.6 one; its addresses are download_url(token) and the
        # bytes behind each token are in `served`.
        self.answers = {}
        self.served = {}       # token -> bytes (or an int HTTP status) a download_url(token) address answers
        self.statuses = {}     # media key -> HTTP status to answer
        self.corrupt = set()   # media keys served with flipped bytes
        self.on_download = None
        self.on_chunk = None
        self.find_error = None
        self.found_elsewhere = set()  # dedup keys the reference answers for although its snapshot lacks them

    def serve(self, key):
        if self.on_download:
            self.on_download(key)
        if key in self.statuses:
            return _Response(self.statuses[key], b"")
        if key in self.served:
            served = self.served[key]
            if isinstance(served, int):
                return _Response(served, b"")
            if isinstance(served, tuple):
                # (bytes sent, length declared[, content encoding]): a transfer cut
                # before its end, or one whose declared length counts encoded bytes
                response = _Response(200, served[0], self.on_chunk)
                response.headers["Content-Length"] = str(served[1])
                if len(served) > 2:
                    response.headers["Content-Encoding"] = served[2]
                return response
            return _Response(200, served, self.on_chunk)
        data = self.account.blob_by_key(key)
        if data is None:
            return _Response(404, b"")
        if key in self.corrupt:
            data = bytes(b ^ 1 for b in data)
        return _Response(200, data, self.on_chunk)


class _TargetApi:
    def __init__(self, client):
        self.client = client
        self.bearer_token = "token"

    def _tick(self, name, **detail):
        self.client.calls.append((name, detail))

    def _album(self, ref):
        for group, album in self.client.account.albums.items():
            if ref in (group, album["key"]):
                return group
        raise HTTPError(404)

    def create_album(self, album_name, media_keys):
        self.client.creates += 1
        if self.client.on_album:
            self.client.on_album(self.client.creates, album_name)
        if album_name in self.client.album_errors:
            raise self.client.album_errors[album_name]
        account = self.client.account
        account.counter += 1
        album_id = f"{account.email}-created-{account.counter}"
        account.albums[album_id] = {"title": album_name, "key": album_id, "type": 1, "members": {}, "total": 0}
        self._add(album_id, media_keys)
        self._tick("create_album", title=album_name, keys=list(media_keys))
        late = self.client.error_after_create.get(album_name)
        if late:
            # Google made the album and then answered with an error.
            self.client.error_after_create[album_name] = None if late.once else late
            raise late.error
        return album_id

    def get_library_state(self, sync_token=""):
        self._tick("get_library_state")
        return self._collections_page()

    def get_library_page_init(self, resume_token=""):
        self._tick("get_library_page_init")
        return {"1": {"1": "", "3": []}}

    def _collections_page(self):
        if self.client.library_error:
            raise self.client.library_error
        account = self.client.account
        def record(group, album):
            body = {"5": album["title"], "7": album["total"], "8": album["type"], "14": {"1": album.get("sharing", 1)}}
            if album.get("sharing") == "absent":
                del body["14"]
            return {"1": album["key"], "2": body, "4": {"2": {"3": group}}}
        entries = [record(group, album) for group, album in account.albums.items()]
        return {"1": {"1": "", "3": entries}, "_items": self._rows()}

    def _rows(self):
        """The library's item rows in the shape parse_world hands the bridge: a
        canonical row per item, an album-entry row per album member."""
        account = self.client.account

        def row(media_key, name, dedup, canonical, collection, size, time, trashed=0, locked=0):
            return SimpleNamespace(media_key=media_key, file_name=name, dedup_key=dedup, is_canonical=canonical, collection_id=collection,
                                   size_bytes=size, utc_timestamp=time, is_archived=False, is_favorite=False, trash_timestamp=trashed,
                                   quota_charged_bytes=0, is_locked=bool(locked))

        rows = [row(item["k"], item["n"], dedup, True, "", item["s"], item["t"], item["x"], item.get("l", 0)) for dedup, item in account.items.items()]
        for group, album in account.albums.items():
            for dedup, entry_key in album["members"].items():
                meta = account.items.get(dedup) or account.only.get(dedup) or {"n": dedup, "s": 0, "t": 0}
                rows.append(row(entry_key, meta["n"], dedup, False, group, meta["s"], meta["t"]))
        return rows

    def add_media_to_album(self, album_media_key, media_keys):
        if self.client.add_errors:
            raise self.client.add_errors.pop(0)
        if self.client.album_gone:
            raise HTTPError(404)
        self._tick("add_media_to_album", album=album_media_key, keys=list(media_keys))
        self._add(self._album(album_media_key), media_keys)
        return {}

    def _add(self, album_id, media_keys):
        account = self.client.account
        by_key = {item["k"]: dedup for dedup, item in account.items.items()}
        album = account.albums[album_id]
        for key in media_keys:
            if key not in by_key:
                raise HTTPError(404)
            album["members"][by_key[key]] = f"entry-{album_id}-{by_key[key][:6]}"
        album["total"] = len(album["members"])

    def set_archived(self, dedup_keys, is_archived):
        self._tick("set_archived", keys=list(dedup_keys), value=is_archived)
        if self.client.flag_error:
            raise self.client.flag_error
        if self.client.bad_flag_keys & set(dedup_keys):
            raise HTTPError(400)
        for key in dedup_keys:
            self.client.account.items[key]["a"] = int(is_archived)
        return {}

    def set_favorite(self, dedup_key, is_favorite):
        self._tick("set_favorite", key=dedup_key, value=is_favorite)
        if dedup_key in self.client.bad_flag_keys:
            raise HTTPError(400)
        self.client.account.items[dedup_key]["f"] = int(is_favorite)
        return {}

    def move_remote_media_to_trash(self, dedup_keys):
        self._tick("trash", keys=list(dedup_keys))
        for key in dedup_keys:
            self.client.account.items[key]["x"] = 1
        return {}


class TargetClient:
    """The account being brought in line: takes uploads, album and flag calls."""

    def __init__(self, account, work_dir=None):
        self.account = account
        self.api = _TargetApi(self)
        self.calls = []
        self.upload_calls = []
        self.failing = {}      # file name -> reason logged like gpmc does
        self.raising = {}      # file name -> exception raised out of upload()
        self.existing = set()  # file names reported as already there
        self.on_upload = None
        self.on_album = None
        self.album_errors = {}
        self.add_errors = []          # raised by the next add_media_to_album calls, in order
        self.error_after_create = {}  # album title -> LateError
        self.library_error = None
        self.album_gone = False
        self.flag_error = None
        self.bad_flag_keys = set()  # keys a flag call refuses with a 400 (alone or inside a batch)
        self.creates = 0
        self.mtimes = {}
        self.lock = threading.Lock()

    def upload(self, target, progress_callback=None, **kwargs):
        with self.lock:
            self.upload_calls.append(dict(kwargs, target=target))
        results = {}
        for path, options in target.items():
            path = Path(path)
            name = options["filename"]
            posix = path.absolute().as_posix()
            if self.on_upload:
                self.on_upload(name, path)
            if name in self.raising:
                raise self.raising[name]
            if name in self.failing:
                logging.getLogger().error(f"Error uploading file {posix}: {self.failing[name]}")
                progress_callback({"phase": "error", "path": posix})
                continue
            data = path.read_bytes()
            dedup = replicate.dedup_of_sha1(hashlib.sha1(data).digest())
            self.mtimes[name] = int(path.stat().st_mtime * 1000)
            if dedup in self.account.items or name in self.existing:
                progress_callback({"phase": "skipped", "path": posix})
                self.account.items.setdefault(dedup, self._new(dedup, name, data, path))
                results[posix] = self.account.items[dedup]["k"]
                continue
            self.account.items[dedup] = self._new(dedup, name, data, path)
            self.account.data[dedup] = data
            self.calls.append(("upload", name))
            results[posix] = self.account.items[dedup]["k"]
        return results

    def _new(self, dedup, name, data, path):
        self.account.counter += 1
        return {"k": f"{self.account.email}-mk-{self.account.counter}", "n": name, "s": len(data), "t": int(path.stat().st_mtime * 1000),
                "a": 0, "f": 0, "x": 0, "q": 0}


def parse_world(raw):
    """Stand-in for gpmc's parse_db_update over the fake pages."""
    return "", "", list(raw.get("_items", [])), []


class LateError:
    """An error answered after the work was done; `once` clears it after the first time."""

    def __init__(self, error, once=True):
        self.error, self.once = error, once


def wait_for(event, seconds=5):
    if not event.wait(seconds):
        raise AssertionError("timed out waiting: the phases did not overlap as expected")


def sleep_a_little():
    time.sleep(0.01)
