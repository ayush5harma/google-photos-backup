"""A stand-in for gpmc 0.9.0 with exactly the surface Bridge/gpmc_bridge.py uses.

It never touches the network. What it does is decided by a JSON scenario, and
what Google "holds" lives in a ledger file, so a sequence of bridge processes
(one per batch, as the app runs them) sees one consistent account.

Where the scenario comes from: the file named by $FAKE_GPMC_SCENARIO, else
`fake_gpmc_scenario.json` in the folder that holds the `site-packages` this
package was imported from (the app passes the bridge no environment of its
own, so a run of the app finds the scenario this way). No file means the
defaults: everything succeeds.

Scenario keys (all optional):
  "ledger": "/abs/ledger.json"   where uploads are kept; default beside the scenario
  "auth": "ok" | "refuse" | "network" | "rate_limit" | "no_token"
  "auth_rate_limit_first": N     the first N sign-ins (across processes) answer 429
  "rate_limit_first": N          the first N file uploads answer 429
  "fail": {"IMG_3.JPG": "413 Client Error: Request Entity Too Large for url: ..."}
                                 these file names always fail with that text
  "flaky": {"IMG_4.JPG": {"times": 2, "error": "503" | "reset" | "timeout"}}
                                 these fail the first N attempts, then upload
  "fail_first": N                the first N new files fail with "fail_message"
                                 (default a 400), whatever their names
  "flaky_first": {"times": N, "error": "503"}   the first N new files fail
                                 retryably, whatever their names
  "album_error": "500 Server Error: ..."   album calls raise this
  "dead_media_keys": ["<key>"]   an album call carrying any of these keys
                                 answers 404, as Google does for a key it
                                 no longer has
  "delay": 0.2                   seconds each file takes (to test Stop)
  "account_delay": {"<email>": 2.0}   seconds each file takes for that
                                 account instead of "delay" (one slow account)
  "refuse_accounts": ["<email>"] sign-ins for these accounts answer 403
  "network": {...}               a simulated link, for measuring throughput;
                                 every key optional, seconds and MB/s:
      "startup"      importing gpmc (once per bridge process)
      "auth"         Google's answer to a sign-in (once per client, cached
                     like gpmc's bearer token)
      "rtt"          every call's round trip
      "handshake"    opening a connection (TCP + TLS), paid by every call
                     made on a session that has not connected yet
      "commit"       Google's extra time to commit an upload
      "link_mb_s"    the uplink, shared by every upload in the process
      "stream_mb_s"  the most one connection carries
  "refuse_batch_commits": true   a commit of several uploads in one call (the
                                 bridge's batch) answers 500, so the bridge
                                 must fall back to one commit per file
  "per_account": true            each account (the credential's Email) holds
                                 its own media and albums, as separate Google
                                 accounts do, under "accounts" in the ledger

  "page_size": N                 library sync pages of N rows (default 50)
  "entry_collection": "album_id" | "key"   which of an album's two ids its
                                 entries carry as collection_id (default
                                 album_id; the real one is not measured)
  "library_error": {"page": N, "status": "429"}   the library read answers
                                 that status from page N on
  "download_error": "429" | "403" | "corrupt" | "reset"   a download answers
                                 429 or 403, serves flipped bytes, or drops
  "download_layout": {"<file name>": "video" | "remix" | "wrong_only" | "none"}
                                 where that item's original is in the
                                 get_download_urls answer. "video": no 1.5.2.6,
                                 the original at 1.5.3.5. "remix": 1.5.2.6 serves
                                 other bytes and the right ones are at 1.5.2.5.
                                 "wrong_only": the only address serves other
                                 bytes. "none": no address at all. Which of
                                 these a real video or edited photo has is not
                                 measured; these are shapes to test against.

Replicate (docs/REPLICATE.md) reads and changes what an account holds, so each
account's space also keeps, beside "media" and "albums":
  "items": {"<sha1 hex>": {"name", "size", "time" (ms), "archived", "favourite", "trash",
                           "quota", "data" (base64 of the bytes, what a download serves)}}
  "only": {"<entry key>": {"sha1", "name", "size", "time", "data"}}   items that exist
                           only inside an album (someone else's photo in a shared album);
                           the album lists them in "only": [entry key]
A library read walks canonical rows (every item), then one entry row per album
member, and sends the collection list (title, total, type) on the last page.

Like gpmc 0.9.0, every call goes through `with self.api._new_session() as s:`
and a session's close() ends its connection, so the bridge's kept sessions
change what a run costs here exactly as they would against Google.

Ledger (JSON, written under an exclusive file lock):
  {"media": {"<sha1 hex>": "<media key>"},
   "counters": {"uploads": n, "auth": n, "<file name>": attempts,
                "commit_calls": n, "batched_items": n},   every commit call, single or
                                 batched, and the items the batched ones carried
   "uploads": [{"filename", "sha1", "status": "uploaded" | "existing" | "failed", "message"?,
                "account", "saver", "use_quota", "quality", "model", "pid", "connections"}],
   "albums": {"<album id>": {"name", "media_keys": [...]}},
   "accounts": {"<email>": {"media": {...}, "albums": {...}}}}   with "per_account"
  An uploaded entry carries what gpmc 0.9.0 would commit: the flags the bridge
  passed, and the quality and device model Client._upload_file derives from
  them ("original" / "Pixel XL" is the free path). "connections" counts the
  connections the process had opened by then. Every entry records the account,
  so a test can prove each account goes up as Original quality.
"""

