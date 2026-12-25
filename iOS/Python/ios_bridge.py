"""The iOS adapter: Replicate's requests, answered inside the app.

The engine is gpmc_bridge.py and replicate.py, copied from ../../Bridge at
build time and not changed here: what the Mac runs as a process of its own,
and Android through android_bridge.py. PythonReplicateBridge.swift calls
initialize() once and then run(), one request at a time, always on the thread
that started the interpreter. It hands run() the request body, the write end of
a pipe for the event lines and the read end of a pipe it writes to for Stop."""
from __future__ import annotations

import contextlib
import io
import json
import logging
import os
import re
import sys
import threading
import time

import gpmc_bridge as bridge

COMMANDS = ("version", *bridge.REPLICATE_COMMANDS)
# The Mac's bridge.log limit (BridgeChild in GPMCBridge.swift).
LOG_LIMIT = 5_000_000

# The rules of Sources/PhotosBackupCore/Redactor.swift, which cannot be called
# from here, and more for what only this log holds: the engine's records and
# tracebacks can quote a request's headers, an auth answer or a signed URL
# whose path alone lets its holder read the file.
_SECRET_NAMES = (r"Token|Auth|oauth_token|EncryptedPasswd|Passwd|access_token|refresh_token|androidId"
                 r"|SID|LSID|SAPISID|APISID|HSID|SSID|NID|upload_id|key|sig")
_REDACTIONS = [(re.compile(pattern), template) for pattern, template in (
    (r"aas_et(?:/|%2F)[A-Za-z0-9._~+/=%-]+", "aas_et/<redacted>"),
    (r"oauth2_4(?:/|%2F)[A-Za-z0-9._~+/=%-]+", "oauth2_4/<redacted>"),
    (r"ya29\.[A-Za-z0-9._~+/=-]+", "ya29.<redacted>"),
    (rf"(?i)\b({_SECRET_NAMES})=(?!<redacted>)[^&\s\"',;]+", r"\1=<redacted>"),
    (rf"(?i)([\"'](?:{_SECRET_NAMES})[\"']\s*:\s*b?[\"'])[^\"']*", r"\1<redacted>"),
    (r"(?i)\bBearer\s+[A-Za-z0-9._~+/=<>-]+", "Bearer <redacted>"),
    (r"(?i)\b((?:set-)?cookie[\"']?\s*:\s*)[^\n]+", r"\1<redacted>"),
    (r"(?i)\b(https?://)(?:[^/\s\"'@]+@)?([^/\s\"'?#]+)[/?#][^\s\"')\]]*", r"\1\2/<redacted>"),
    # urllib3 names a request by its path alone.
    (r"(with url: |after connection broken by [^\n]*?: )/\S+", r"\1<redacted>"),
    (r"(/[^\s\"'?<>]*)\?[^\s\"')\]<]+", r"\1?<redacted>"),
)]
_EMAIL = re.compile(r"([A-Za-z0-9](?:[A-Za-z0-9._+-]|%[0-9A-Fa-f]{2})*?)(?:@|%40)([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})")


def redact(text: str) -> str:
    for pattern, template in _REDACTIONS:
        text = pattern.sub(template, text)
    return _EMAIL.sub(lambda match: f"{match[1][0]}***@{match[2]}", text)


class _Log(logging.Handler):
    """The request's log file, every record redacted as it is written. With no
    file a record is dropped: left to logging's last resort it would go to
    stderr."""

    def __init__(self) -> None:
        super().__init__()
        self.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(name)s: %(message)s"))
        self._file: io.TextIOBase | None = None

    def open(self, path: str) -> None:
        with self.lock:
            if self._file is not None:
                self._file.close()
                self._file = None
            with contextlib.suppress(OSError):
                if os.path.getsize(path) > LOG_LIMIT:
                    os.replace(path, path + ".1")
            # A log that cannot be opened does not stop a request.
            with contextlib.suppress(OSError):
                fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
                self._file = os.fdopen(fd, "a", buffering=1, encoding="utf-8", errors="backslashreplace")

    def write(self, text: str) -> None:
        with self.lock:
            if self._file is not None:
                self._file.write(redact(text) + "\n")

    def emit(self, record: logging.LogRecord) -> None:
        try:
            self.write(self.format(record))
        except Exception:
            self.handleError(record)


