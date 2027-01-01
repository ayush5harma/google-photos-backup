#!/usr/bin/env python3
"""Verify a release bundle without opening the app or accessing user data.

    verify-app.py <app> <arm64|x86_64>   the whole bundle; with EXPECT_CERTIFICATE
                                         set to a PEM file, also its signer
    verify-app.py --signer <app> [pem]   only that it is signed with the
                                         project's certificate
"""
import base64
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

BUNDLE_ID = "io.github.ayush5harma.PhotosBackup"
# The public half of the project's one Mac signing certificate. macOS ties
# Full Disk Access and Photos access to the signer, and ad hoc builds had a new
# identity each (a cdhash: measured 2027-01-01 on 0.14.1 and 0.15.0), so an
# update was a new app to it.
CERTIFICATE = Path(__file__).resolve().parent / "mac-signing-certificate.pem"


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def pem_der(text):
    body = re.search(r"-----BEGIN CERTIFICATE-----(.+?)-----END CERTIFICATE-----", text, re.DOTALL)
    assert body, "No certificate in the file"
    return base64.b64decode("".join(body.group(1).split()))


def names_certificate(requirement, identifier, der):
    """True when a designated requirement is this identifier signed with this certificate, and nothing else.

    codesign writes "certificate root" when the certificate names an
    organisation and "certificate leaf" when it does not (measured 2027-01-01).
    The caller has checked that the signing certificate is this one, which
    signs itself, so the two name the same certificate.
    """
    digest = hashlib.sha1(der).hexdigest()
    return requirement.strip() in {f'identifier "{identifier}" and certificate {slot} = H"{digest}"' for slot in ("leaf", "root")}


def mach_o_files(contents):
    """Every program and library in the bundle (not followed through links)."""
    for path in sorted(contents.rglob("*")):
        if path.is_file() and not path.is_symlink():
            with path.open("rb") as handle:
                magic = handle.read(4)
            if magic in (b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf'):
                yield path


def signer(app):
    """The certificate an app or one file is signed with (DER; None for ad hoc) and its designated requirement."""
    with tempfile.TemporaryDirectory() as folder:
        subprocess.run(["codesign", "-d", f"--extract-certificates={folder}/certificate", str(app)], check=True, capture_output=True)
        leaf = Path(folder, "certificate0")
        der = leaf.read_bytes() if leaf.is_file() else None
    shown = subprocess.run(["codesign", "-d", "-r-", str(app)], check=True, capture_output=True, text=True)
    requirement = re.search(r"designated => (.+)", shown.stdout + shown.stderr)
    return der, requirement.group(1).strip() if requirement else ""


def check_signer(app, certificate=CERTIFICATE, identifier=BUNDLE_ID):
    app = Path(app)
    pinned = pem_der(Path(certificate).read_text())
    # Who signed says nothing about a bundle changed since: 2027-01-01, a
    # review changed a resource and the program of a signed app and this
    # check, which then only read the signature, still passed.
    whole = subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], capture_output=True, text=True)
    assert whole.returncode == 0, f"The signature does not verify: {whole.stderr.strip()[-300:]}"
    der, requirement = signer(app)
    assert der == pinned, "Not signed with the project's certificate" + (" (ad hoc)" if der is None else "")
    assert names_certificate(requirement, identifier, pinned), f"The designated requirement is not the certificate's: {requirement}"
    # --deep accepts a program inside that anyone signed, ad hoc included.
    inside = list(mach_o_files(app / "Contents"))
    for path in inside:
        # The bundle's seal treats a program under Resources as a plain file, so one changed after it
        # was signed passes the check above and still shows its certificate: verify each one itself.
        own = subprocess.run(["codesign", "--verify", "--strict", str(path)], capture_output=True, text=True)
        assert own.returncode == 0, f"The signature of {path.relative_to(app)} does not verify: {own.stderr.strip()[-200:]}"
        assert signer(path)[0] == pinned, f"Not signed with the project's certificate: {path.relative_to(app)}"
    print(f"Signed with the project's certificate, SHA-256 {hashlib.sha256(pinned).hexdigest()}: the bundle and the {len(inside)} programs in it")