from __future__ import annotations

import base64
import contextlib
import hashlib
import json
import logging
import os
import threading
import time
import urllib.parse
from collections.abc import Callable, Iterator
from pathlib import Path
from typing import Any

SCENARIO_ENV = "FAKE_GPMC_SCENARIO"
AUTH_URL = "https://android.googleapis.com/auth"
UPLOAD_URL = "https://photos.googleapis.com/data/upload/uploadmedia/interactive"
COMMIT_URL = "https://photosdata-pa.googleapis.com/6439526531001121323/16538846908252377752"
ALBUM_URL = "https://photosdata-pa.googleapis.com/6439526531001121323/484917746253879292"
DOWNLOAD_URL = "https://lh3.googleusercontent.com/fake/"
MB = 1024 * 1024

_logger = logging.getLogger("gpmc")
_lock = threading.Lock()


class HTTPError(Exception):
    """Worded and shaped like requests.HTTPError: the status is on .response."""

    def __init__(self, status: int, reason: str, url: str) -> None:
        kind = "Client" if status < 500 else "Server"
        super().__init__(f"{status} {kind} Error: {reason} for url: {url}")
        self.response = type("Response", (), {"status_code": status})()


class ConnectionError(OSError):  # noqa: A001 - named like requests' so the bridge sees a network error
    pass


class Timeout(OSError):
    pass


def _scenario_path() -> Path:
    if os.environ.get(SCENARIO_ENV):
        return Path(os.environ[SCENARIO_ENV])
    # <runtime>/site-packages/gpmc/__init__.py -> <runtime>/fake_gpmc_scenario.json
    return Path(__file__).absolute().parents[2] / "fake_gpmc_scenario.json"


def _scenario() -> dict[str, Any]:
    path = _scenario_path()
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return {}


def _network() -> dict[str, float]:
    return _scenario().get("network") or {}


def _ledger_path(scenario: dict[str, Any]) -> Path:
    return Path(scenario.get("ledger") or _scenario_path().with_name("fake_gpmc_ledger.json"))


@contextlib.contextmanager
def _process_lock(path: Path) -> Iterator[None]:
    # 2026-10-15: A separate byte lock survives ledger truncation on Windows.
    with open(str(path) + ".lock", "a+b") as handle:
        if os.name == "nt":
            import msvcrt
            handle.write(b"0")
            handle.flush()
            handle.seek(0)
            msvcrt.locking(handle.fileno(), msvcrt.LK_LOCK, 1)
            try:
                yield
            finally:
                handle.seek(0)
                msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
        else:
            import fcntl
            fcntl.flock(handle, fcntl.LOCK_EX)
            yield


