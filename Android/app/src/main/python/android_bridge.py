"""Android adapter. The upload engine is sourced directly from ../../Bridge by Gradle."""
import json
import logging
import threading
import gpmc_bridge as bridge
# Never write auth responses, cookies or local file names to Android logcat.
logging.disable(logging.CRITICAL)


class _CancelSignal(bridge.StopSignal):
    """The app's Cancel stands for SIGTERM, which the bridge sees at once.
    `requested` reads the flag itself, so a check before the next trash or
    album batch does not wait for an event: progress events are throttled, and
    a pending Cancel used to let those batches through. request() keeps its
    own record of having raised, so that reading the flag cannot make it think
    it already has."""

    def __init__(self, cancellation):
        self._cancellation = cancellation
        self._raised = False
        super().__init__()

    @property
    def requested(self):
        return self._raised or self._cancellation.get()

    @requested.setter
    def requested(self, value):
        self._raised = value

    def request(self):
        if self._raised:
            return
        self._raised = True
        if not self._critical:
            raise bridge.StopRequested


def _run(payload, listener, cancellation, **factory):
    stop = _CancelSignal(cancellation)
    stopped = threading.Event()
    request_thread = threading.current_thread()
    def emit(event):
        # On a stop the bridge drops files not yet started, but its threads
        # already uploading would carry on: in a separate bridge process they
        # die with it, here they share the app's process and would send to the
        # end, unheard, after Cancel. gpmc 0.9.0 reports progress while it
        # streams a file and just before its commit, and catches only
        # Exception there, so a StopRequested from any later emit ends that
        # upload at its next report (issue #59 review). The request's own
        # thread still reports the bridge's closing "stopped" event.
        if stopped.is_set() and threading.current_thread() is not request_thread:
            raise bridge.StopRequested
        # Confirmations are persisted before observing cancellation.
        listener.event(json.dumps(event))
        # "stopped" answers a stop one of the bridge's own checks saw first;
        # raising on it would throw the stop out of bridge.run.
        if cancellation.get() and event["type"] != "stopped":
            try:
                stop.request()
            except bridge.StopRequested:
                stopped.set()
                raise
    if cancellation.get():
        return bridge.EXIT_STOPPED
    return bridge.run(json.loads(payload), emit, stop=stop, **factory)


def run(payload, listener, cancellation):
    """One request with a client of its own (sign-in and connections included)."""
    return _run(payload, listener, cancellation)


class Session:
    """One BackupWorker run (issue #59): one gpmc client, its bearer token and
    the bridge's kept connections serve every request of the run, as the Mac
    app's serve session does, instead of a sign-in and four new TLS
    connections per file. bridge.ClientCache is the serve session's own
    factory; because it keeps clients, bridge.run routes gpmc's calls through
    the client's session pool and leaves the client open between requests.
    The worker calls close() when it ends, which closes the pool. One request
    at a time: the worker sends them in turn from its own thread."""

    def __init__(self, client_factory=None):
        self._clients = bridge.ClientCache(client_factory or bridge.default_client_factory)

    def run(self, payload, listener, cancellation):
        return _run(payload, listener, cancellation, client_factory=self._clients)

    def close(self):
        self._clients.close()


def session(client_factory=None):
    return Session(client_factory)


# The calls one gpmc 0.9.0 upload makes.
_UPLOAD_CALLS = ("find_remote_media_by_hash", "get_upload_token", "upload_file", "commit_upload")


def _noting_429(call, limited):
    def noted(*args, **kwargs):
        try:
            return call(*args, **kwargs)
        except Exception as error:
            if bridge._http_status(error) == 429:
                limited.append(error)
            raise
    return noted


def _watch_uploads(client, cancellation):
    """Two things the Mac gets from running the bridge as a process, which this
    in-process bridge has to do for itself on the copies of a Replicate run.

    Stop: the Mac's child is ended, its uploads with it. Here an upload would
    run on after Cancel, so it is ended at its next progress report before the
    commit (gpmc catches only Exception there).

    429: gpmc logs a failed upload and returns {}, and the bridge reads the
    reason from that log line. Logging is disabled here, so without this a 429
    reads as one failed item after another and the run never holds.
    """
    upload = getattr(client, "upload", None)
    if upload is None:
        return
    limited = []
    api = getattr(client, "api", None)
    for name in _UPLOAD_CALLS:
        call = getattr(api, name, None)
        if call is not None:
            setattr(api, name, _noting_429(call, limited))

    def watched(*args, progress_callback=None, **kwargs):
        def report(event):
            if cancellation.get() and event.get("phase") not in ("complete", "skipped"):
                raise bridge.StopRequested
            if progress_callback:
                progress_callback(event)
        result = upload(*args, progress_callback=report, **kwargs)
        if limited and not result:
            raise limited[-1]
        return result
    client.upload = watched


def replicate(payload, listener, cancellation, client_factory=None):
    """One Replicate request (snapshot, replicate-plan, replicate-apply) with
    clients of its own, as the Mac app runs each in a bridge process of its
    own. It returns only once the request's worker threads have ended: the
    caller then frees the accounts for a backup or a sign-out."""
    factory = client_factory or bridge.default_client_factory

    def watched(auth_data, timeout):
        client = factory(auth_data, timeout)
        _watch_uploads(client, cancellation)
        return client
    try:
        return _run(payload, listener, cancellation, client_factory=watched)
    finally:
        for thread in threading.enumerate():
            if thread.name.startswith("replicate-"):
                thread.join()


def initialize():
    """Load pinned gpmc without its CLI-only SIGINT process handler.

    gpmc 0.9.0 resets SIGINT at module import for terminal Ctrl+C. Android
    workers have no terminal and Chaquopy rejects signal registration from a
    Java worker thread. Suppress exactly that upstream reset during the eager,
    app-startup import; retain signal.signal unchanged for all other callers.
    WorkManager cancellation is handled by StopSignal, not process signals.
    """
    import signal
    import sys
    import importlib.metadata
    if importlib.metadata.version("gpmc") != "0.9.0":
        raise RuntimeError("Recheck Android signal compatibility for this gpmc version")
    original = signal.signal
    def android_signal(number, handler):
        caller = sys._getframe(1).f_globals.get("__name__")
        if caller == "gpmc.client" and number == signal.SIGINT and handler == signal.SIG_DFL:
            return signal.getsignal(number)
        return original(number, handler)
    signal.signal = android_signal
    try:
        import gpmc
    finally:
        signal.signal = original
