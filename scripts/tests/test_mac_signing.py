"""The check that a Mac release is signed with the project's one certificate.

The signing part needs macOS: it makes a throwaway certificate in a keychain of
its own under a temporary folder and signs a small app with it. On a person's
Mac the login keychain and the keychain search list are not touched (measured
2027-01-01 on macOS 27). GitHub's macOS 15 finds a signing identity only in a
keychain on the search list, so there, and only there, the throwaway keychain
is put on the list for the length of a test and the list put back.
"""

import base64
import hashlib
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "verify-app.py"
spec = importlib.util.spec_from_file_location("verify_app", SCRIPT)
verify_app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify_app)

IDENTIFIER = "io.example.SigningTest"
# The system's own (LibreSSL): the PKCS#12 file it writes is one `security
# import` reads. A newer OpenSSL on the PATH writes one it refuses.
OPENSSL = "/usr/bin/openssl"


def pem(der):
    body = base64.encodebytes(der).decode()
    return f"-----BEGIN CERTIFICATE-----\n{body}-----END CERTIFICATE-----\n"


class RequirementTests(unittest.TestCase):
    der = b"not a real certificate, only bytes to hash"

    def requirement(self, identifier=IDENTIFIER, der=None, slot="leaf"):
        return f'identifier "{identifier}" and certificate {slot} = H"{hashlib.sha1(der or self.der).hexdigest()}"'

    def test_a_pem_file_gives_back_its_bytes(self):
        self.assertEqual(verify_app.pem_der("some text before\n" + pem(self.der)), self.der)

    def test_a_file_without_a_certificate_is_refused(self):
        with self.assertRaises(AssertionError):
            verify_app.pem_der("no certificate here")

    def test_the_requirement_of_a_build_signed_with_the_certificate_is_accepted(self):
        self.assertTrue(verify_app.names_certificate(self.requirement(), IDENTIFIER, self.der))

    def test_the_form_codesign_writes_for_a_certificate_with_an_organisation_is_accepted(self):
        # 2027-01-01: the project's certificate names an organisation, and for
        # such a one codesign writes "certificate root", not "certificate leaf".
        # The certificate signs itself, so both name the same one.
        self.assertTrue(verify_app.names_certificate(self.requirement(slot="root"), IDENTIFIER, self.der))
        self.assertFalse(verify_app.names_certificate(self.requirement(slot="1"), IDENTIFIER, self.der))

    def test_an_ad_hoc_requirement_is_refused(self):
        # What every release up to 0.15.0 carried: a different hash per build.
        self.assertFalse(verify_app.names_certificate('cdhash H"98cf2562aa11bb22cc33dd44ee55ff6677889900"', IDENTIFIER, self.der))

    def test_another_certificate_or_another_app_is_refused(self):
        self.assertFalse(verify_app.names_certificate(self.requirement(der=b"another certificate"), IDENTIFIER, self.der))
        self.assertFalse(verify_app.names_certificate(self.requirement(identifier="io.example.Other"), IDENTIFIER, self.der))

    def test_a_requirement_that_also_allows_something_else_is_refused(self):
        self.assertFalse(verify_app.names_certificate(self.requirement() + ' or identifier "io.example.Other"', IDENTIFIER, self.der))


@unittest.skipUnless(sys.platform == "darwin" and all(shutil.which(tool) for tool in ("codesign", "security", OPENSSL)),
                     "signing needs macOS with codesign, security and openssl")