@contextlib.contextmanager
def _ledger(scenario: dict[str, Any]) -> Iterator[dict[str, Any]]:
    """The ledger, locked against other threads and other bridge processes."""
    path = _ledger_path(scenario)
    path.parent.mkdir(parents=True, exist_ok=True)
    with _lock, _process_lock(path), open(path, "a+", encoding="utf-8") as handle:
        handle.seek(0)
        text = handle.read()
        data = json.loads(text) if text.strip() else {}
        for key in ("media", "counters", "albums", "items", "only"):
            data.setdefault(key, {})
        data.setdefault("uploads", [])
        try:
            yield data
        finally:
            # Also when the body raised: a refused attempt still counts.
            handle.seek(0)
            handle.truncate()
            json.dump(data, handle, indent=1, sort_keys=True)
            handle.flush()


def _email(auth_data: str) -> str:
    """The Email field of an auth_data string."""
    for pair in auth_data.split("&"):
        name, _, value = pair.partition("=")
        if name == "Email":
            return urllib.parse.unquote_plus(value)
    return ""


def _space(data: dict[str, Any], scenario: dict[str, Any], account: str) -> dict[str, Any]:
    """Where this account's media and albums live: the ledger itself, or with
    "per_account" a Google account of its own."""
    if not scenario.get("per_account"):
        return data
    space = data.setdefault("accounts", {}).setdefault(account or "unknown", {})
    for key in ("media", "albums", "items", "only"):
        space.setdefault(key, {})
    return space


def _count(data: dict[str, Any], key: str) -> int:
    """Increments a counter and returns its new value."""
    data["counters"][key] = data["counters"].get(key, 0) + 1
    return data["counters"][key]


def _error(kind: str, url: str) -> Exception:
    if kind == "reset":
        return ConnectionError("('Connection aborted.', ConnectionResetError(54, 'Connection reset by peer'))")
    if kind == "timeout":
        return Timeout("HTTPSConnectionPool(host='photos.googleapis.com', port=443): Read timed out. (read timeout=60)")
    status = int(kind)
    reasons = {403: "Forbidden", 404: "Not Found", 408: "Request Timeout", 429: "Too Many Requests", 500: "Internal Server Error", 503: "Service Unavailable"}
    return HTTPError(status, reasons.get(status, "Error"), url)


class _Link:
    """The uplink every upload in this process shares, first come first
    served in 256 KB slices, each connection held to its own top speed."""

    SLICE = 256 * 1024

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._free_at = 0.0

    def send(self, size: int, link_rate: float, stream_rate: float) -> None:
        left = size
        while left > 0:
            part = min(self.SLICE, left)
            now = time.monotonic()
            with self._lock:
                start = max(now, self._free_at)
                self._free_at = start + part / link_rate
                link_done = self._free_at
            done = max(link_done, now + part / stream_rate)
            time.sleep(max(0.0, done - time.monotonic()))
            left -= part


_LINK = _Link()
_connections = [0]
# Not _lock: the ledger holds that one, and an upload's entry reads this.
_connections_lock = threading.Lock()


def _opened() -> int:
    with _connections_lock:
        _connections[0] += 1
        return _connections[0]


def _connections_so_far() -> int:
    with _connections_lock:
        return _connections[0]


