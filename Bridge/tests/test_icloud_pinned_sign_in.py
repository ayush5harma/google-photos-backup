"""The bridge's own sign-in fixes, on the pinned library.

The bridge's make_service, the pinned pyicloud_ipd and srp run as shipped; only
HTTPAdapter.send is replaced, by a stand-in for Apple, and connecting a socket
fails the test. The server side of the SRP arithmetic is adapted from iCloud
Photos Downloader's tests/test_srp_leading_zero_salt.py (MIT, pull request
#1584), the text-message answer from its tests/test_sms_verify_response.py (pull
request #1520). Runs when GPMC_SITE_PACKAGES holds the pinned packages (CI
installs them).
"""

import base64
import contextlib
import hashlib
import json
import os
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import icloud_bridge  # noqa: E402

SITE = os.environ.get("GPMC_SITE_PACKAGES")
ACCOUNT = "person@example.com"
PASSWORD = "private-password"
ITERATIONS = 1000
SERVER_SECRET = 0x123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0
CASES = (
    ("s2k", b"\x07" + b"\x11" * 15),
    ("s2k", b"\x00" + b"\x11" * 15),
    ("s2k", b"\x00\x00" + b"\x22" * 14),
    ("s2k_fo", b"\x00" + b"\x33" * 15),
)


class _ProofSent(Exception):
    """The second step left the client; nothing after it is under test."""


@contextlib.contextmanager
def _apple(send):
    """Every request goes to send; nothing can leave the machine."""
    with mock.patch("requests.adapters.HTTPAdapter.send", send), \
            mock.patch("socket.socket.connect", side_effect=AssertionError("network")):
        yield


def _answer(request, status, body=None):
    import requests

    response = requests.Response()
    response.status_code, response.request, response.url = status, request, request.url
    response.headers["Content-Type"] = "application/json"
    response._content = b"" if body is None else json.dumps(body).encode()
    return response


def _sha256(*parts):
    return hashlib.sha256(b"".join(parts)).digest()