class SignedAppTests(unittest.TestCase):
    # A machine that is thrown away after the run, or a person who said so.
    ON_THE_SEARCH_LIST = bool(os.environ.get("GITHUB_ACTIONS") or os.environ.get("SIGNING_TESTS_USE_SEARCH_LIST"))

    @classmethod
    def setUpClass(cls):
        # Programs of our own. A copy of a system program is built for arm64e, and macOS 15 kills that at start
        # once anyone but Apple has signed it (GitHub's runner, 2027-01-01: exit -9; macOS 27 runs it).
        cls.programs = Path(tempfile.mkdtemp())
        cls.addClassCleanup(shutil.rmtree, cls.programs, ignore_errors=True)
        for name, status in (("true", 0), ("false", 1)):
            source = cls.programs / f"{name}.c"
            source.write_text(f"int main(void) {{ return {status}; }}\n")
            built = subprocess.run(["/usr/bin/cc", "-o", str(cls.programs / name), str(source)], capture_output=True, text=True)
            if built.returncode != 0:
                # On the build machines a skip here would leave the signing path untested with a green mark.
                if os.environ.get("GITHUB_ACTIONS"):
                    raise AssertionError(f"The test program did not compile: {built.stderr.strip()[-300:]}")
                raise unittest.SkipTest("no C compiler to build the test program")
        cls.TRUE, cls.FALSE = cls.programs / "true", cls.programs / "false"

    def setUp(self):
        self.folder = Path(tempfile.mkdtemp())
        self.keychains = []
        listed = subprocess.run(["security", "list-keychains", "-d", "user"], capture_output=True, text=True)
        # An unread list would be put back as an empty one, and the login keychain would drop off it.
        assert listed.returncode == 0, f"The keychain search list could not be read: {listed.stderr.strip()[-200:]}"
        self.search_list = [line.strip().strip('"') for line in listed.stdout.splitlines() if line.strip()]
        self.addCleanup(self.clean)

    def clean(self):
        if self.ON_THE_SEARCH_LIST:
            subprocess.run(["security", "list-keychains", "-d", "user", "-s", *self.search_list], capture_output=True)
        for keychain in self.keychains:
            subprocess.run(["security", "delete-keychain", str(keychain)], capture_output=True)
        shutil.rmtree(self.folder, ignore_errors=True)

    def run_tool(self, *args):
        # The limit is for a dialog nobody answers: each of these takes well under a second.
        result = subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=120)
        if result.returncode != 0:
            raise AssertionError(f"{Path(str(args[0])).name} {args[1]} failed ({result.returncode}): {result.stderr.strip()[-400:]}")
        return result

    def certificate(self, name, organisation=None):
        """A throwaway signing certificate in a keychain of its own: (keychain, pem file)."""
        base = self.folder / name
        base.mkdir()
        (base / "cert.cnf").write_text(
            "[req]\ndistinguished_name = dn\nx509_extensions = ext\nprompt = no\n"
            f"[dn]\nCN = {name}\n" + (f"O = {organisation}\n" if organisation else "") +
            "[ext]\nbasicConstraints = critical, CA:false\nkeyUsage = critical, digitalSignature\n"
            "extendedKeyUsage = critical, codeSigning\n")
        self.run_tool(OPENSSL, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", base / "key.pem",
                      "-out", base / "cert.pem", "-days", "2", "-config", base / "cert.cnf")
        self.run_tool(OPENSSL, "pkcs12", "-export", "-inkey", base / "key.pem", "-in", base / "cert.pem",
                      "-name", name, "-out", base / "identity.p12", "-passout", "pass:throwaway")
        keychain = base / "test.keychain-db"
        self.keychains.append(keychain)
        self.run_tool("security", "create-keychain", "-p", "throwaway", keychain)
        self.run_tool("security", "unlock-keychain", "-p", "throwaway", keychain)
        self.run_tool("security", "import", base / "identity.p12", "-k", keychain, "-P", "throwaway", "-T", "/usr/bin/codesign")
        self.run_tool("security", "set-key-partition-list", "-S", "apple-tool:,apple:", "-s", "-k", "throwaway", keychain)
        if self.ON_THE_SEARCH_LIST:
            self.run_tool("security", "list-keychains", "-d", "user", "-s", *self.keychains, *self.search_list)
        return keychain, base / "cert.pem"

    def app(self, name, program):
        app = self.folder / name / "Test.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        shutil.copy(program, app / "Contents/MacOS/test")
        (app / "Contents/Info.plist").write_text(
            '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>'
            f"<key>CFBundleIdentifier</key><string>{IDENTIFIER}</string>"
            "<key>CFBundleExecutable</key><string>test</string></dict></plist>\n")
        return app

    def sign(self, target, keychain=None, certificate=None):
        """Signs an app, or one file inside it, ad hoc or with a certificate."""
        names = ["--identifier", IDENTIFIER] if target.suffix == ".app" else []
        if keychain is None:
            self.run_tool("codesign", "--force", "--sign", "-", *names, target)
            return
        identity = hashlib.sha1(verify_app.pem_der(certificate.read_text())).hexdigest().upper()
        try:
            self.run_tool("codesign", "--force", "--sign", identity, "--keychain", keychain, *names, target)
        except AssertionError as error:
            if not self.ON_THE_SEARCH_LIST and "not found" in str(error):
                self.skipTest("this macOS signs only from a keychain on the search list: set SIGNING_TESTS_USE_SEARCH_LIST=1 to let the tests put theirs on it")
            raise

    def helper(self, app):
        """A second program inside the app, as the bundled Python is in the real one."""
        (app / "Contents/Resources").mkdir()
        return Path(shutil.copy(self.FALSE, app / "Contents/Resources/helper"))

    def test_two_different_builds_signed_with_the_certificate_pass_and_share_one_requirement(self):
        keychain, certificate = self.certificate("first")
        one, two = self.app("one", self.TRUE), self.app("two", self.FALSE)
        self.sign(one, keychain, certificate)
        self.sign(two, keychain, certificate)
        verify_app.check_signer(one, certificate, IDENTIFIER)
        verify_app.check_signer(two, certificate, IDENTIFIER)
        # What macOS records with a permission is this requirement: equal means the grant carries over.
        self.assertEqual(verify_app.signer(one)[1], verify_app.signer(two)[1])
        # A certificate macOS does not trust still signs code that starts.
        self.assertEqual(subprocess.run([str(one / "Contents/MacOS/test")]).returncode, 0)
        self.assertNotEqual((one / "Contents/MacOS/test").read_bytes(), (two / "Contents/MacOS/test").read_bytes())

    def test_a_certificate_that_names_an_organisation_passes_too(self):
        keychain, certificate = self.certificate("first", organisation="Example project")
        one, two = self.app("one", self.TRUE), self.app("two", self.FALSE)
        self.sign(one, keychain, certificate)
        self.sign(two, keychain, certificate)
        verify_app.check_signer(one, certificate, IDENTIFIER)
        self.assertIn("certificate root", verify_app.signer(one)[1])
        self.assertEqual(verify_app.signer(one)[1], verify_app.signer(two)[1])
        # The question macOS asks at an update: does the new build meet the old one's requirement?
        self.run_tool("codesign", "--verify", f"-R={verify_app.signer(one)[1]}", two)

    def test_an_ad_hoc_build_fails(self):
        keychain, certificate = self.certificate("first")
        signed, app = self.app("signed", self.TRUE), self.app("adhoc", self.TRUE)
        self.sign(signed, keychain, certificate)
        self.sign(app)
        with self.assertRaises(AssertionError):
            verify_app.check_signer(app, certificate, IDENTIFIER)
        # macOS's own answer to "is this the app the permission was given to": no.
        refused = subprocess.run(["codesign", "--verify", f"-R={verify_app.signer(signed)[1]}", str(app)], capture_output=True)
        self.assertNotEqual(refused.returncode, 0)

    def test_an_app_changed_after_signing_fails(self):
        keychain, certificate = self.certificate("first")
        for name, change in (("resource", "Contents/Resources/data.txt"), ("list", "Contents/Info.plist"), ("program", "Contents/MacOS/test")):
            app = self.app(name, self.TRUE)
            (app / "Contents/Resources").mkdir()
            (app / "Contents/Resources/data.txt").write_text("as signed\n")
            self.sign(app, keychain, certificate)
            verify_app.check_signer(app, certificate, IDENTIFIER)
            with (app / change).open("ab") as handle:
                handle.write(b"\n")
            with self.assertRaises((AssertionError, subprocess.CalledProcessError), msg=name):
                verify_app.check_signer(app, certificate, IDENTIFIER)

    def test_a_program_inside_signed_by_anyone_else_fails(self):
        keychain, certificate = self.certificate("first")
        other_keychain, other = self.certificate("second")
        for name, how in (("adhoc", (None, None)), ("other", (other_keychain, other))):
            app = self.app(name, self.TRUE)
            self.sign(self.helper(app), *how)
            self.sign(app, keychain, certificate)
            with self.assertRaises(AssertionError, msg=name):
                verify_app.check_signer(app, certificate, IDENTIFIER)
        app = self.app("whole", self.TRUE)
        self.sign(self.helper(app), keychain, certificate)
        self.sign(app, keychain, certificate)
        verify_app.check_signer(app, certificate, IDENTIFIER)

    def test_a_program_inside_changed_after_it_was_signed_fails(self):
        # The bundle's seal is made afterwards, so it covers the changed file, and the file still shows the
        # certificate it was signed with: only verifying the file itself finds it.
        keychain, certificate = self.certificate("first")
        app = self.app("stale", self.TRUE)
        helper = self.helper(app)
        self.sign(helper, keychain, certificate)
        with helper.open("ab") as handle:
            handle.write(b"\n")
        self.sign(app, keychain, certificate)
        self.assertEqual(verify_app.signer(helper)[0], verify_app.pem_der(certificate.read_text()))
        with self.assertRaisesRegex(AssertionError, "Contents/Resources/helper does not verify"):
            verify_app.check_signer(app, certificate, IDENTIFIER)

    def test_a_build_signed_with_another_certificate_fails(self):
        _, pinned = self.certificate("first")
        keychain, other = self.certificate("second")
        app = self.app("other", self.TRUE)
        self.sign(app, keychain, other)
        with self.assertRaises(AssertionError):
            verify_app.check_signer(app, pinned, IDENTIFIER)


if __name__ == "__main__":
    unittest.main()