class Session:
    """Shaped like the requests.Session gpmc's Api._new_session returns."""

    def __init__(self, api: "Api") -> None:
        self.api = api
        self.cookies: dict[str, str] = {}
        self.headers: dict[str, str] = {}
        self.adapters: dict[str, Any] = {}
        self.verify = True
        self.trust_env = True
        self.connected = False

    def __enter__(self) -> "Session":
        return self

    def __exit__(self, *exc: Any) -> bool:
        self.close()
        return False

    def close(self) -> None:
        self.connected = False

    def post(self, url: str, headers: dict[str, str] | None = None, data: bytes = b"", timeout: float = 60) -> "_Response":
        """The one raw call the bridge makes itself: a commit of several
        uploads (PhotosCreateMediaItems with field 1 repeated). Answered as
        Google does, one result per item in order, the token echoed."""
        if url != COMMIT_URL:
            raise AssertionError(f"unexpected POST to {url}")
        self.call(server=float(_network().get("commit", 0)))
        body, _ = decode_message(data)
        scenario = _scenario()
        with _ledger(scenario) as ledger:
            _count(ledger, "commit_calls")
            ledger["counters"]["batched_items"] = ledger["counters"].get("batched_items", 0) + len(body["1"])
        if scenario.get("refuse_batch_commits"):
            return _Response(500, b"")
        results = [{"1": item["1"], "2": 0, "3": {"1": self.api.media_key(bytes.fromhex(item["3"]["hex"]))}} for item in body["1"]]
        return _Response(200, encode_message({"1": results}, None))

    def get(self, url: str, headers: dict[str, str] | None = None, stream: bool = False, allow_redirects: bool = True,
            timeout: Any = 60) -> "_DownloadResponse":
        """A signed original download, answered from what the accounts hold.

        Like Google's, it needs no credential: the key in the URL is all it
        has. Anything but the fake's own host is a test bug, never served."""
        if not url.startswith(DOWNLOAD_URL):
            raise AssertionError(f"unexpected GET to {url}")
        self.call()
        scenario = _scenario()
        failure = scenario.get("download_error")
        if failure == "reset":
            raise ConnectionError(f"('Connection aborted.', ConnectionResetError(54, 'reset')) for url: {url}")
        if failure in ("429", "403"):
            return _DownloadResponse(int(failure), b"")
        media_key, _, variant = url[len(DOWNLOAD_URL):].partition("=")
        with _ledger(scenario) as data:
            blob = _blob_of(data, media_key)
        if blob is None:
            return _DownloadResponse(404, b"")
        if failure == "corrupt" or variant == "dx":
            blob = bytes(byte ^ 1 for byte in blob)
        return _DownloadResponse(200, blob)

    def call(self, upload_bytes: int = 0, server: float = 0.0) -> None:
        """One request on this session's connection, timed by the scenario."""
        net = _network()
        if not self.connected:
            _opened()
            self.connected = True
            time.sleep(float(net.get("handshake", 0)))
        time.sleep(float(net.get("rtt", 0)) + server)
        if upload_bytes and net.get("link_mb_s"):
            link = float(net["link_mb_s"]) * MB
            _LINK.send(upload_bytes, link, float(net.get("stream_mb_s", net["link_mb_s"])) * MB)


if _network().get("startup"):
    # What importing gpmc, requests, rich and blackboxprotobuf costs.
    time.sleep(float(_network()["startup"]))


class _Response:
    """Shaped like the requests.Response the bridge reads from a commit."""

    def __init__(self, status: int, content: bytes) -> None:
        self.status_code, self.content = status, content

    def raise_for_status(self) -> None:
        if self.status_code >= 400:
            raise _error(str(self.status_code), COMMIT_URL)


class _DownloadResponse:
    """Shaped like the streamed requests.Response the bridge downloads with."""

    def __init__(self, status: int, content: bytes) -> None:
        self.status_code, self.content, self.headers = status, content, {}
        self.closed = False

    def iter_content(self, size: int) -> Iterator[bytes]:
        for start in range(0, len(self.content), size):
            yield self.content[start:start + size]

    def close(self) -> None:
        self.closed = True


def _spaces(data: dict[str, Any]) -> list[dict[str, Any]]:
    return [data, *data.get("accounts", {}).values()]


def _download_layout(media_key: str, account: str) -> str | None:
    """The scenario's "download_layout" for the file name behind a media key."""
    layouts = _scenario().get("download_layout")
    if not layouts:
        return None
    scenario = _scenario()
    with _ledger(scenario) as data:
        for space in _spaces(data):
            for sha1, key in space.get("media", {}).items():
                if key == media_key and sha1 in space.get("items", {}):
                    return layouts.get(space["items"][sha1]["name"])
            entry = space.get("only", {}).get(media_key)
            if entry:
                return layouts.get(entry["name"])
    return None


