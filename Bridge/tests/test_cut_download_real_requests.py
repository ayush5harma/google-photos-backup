"""What a download cut short looks like through the real requests and urllib3.

urllib3 1.26 does not hold a body against its Content-Length and hands over a
short read; urllib3 2 raises, and requests passes that on as
ChunkedEncodingError. The apps bundle both (the Mac and Windows 1.26.20 with
icloudpd, iOS and Android 2.x), so the same answer is asked of whichever one
GPMC_SITE_PACKAGES holds: CI runs this file against each. The server is a
socket on this machine, and only the rule that an address must be Google's
is replaced.
"""

import os
import socket
import sys
import threading
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import gpmc_bridge  # noqa: E402

SITE = os.environ.get("GPMC_SITE_PACKAGES")
BODY = bytes(range(256)) * 512  # 128 KiB


def _answer(path):
    """The raw bytes this server sends for a path, then it closes."""
    head = b"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n"
    if path == "/whole":
        return head + b"Content-Length: %d\r\n\r\n" % len(BODY) + BODY
    if path == "/cut":
        return head + b"Content-Length: %d\r\n\r\n" % len(BODY) + BODY[:len(BODY) // 2]
    if path == "/chunked-cut":
        # One whole chunk, then the connection goes without the closing chunk.
        return head + b"Transfer-Encoding: chunked\r\n\r\n" + b"%x\r\n" % 4096 + BODY[:4096] + b"\r\n"
    return b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"


class _Server:
    def __init__(self):
        self.listener = socket.create_server(("127.0.0.1", 0))
        # Closing a listener does not wake an accept() on every system; a
        # short timeout lets the thread see the close.
        self.listener.settimeout(0.2)
        self.port = self.listener.getsockname()[1]
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while True:
            try:
                connection, _ = self.listener.accept()
            except TimeoutError:
                continue
            except OSError:
                return
            with connection:
                connection.settimeout(10)
                request = b""
                while b"\r\n\r\n" not in request:
                    more = connection.recv(65536)
                    if not more:
                        break
                    request += more
                parts = request.split(b" ")
                connection.sendall(_answer(parts[1].decode() if len(parts) > 1 else ""))

    def close(self):
        self.listener.close()
        self.thread.join(5)


@unittest.skipUnless(SITE, "set GPMC_SITE_PACKAGES to a real gpmc install")
class CutDownloadOnRealRequestsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        sys.path.insert(0, SITE)
        import requests
        import urllib3

        cls.requests, cls.urllib3 = requests, urllib3
        cls.server = _Server()

    @classmethod
    def tearDownClass(cls):
        cls.server.close()

    def stream(self, path, whole=True):
        client = mock.Mock()
        client.api._new_session = self.requests.Session
        received = []
        with mock.patch.object(gpmc_bridge, "_original_url", lambda url: url):
            count = gpmc_bridge._stream_url(client, f"http://127.0.0.1:{self.server.port}{path}", received.append, lambda: None, whole=whole)
        return count, b"".join(received)

    def test_a_whole_download_arrives(self):
        self.assertEqual(self.stream("/whole"), (len(BODY), BODY))

    def test_a_download_cut_before_its_declared_length_can_be_tried_again(self):
        with self.assertRaises(gpmc_bridge.DownloadFailed) as caught:
            self.stream("/cut")
        self.assertEqual((str(caught.exception), caught.exception.retryable, self.urllib3.__version__),
                         ("the download ended before the whole file arrived", True, self.urllib3.__version__))

    def test_a_chunked_download_cut_before_its_end_can_be_tried_again(self):
        with self.assertRaises(gpmc_bridge.DownloadFailed) as caught:
            self.stream("/chunked-cut")
        self.assertEqual((str(caught.exception), caught.exception.retryable), ("the download ended before the whole file arrived", True))

    def test_a_cut_download_never_passes_as_a_file_when_the_caller_checks_the_hash_itself(self):
        # verify_original does not ask for `whole`: under urllib3 1.26 it gets
        # the short count and its own hash check refuses it; under 2 the cut is
        # an error here. Either way no caller is told the file arrived.
        try:
            count, received = self.stream("/cut", whole=False)
        except gpmc_bridge.DownloadFailed as error:
            self.assertTrue(error.retryable)
        else:
            self.assertEqual((count, received), (len(BODY) // 2, BODY[:len(BODY) // 2]))


if __name__ == "__main__":
    unittest.main()