_log = _Log()


class _Stdio(io.TextIOBase):
    """What stands in for stdout and stderr: each finished line becomes a log
    record, so it is redacted and lands in the file with the rest."""

    encoding = "utf-8"

    def __init__(self) -> None:
        super().__init__()
        self._pending = ""
        self._mutex = threading.Lock()

    def writable(self) -> bool:
        return True

    def write(self, text: str) -> int:
        with self._mutex:
            *lines, self._pending = (self._pending + text).split("\n")
        for line in lines:
            if line.strip():
                logging.getLogger("stdio").info("%s", line)
        return len(text)


def _install_logging() -> None:
    root = logging.getLogger()
    if _log not in root.handlers:
        # Before gpmc's first client: its basicConfig() is then a no-op, so no
        # handler of its own writes to stdout.
        root.addHandler(_log)
    # The Mac's level. The engine reads why an upload failed, a 429 among them,
    # from gpmc's ERROR records, so logging must stay on (FailureLog).
    root.setLevel(logging.INFO)
    # A handler that fails would otherwise print the record to stderr.
    logging.raiseExceptions = False
    logging.lastResort = None
    logging.captureWarnings(True)


def quieten() -> None:
    """Keep everything Python says inside the log file. CPython 3.13 on iOS
    sends stdout and stderr to the device's system log and has no setting to
    turn that off (3.14 adds one), so they are replaced."""
    _install_logging()
    sys.stdout = sys.stderr = _Stdio()


def _import_gpmc() -> None:
    """gpmc 0.9.0 resets SIGINT at import, for Ctrl+C in a terminal. An app has
    none and its signals are not a library's to change, so exactly that call is
    skipped, as android_bridge.py does (where Python would also raise, off the
    thread that started the interpreter)."""
    import importlib.metadata
    import signal

    if importlib.metadata.version("gpmc") != "0.9.0":
        raise RuntimeError("Recheck iOS signal compatibility for this gpmc version")
    original = signal.signal

    def ios_signal(number, handler):
        caller = sys._getframe(1).f_globals.get("__name__")
        if caller == "gpmc.client" and number == signal.SIGINT and handler == signal.SIG_DFL:
            return signal.getsignal(number)
        return original(number, handler)

    signal.signal = ios_signal
    try:
        import gpmc  # noqa: F401
    finally:
        signal.signal = original


def initialize(log_path: str) -> None:
    """Once per process: silence, then load everything a request can need, so a
    build that left something out fails here and not part-way through a run."""
    quieten()
    _log.open(log_path)
    # For the engine's threads: a secondary thread on iOS has 512 KB of stack
    # unless asked for more, and running out ends the app, not the request.
    threading.stack_size(4 << 20)
    try:
        _import_gpmc()
        import gpmc.api  # noqa: F401
        bridge._replicate()
    except BaseException:
        logging.getLogger(__name__).exception("the engine did not start")
        raise


class _Cancellation:
    """Stop, as a byte the app writes into the request's cancel pipe. Reading
    it needs no call into Python from the app's side, which would have to wait
    for the interpreter."""

    def __init__(self, fd: int) -> None:
        os.set_blocking(fd, False)
        self._fd: int | None = fd
        self._cancelled = False

    def get(self) -> bool:
        if not self._cancelled and self._fd is not None:
            try:
                if os.read(self._fd, 1):
                    self._cancelled = True
            except BlockingIOError:
                pass
        return self._cancelled

    def done(self) -> None:
        """The request is over and its pipe may be gone."""
        self._fd = None


class _CancelSignal(bridge.StopSignal):
    """The app's Stop stands for SIGTERM, which the bridge sees at once.
    `requested` reads the pipe itself, so a check before the next trash or
    album batch does not wait for an event: progress events are throttled, and
    a pending Stop would let those batches through. request() keeps its own
    record of having raised, so that reading the pipe cannot make it think it
    already has. (android_bridge.py does the same with its flag.)"""

    def __init__(self, cancellation: _Cancellation) -> None:
        self._cancellation = cancellation
        self._raised = False
        super().__init__()

    @property
    def requested(self) -> bool:
        return self._raised or self._cancellation.get()

    @requested.setter
    def requested(self, value: bool) -> None:
        self._raised = value

    def request(self) -> None:
        if self._raised:
            return
        self._raised = True
        if not self._critical:
            raise bridge.StopRequested