def _blob_of(data: dict[str, Any], media_key: str) -> bytes | None:
    for space in _spaces(data):
        for sha1, key in space.get("media", {}).items():
            if key == media_key and sha1 in space.get("items", {}):
                return base64.b64decode(space["items"][sha1]["data"])
        entry = space.get("only", {}).get(media_key)
        if entry:
            return base64.b64decode(entry["data"])
    return None


# gpmc.api's protobuf surface, with JSON standing in for protobuf: the bridge
# encodes a batched commit through these, found beside Api as in gpmc.api.
message_types = type("message_types", (), {"COMMIT_UPLOAD": {}})


def _plain(value: Any) -> Any:
    if isinstance(value, (bytes, bytearray)):
        return {"hex": bytes(value).hex()}
    if isinstance(value, dict):
        return {key: _plain(item) for key, item in value.items()}
    if isinstance(value, list):
        return [_plain(item) for item in value]
    return value


def encode_message(value: Any, typedef: Any) -> bytes:
    return json.dumps(_plain(value)).encode()


def decode_message(buf: bytes, typedef: Any = None) -> tuple[Any, Any]:
    return json.loads(buf), typedef


class Api:
    def __init__(self, auth_data: str) -> None:
        self.auth_data = auth_data
        self.account = _email(auth_data)
        self.model = "Pixel XL"
        self.make = "Google"
        self.android_api_version = 28
        self.language = "en_US"
        self.user_agent = "com.google.android.apps.photos (fake)"
        self.timeout = 60
        self._token: str | None = None

    def _new_session(self) -> Session:
        return Session(self)

    def media_key(self, sha1_hash: bytes) -> str:
        if _scenario().get("per_account"):
            # A key of the account's own: one item in two accounts has two keys.
            return "fake-" + hashlib.sha1((self.account + sha1_hash.hex()).encode()).hexdigest()[:24]
        return f"fake-{sha1_hash.hex()[:24]}"

    @property
    def bearer_token(self) -> str:
        # gpmc keeps the token until it expires, so a client signs in once.
        if self._token:
            return self._token
        scenario = _scenario()
        auth = scenario.get("auth", "ok")
        with _ledger(scenario) as data:
            attempt = _count(data, "auth")
        with self._new_session() as session:
            session.call(server=float(_network().get("auth", 0)))
        if attempt <= scenario.get("auth_rate_limit_first", 0) or auth == "rate_limit":
            raise _error("429", AUTH_URL)
        if auth == "refuse" or self.account in scenario.get("refuse_accounts", []):
            raise _error("403", AUTH_URL)
        if auth == "network":
            raise ConnectionError("HTTPSConnectionPool(host='android.googleapis.com', port=443): Max retries exceeded")
        if auth == "no_token":
            raise RuntimeError("Auth response does not contain bearer token")
        self._token = "fake-bearer"
        return self._token

    def add_media_to_album(self, album_media_key: str, media_keys: list[str]) -> dict:
        # gpmc 0.9.0 appends to an existing album here, not on Client.
        with self._new_session() as session:
            session.call()
        _album(media_keys, album_id=album_media_key, account=self.account)
        return {}

    def create_album(self, album_name: str, media_keys: list[str]) -> str:
        with self._new_session() as session:
            session.call()
        return _album(media_keys, name=album_name, account=self.account)

    def get_download_urls(self, media_key: str) -> dict:
        # Read-only, as the bridge uses it to tell a dead key from a refusing
        # album: a key in dead_media_keys answers 404 like an album call.
        with self._new_session() as session:
            session.call()
        if media_key in _scenario().get("dead_media_keys", []):
            raise _error("404", "https://photosdata-pa.googleapis.com/$rpc/PhotosPrepareDownload")
        layout = _download_layout(media_key, self.account)
        right, wrong = f"{DOWNLOAD_URL}{media_key}=d", f"{DOWNLOAD_URL}{media_key}=dx"
        if layout == "video":
            return {"1": {"5": {"2": {"1": "not an address"}, "3": {"5": right}}}}
        if layout == "remix":
            return {"1": {"5": {"2": {"6": wrong, "5": right}}}}
        if layout == "wrong_only":
            return {"1": {"5": {"2": {"5": wrong}}}}
        if layout == "none":
            return {"1": {"5": {"1": "not an address"}}}
        return {"1": {"5": {"2": {"6": right}}}}

    def get_library_state(self, sync_token: str = "") -> dict:
        with self._new_session() as session:
            session.call()
        return self._library_page(0)

    def get_library_page_init(self, resume_token: str = "") -> dict:
        with self._new_session() as session:
            session.call()
        return self._library_page(int(resume_token.removeprefix("page-")))

    def _library_page(self, number: int) -> dict:
        scenario = _scenario()
        failure = scenario.get("library_error")
        if failure and number >= failure.get("page", 0):
            raise _error(str(failure.get("status", "500")), "https://photosdata-pa.googleapis.com/6439526531001121323/18047484249733410717")
        with _ledger(scenario) as data:
            space = _space(data, scenario, self.account)
            media_rows, collections = _library_rows(space, scenario)
        size = int(scenario.get("page_size", 50))
        pages = max(1, -(-len(media_rows) // size))
        number = min(number, pages - 1)
        root: dict[str, Any] = {"1": f"page-{number + 1}" if number + 1 < pages else "", "2": media_rows[number * size:(number + 1) * size], "6": "sync"}
        if number == pages - 1:
            root["3"] = collections
        return {"1": root}

    def set_archived(self, dedup_keys: list[str], is_archived: bool) -> dict:
        return self._flag(dedup_keys, "archived", is_archived)

    def set_favorite(self, dedup_key: str, is_favorite: bool) -> dict:
        return self._flag([dedup_key], "favourite", is_favorite)

    def move_remote_media_to_trash(self, dedup_keys: list[str]) -> dict:
        return self._flag(dedup_keys, "trash", int(time.time() * 1000))

    def _flag(self, dedup_keys: list[str], name: str, value: Any) -> dict:
        with self._new_session() as session:
            session.call()
        scenario = _scenario()
        if scenario.get("flag_error"):
            raise _error(str(scenario["flag_error"]), "https://photosdata-pa.googleapis.com/6439526531001121323/6715446385130606868")
        with _ledger(scenario) as data:
            _count(data, "flag_calls")
            items = _space(data, scenario, self.account)["items"]
            for key in dedup_keys:
                sha1 = base64.urlsafe_b64decode(key + "=" * (-len(key) % 4)).hex()
                if sha1 in items:
                    items[sha1][name] = int(value) if name != "trash" else value
        return {}

    def find_remote_media_by_hash(self, sha1_hash: bytes) -> str | None:
        with self._new_session() as session:
            session.call()
        scenario = _scenario()
        with _ledger(scenario) as data:
            return _space(data, scenario, self.account)["media"].get(sha1_hash.hex())

    def get_upload_token(self, sha_hash_b64: str, file_size: int) -> str:
        with self._new_session() as session:
            session.call()
        return f"upload-{sha_hash_b64}"

    def upload_file(self, file: Path, upload_token: str) -> dict:
        with self._new_session() as session:
            session.call(upload_bytes=Path(file).stat().st_size)
        return {"1": upload_token}

    def commit_upload(self, upload_response_decoded: dict, file_name: str, sha1_hash: bytes,
                      quality: str = "original", model: str | None = None, upload_timestamp: int | None = None) -> str:
        with self._new_session() as session:
            session.call(server=float(_network().get("commit", 0)))
        with _ledger(_scenario()) as data:
            _count(data, "commit_calls")
        return self.media_key(sha1_hash)


def _sha1(path: Path) -> str:
    digest = hashlib.sha1()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(MB), b""):
            digest.update(chunk)
    return digest.hexdigest()


class Client:
    def __init__(self, auth_data: str = "", proxy: str = "", language: str = "", timeout: int = 60, log_level: str = "INFO") -> None:
        if "Token=" not in auth_data:
            raise ValueError("auth_data has no Token field")
        self.timeout = timeout
        self.language = language
        self.api = Api(auth_data)
        self.account = self.api.account

    def upload(
        self,
        target: dict[Path, dict[str, Any]],
        album_name: str | None = None,
        use_quota: bool = False,
        saver: bool = False,
        threads: int = 1,
        force_upload: bool = False,
        progress_callback: Callable[[dict[str, Any]], None] | None = None,
        **_ignored: Any,
    ) -> dict[str, str]:
        results: dict[str, str] = {}
        for path, options in target.items():
            path = Path(path)
            filename = options.get("filename") or path.name
            try:
                results.update(self._upload_file(path, filename, force_upload, saver, use_quota, progress_callback))
            except Exception as error:
                # gpmc 0.9.0 reports a failed file only like this: a progress
                # event with phase "error" and one logged line.
                if progress_callback:
                    progress_callback(self._event("error", path, filename, 0))
                _logger.error(f"Error uploading file {path}: {error}")
                with _ledger(_scenario()) as data:
                    data["uploads"].append({"filename": filename, "status": "failed", "message": str(error),
                                            "account": self.account, "saver": saver, "use_quota": use_quota})
        return results

    def _upload_file(self, path: Path, filename: str, force: bool, saver: bool, use_quota: bool,
                     progress: Callable[[dict[str, Any]], None] | None) -> dict[str, str]:
        tags = {"account": self.account, "saver": saver, "use_quota": use_quota}
        scenario = _scenario()
        report = (lambda phase, done: progress(self._event(phase, path, filename, done))) if progress else (lambda *_: None)
        size = path.stat().st_size
        sha1 = _sha1(path)
        report("hashing", size)
        delay = scenario.get("account_delay", {}).get(self.account, scenario.get("delay"))
        if delay:
            time.sleep(float(delay))

        if not force:
            report("checking", 0)
            if key := self.api.find_remote_media_by_hash(bytes.fromhex(sha1)):
                with _ledger(scenario) as data:
                    data["uploads"].append({"filename": filename, "sha1": sha1, "status": "existing", **tags})
                report("skipped", size)
                return {path.absolute().as_posix(): key}
        with _ledger(scenario) as data:
            if _count(data, "uploads") <= scenario.get("rate_limit_first", 0):
                raise _error("429", UPLOAD_URL)
            if filename in scenario.get("fail", {}):
                raise RuntimeError(scenario["fail"][filename])
            flaky = scenario.get("flaky", {}).get(filename)
            if flaky and _count(data, filename) <= flaky.get("times", 1):
                raise _error(str(flaky.get("error", "503")), COMMIT_URL)
            # By position rather than name, for runs over a real library whose
            # file names the harness never sees.
            if _count(data, "fail_first") <= scenario.get("fail_first", 0):
                raise RuntimeError(scenario.get("fail_message", "400 Client Error: Bad Request for url: " + COMMIT_URL))
            flaky_first = scenario.get("flaky_first", {})
            if _count(data, "flaky_first") <= flaky_first.get("times", 0):
                raise _error(str(flaky_first.get("error", "503")), COMMIT_URL)

        token = self.api.get_upload_token(sha1, size)
        report("uploading", 0)
        uploaded = self.api.upload_file(path, token)
        report("uploading", size)
        report("finalizing", size)
        # gpmc 0.9.0's Client._upload_file, word for word in effect: these two
        # flags are all that decide the quality and model of the commit.
        model, quality = "Pixel XL", "original"
        if saver:
            quality, model = "saver", "Pixel 2"
        if use_quota:
            model = "Pixel 8"
        media_key = self.api.commit_upload(uploaded, filename, bytes.fromhex(sha1), quality=quality, model=model)
        with _ledger(scenario) as data:
            space = _space(data, scenario, self.account)
            space["media"][sha1] = media_key
            space["items"][sha1] = {"name": filename, "size": size, "time": int(path.stat().st_mtime * 1000), "archived": 0,
                                    "favourite": 0, "trash": 0, "quota": size if use_quota else 0,
                                    "data": base64.b64encode(path.read_bytes()).decode()}
            data["uploads"].append({"filename": filename, "sha1": sha1, "status": "uploaded", **tags,
                                    "quality": quality, "model": model,
                                    "pid": os.getpid(), "connections": _connections_so_far()})
        report("complete", size)
        return {path.absolute().as_posix(): media_key}

    @staticmethod
    def _event(phase: str, path: Path, filename: str, done: int) -> dict[str, Any]:
        total = path.stat().st_size if path.exists() else 0
        return {"version": 1, "type": "progress", "operation": "upload", "phase": phase, "path": path.absolute().as_posix(),
                "filename": filename, "bytes_completed": done, "bytes_total": total}

    def add_to_album(self, media_keys: list[str], album_name: str, show_progress: bool) -> list[str]:
        return [self.api.create_album(album_name, media_keys)]


def _dedup(sha1_hex: str) -> str:
    return base64.urlsafe_b64encode(bytes.fromhex(sha1_hex)).decode().rstrip("=")


def _library_rows(space: dict[str, Any], scenario: dict[str, Any]) -> tuple[list[dict], list[dict]]:
    """The rows a library read returns, in gpmc's decoded shape (the field
    numbers db_update_parser reads), and the collection list."""

    def row(media_key: str, name: str, size: int, when: int, sha1: str, collection: str, canonical: bool,
            archived: int = 0, favourite: int = 0, trash: int = 0, quota: int = 0, locked: int = 0) -> dict:
        return {"1": media_key, "2": {"1": {"1": collection}, "4": name, "5": [] if canonical else [{"1": 27}], "7": when, "10": size,
                                      "21": {"1": _dedup(sha1)}, "16": {"3": trash}, "29": {"1": archived}, "31": {"1": favourite},
                                      "35": {"2": quota}, "39": {"1": locked}}, "5": {"1": 1}}

    rows, collections = [], []
    by_key = {key: sha1 for sha1, key in space["media"].items()}
    for sha1, item in space["items"].items():
        rows.append(row(space["media"][sha1], item["name"], item["size"], item["time"], sha1, "", True,
                        item["archived"], item["favourite"], item["trash"], item["quota"], int(item.get("locked", 0))))
    for album_id, album in space["albums"].items():
        # The collection's own key is the id create_album returns; the album id
        # is the second id every entry may carry instead.
        album_ref = f"aid-{album_id}"
        carried = album_id if scenario.get("entry_collection") == "key" else album_ref
        members = 0
        for key in album["media_keys"]:
            sha1 = by_key.get(key)
            item = space["items"].get(sha1) if sha1 else None
            if item:
                members += 1
                rows.append(row(f"entry-{album_id}-{sha1[:12]}", item["name"], item["size"], item["time"], sha1, carried, False))
        for key in album.get("only", []):
            entry = space["only"][key]
            members += 1
            rows.append(row(key, entry["name"], entry["size"], entry["time"], entry["sha1"], carried, False))
        # 2.14.1 is the record's sharing state: 1 on a private album and 2 on a shared one,
        # as on the real reads of 2026-12-21. Here an album that holds somebody else's
        # photo is the shared one.
        sharing = 2 if album.get("only") else 1
        collections.append({"1": album_id, "2": {"5": album["name"], "7": members, "8": 1, "14": {"1": sharing}},
                            "4": {"2": {"3": album_ref}}})
    return rows, collections


def _album(media_keys: list[str], name: str | None = None, album_id: str | None = None, account: str = "") -> str:
    scenario = _scenario()
    if scenario.get("album_error"):
        raise RuntimeError(scenario["album_error"])
    if set(media_keys) & set(scenario.get("dead_media_keys", [])):
        raise _error("404", ALBUM_URL)
    with _ledger(scenario) as data:
        albums = _space(data, scenario, account)["albums"]
        if album_id is None:
            prefix = f"fake-album-{account}-" if scenario.get("per_account") else "fake-album-"
            album_id = f"{prefix}{len(albums) + 1}"
            albums[album_id] = {"name": name, "media_keys": []}
        album = albums.setdefault(album_id, {"name": name, "media_keys": []})
        album["media_keys"] += [key for key in media_keys if key not in album["media_keys"]]
    return album_id