def verify(app, architecture):
    assert architecture in ("arm64", "x86_64"), architecture
    contents = app / "Contents"
    with (contents / "Info.plist").open("rb") as handle:
        info = plistlib.load(handle)
    assert info["CFBundleIdentifier"] == BUNDLE_ID
    version = (Path(__file__).resolve().parent.parent / "VERSION").read_text().strip()
    assert info["CFBundleShortVersionString"] == version
    assert info["LSMinimumSystemVersion"] == "14.0"
    assert not info.get("PhotosBackupE2ECopy"), "An E2E copy cannot ship"
    # 2026-12-27: with the ICNS alone Finder showed the white tile under the
    # system's dark icon style. A release carries the catalog with a dark form.
    assert info.get("CFBundleIconName") == "AppIcon", "Info.plist does not name the catalog icon"
    catalog = contents / "Resources/Assets.car"
    assert catalog.is_file(), "No Assets.car"
    assert "NSAppearanceNameDarkAqua" in output("xcrun", "assetutil", "--info", str(catalog)), "The icon has no dark form"
    # Without it "When" registers nothing and a quit app never backs up.
    agent = contents / "Library/LaunchAgents/io.github.ayush5harma.PhotosBackup.schedule.plist"
    with agent.open("rb") as handle:
        assert (app / plistlib.load(handle)["BundleProgram"]).is_file(), "The schedule agent names no program"
    binaries = []
    for path in mach_o_files(contents):
        arches = output("lipo", "-archs", str(path)).split()
        assert architecture in arches, f"Wrong architecture: {path}: {arches}"
        commands = output("otool", "-arch", architecture, "-l", str(path))
        versions = []
        for block in re.split(r"Load command \d+", commands):
            if "cmd LC_BUILD_VERSION" in block:
                versions += re.findall(r"^\s*minos\s+(\d+(?:\.\d+)+)\s*$", block, re.MULTILINE)
            elif "cmd LC_VERSION_MIN_MACOSX" in block:
                versions += re.findall(r"^\s*version\s+(\d+(?:\.\d+)+)\s*$", block, re.MULTILINE)
        assert versions, f"No deployment target: {path}"
        assert all(tuple(map(int, v.split('.'))) <= (14, 0, 0) for v in versions), f"Requires newer macOS: {path}: {versions}"
        binaries.append(path)
    assert contents / "MacOS/PhotosBackup" in binaries
    python = contents / "Resources/python/bin/python3"
    assert output(str(python), "-I", "-B", "-c", "import platform; print(platform.machine())") == architecture
    bridge = contents / "Resources/bridge/gpmc_bridge.py"
    result = subprocess.run([str(python), "-I", "-B", str(bridge)], input='{"command":"version"}\n', text=True, capture_output=True, check=True)
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert any(event.get("gpmc") for event in events), "Missing gpmc version"
    # The bridge imports replicate.py only when a Replicate command arrives, so
    # a bundle without it passes every other check here.
    assert (bridge.parent / "replicate.py").is_file(), "Missing replicate.py"
    subprocess.run([str(python), "-I", "-B", "-c", "import sys; sys.path.insert(0, sys.argv[1]); import ssl, sqlite3; from gpmc import Client", str(bridge.parent / "site-packages")], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    print(f"Verified {len(binaries)} Mach-O files for {architecture}, macOS 14, bridge imports and bundle signature")
    expected = os.environ.get("EXPECT_CERTIFICATE")
    if expected:
        check_signer(app, Path(expected) if Path(expected).is_absolute() else Path(__file__).resolve().parent.parent / expected)


if __name__ == "__main__":
    if sys.argv[1] == "--signer":
        check_signer(Path(sys.argv[2]).resolve(), *(Path(arg) for arg in sys.argv[3:4]))
    else:
        verify(Path(sys.argv[1]).resolve(), sys.argv[2])