def _bytes(value, length=None):
    return value.to_bytes(length or max(1, (value.bit_length() + 7) // 8), "big")


def _server(pysrp, protocol, salt, client_public):
    """Apple's B, and the M1 and M2 a client holding the whole salt must send."""
    n, g = pysrp.get_ng(pysrp.NG_2048, None, None)
    width = len(_bytes(n))
    digest = hashlib.sha256(PASSWORD.encode())
    secret = digest.hexdigest().encode() if protocol == "s2k_fo" else digest.digest()
    derived = hashlib.pbkdf2_hmac("sha256", secret, salt, ITERATIONS, 32)
    verifier = pow(g, int.from_bytes(_sha256(salt, _sha256(b":", derived)), "big"), n)
    k = int.from_bytes(_sha256(_bytes(n, width), _bytes(g, width)), "big")
    public = (k * verifier + pow(g, SERVER_SECRET, n)) % n
    a = int.from_bytes(client_public, "big")
    u = int.from_bytes(_sha256(_bytes(a, width), _bytes(public, width)), "big")
    key = _sha256(_bytes(pow(a * pow(verifier, u, n), SERVER_SECRET, n)))
    group = bytes(x ^ y for x, y in zip(_sha256(_bytes(n)), _sha256(_bytes(g, width))))
    m1 = _sha256(group, _sha256(ACCOUNT.encode()), salt, _bytes(a), _bytes(public), key)
    return _bytes(public, width), m1, _sha256(_bytes(a), m1, key)


def _salt_stripping_srp(pysrp):
    """srp 1.0.22's OpenSSL code as far as the salt goes, where it cannot load.

    It reads the salt into an OpenSSL number, so the zero bytes in front are
    gone from the proof; the password key is derived outside srp and keeps them.
    """

    class User(pysrp.User):
        def process_challenge(self, salt, server_public):
            return super().process_challenge(salt.lstrip(b"\0"), server_public)

    return types.SimpleNamespace(User=User, SHA256=pysrp.SHA256, NG_2048=pysrp.NG_2048,
                                 rfc5054_enable=pysrp.rfc5054_enable, no_username_in_x=pysrp.no_username_in_x)


PINNED = unittest.skipUnless(SITE and Path(SITE, "pyicloud_ipd").is_dir(),
                             "set GPMC_SITE_PACKAGES to the pinned icloudpd install")


@PINNED
class LeadingZeroSaltOnPinnedLibraryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        sys.path.insert(0, SITE)
        import srp._pysrp
        from pyicloud_ipd import base

        cls.pysrp, cls.base = sys.modules["srp._pysrp"], base

    def proof(self, protocol, salt):
        """What make_service sends as M1 and M2, and what Apple would expect."""
        seen = {}

        def send(adapter, request, **kwargs):
            payload = json.loads(request.body)
            if request.path_url.endswith("/signin/init"):
                public, *seen["expected"] = _server(self.pysrp, protocol, salt, base64.b64decode(payload["a"]))
                return _answer(request, 200, {
                    "iteration": ITERATIONS, "protocol": protocol, "c": "challenge",
                    "salt": base64.b64encode(salt).decode(), "b": base64.b64encode(public).decode(),
                })
            if "/signin/complete" in request.path_url:
                seen["sent"] = [base64.b64decode(payload["m1"]), base64.b64decode(payload["m2"])]
                raise _ProofSent()
            raise AssertionError("unexpected request in the sign-in")

        with tempfile.TemporaryDirectory() as cookies, _apple(send):
            with self.assertRaises(_ProofSent):
                icloud_bridge.make_service(ACCOUNT, PASSWORD, Path(cookies))
        return seen["sent"], seen["expected"]

    def check_every_case(self, backend):
        for protocol, salt in CASES:
            # Each case starts from a provider that picked the OpenSSL code.
            with self.subTest(protocol=protocol, salt=salt[:2].hex()), \
                    mock.patch.object(self.base, "srp", backend):
                sent, expected = self.proof(protocol, salt)
                self.assertEqual(sent, expected)

    def test_the_proof_uses_every_byte_of_the_salt(self):
        self.check_every_case(_salt_stripping_srp(self.pysrp))

    def test_the_proof_is_right_where_srp_could_load_openssl(self):
        try:
            import srp._ctsrp
        except (ImportError, OSError):
            self.skipTest("no libssl that srp can load, as in the Mac app's runtime")
        self.check_every_case(sys.modules["srp._ctsrp"])

# Apple's answer to a code, as upstream recorded it for the 409 case.
def _code_answer(**changes):
    return {"success": 0, "mode": "sms", "securityCode": {
        "tooManyCodesValidated": False, "securityCodeLocked": False, "valid": True, **changes}}


@PINNED
class TextMessageCodeOnPinnedLibraryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        sys.path.insert(0, SITE)

    def verify(self, status, body):
        """What the bridge's service says of a code Apple answers this way."""
        asked = []

        def send(adapter, request, **kwargs):
            path = request.path_url.split("?")[0]
            asked.append(path.rsplit("/", 1)[-1])
            if path.endswith("/verify/phone/securitycode"):
                return _answer(request, status, body)
            if path.endswith("/2sv/trust"):
                return _answer(request, 204)
            if path.endswith("/accountLogin"):
                return _answer(request, 200, {"dsInfo": {"dsid": "1", "hsaVersion": 2}, "webservices": {}})
            raise AssertionError("unexpected request in the sign-in")

        with tempfile.TemporaryDirectory() as cookies, _apple(send):
            # Without a password the constructor sends nothing.
            service = icloud_bridge.make_service(ACCOUNT, None, Path(cookies))
            service.session_data.update(scnt="scnt", session_id="session")
            return service.validate_2fa_code_sms(1, "123456"), asked

    def test_a_right_code_answered_with_409_is_accepted(self):
        self.assertEqual(self.verify(409, _code_answer()), (True, ["securitycode", "trust", "accountLogin"]))

    def test_a_right_code_answered_with_200_is_trusted_once(self):
        self.assertEqual(self.verify(200, _code_answer()), (True, ["securitycode", "trust", "accountLogin"]))

    def test_a_refused_code_stays_refused(self):
        for status, body in ((409, _code_answer(valid=False)), (409, _code_answer(securityCodeLocked=True)),
                             (409, _code_answer(tooManyCodesValidated=True)), (409, {"success": 0}), (409, None),
                             (400, _code_answer()), (400, {"service_errors": [{"code": "-21669"}]})):
            with self.subTest(status=status, body=body):
                self.assertEqual(self.verify(status, body), (False, ["securitycode"]))


if __name__ == "__main__":
    unittest.main()