def _stop_uploads_in_flight(client, cancellation: _Cancellation):
    """The Mac's bridge process is ended, its uploads with it. Here an upload
    would run on after Stop, so it is ended at its next progress report before
    the commit (gpmc 0.9.0 catches only Exception there).

    Returns what takes the watch off again. The watch holds the client through
    the client's own upload method; left on, the two kept each other alive,
    and the master token with them, until a cycle collection (measured with a
    weak reference to a real gpmc client after run() had returned)."""
    upload = getattr(client, "upload", None)
    if upload is None:
        return lambda: None
    own = vars(client).get("upload", _ABSENT)

    def watched(*args, progress_callback=None, **kwargs):
        def report(event):
            if cancellation.get() and event.get("phase") not in ("complete", "skipped"):
                raise bridge.StopRequested
            if progress_callback:
                progress_callback(event)
        return upload(*args, progress_callback=report, **kwargs)

    client.upload = watched

    def unwatch():
        if own is _ABSENT:
            vars(client).pop("upload", None)
        else:
            client.upload = own
    return unwatch


_ABSENT = object()


def _write_line(fd: int, event: dict) -> None:
    data = (json.dumps(event, separators=(",", ":")) + "\n").encode()
    while data:
        data = data[os.write(fd, data):]


def _answer(request: dict, gate, cancellation: _Cancellation, factory) -> int:
    stop = _CancelSignal(cancellation)
    stopped = threading.Event()
    request_thread = threading.current_thread()

    def emit(event):
        # After a Stop, the next event from a worker thread ends that thread's
        # work; the request's own thread still reports the closing "stopped".
        if stopped.is_set() and threading.current_thread() is not request_thread:
            raise bridge.StopRequested
        # Confirmations reach the app before the cancel is acted on. A terminal
        # event is the request's answer, which a Stop can no longer change.
        gate.emit(event)
        if cancellation.get() and event["type"] not in bridge.TERMINAL_EVENTS:
            try:
                stop.request()
            except bridge.StopRequested:
                stopped.set()
                raise

    if cancellation.get():
        gate.emit(bridge._event("stopped"))
        return bridge.EXIT_STOPPED
    return bridge.run(request, emit, client_factory=factory, stop=stop)


def run(request: str, events_fd: int, cancel_fd: int, log_path: str, client_factory=None) -> int:
    """One request. Its events go to events_fd as the JSON lines a bridge
    process writes, and the status returned is the one that process would have
    exited with. A byte on cancel_fd stands for SIGTERM. Never raises, and
    returns only once the request's threads have ended."""
    _install_logging()
    _log.open(log_path)
    # Nothing is written after the terminal event, or once the request is over
    # and the descriptor may be somebody else's.
    gate = bridge._Gate(lambda event: _write_line(events_fd, event))
    cancellation = None

    def refuse(message: str) -> int:
        gate.emit(bridge._event("fatal", kind="request", message=message))
        return bridge.EXIT_REQUEST

    unwatch = []

    def factory(auth_data, timeout):
        client = (client_factory or bridge.default_client_factory)(auth_data, timeout)
        unwatch.append(_stop_uploads_in_flight(client, cancellation))
        return client

    try:
        cancellation = _Cancellation(cancel_fd)
        try:
            body = json.loads(request)
        except ValueError:
            # The parser's own message can quote the body, credentials and all.
            return refuse("the request is not JSON")
        command = body.get("command") if isinstance(body, dict) else None
        if command not in COMMANDS:
            return refuse(f"the iOS app answers only {', '.join(COMMANDS)}")
        _log.write(f"--- {time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} {command}")
        return _answer(body, gate, cancellation, factory)
    except BrokenPipeError:
        return bridge.EXIT_STOPPED
    except BaseException:
        logging.getLogger(__name__).exception("the engine failed")
        return bridge.EXIT_INTERNAL
    finally:
        # The engine's threads share the app's process. One still running after
        # this call would overlap a backup, or a signed-out account.
        for thread in threading.enumerate():
            if thread.name.startswith("replicate-"):
                thread.join()
        # Only now: an upload still running above needed its watch.
        while unwatch:
            unwatch.pop()()
        gate.close()
        if cancellation is not None:
            cancellation.done()
