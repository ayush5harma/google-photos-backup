"""The bridge's view of gpmc against the fakes and the real package.

Measured 2026-10-26: the bridge appended to an existing album with
Client.add_to_existing_album, which exists only on gpmc's main branch, not in
the 0.9.0 release the app pins and bundles. Both test fakes had the method, so
every test passed while the shipped app added only an album's first batch.
GPMC_SURFACE is the declaration these tests hold the code and the fakes to;
scripts/build-app.sh checks it against the gpmc it bundles.
"""

import importlib
import os
import re
import sys
import unittest
from pathlib import Path

BRIDGE = Path(__file__).resolve().parents[1]
ROOT = BRIDGE.parent
sys.path.insert(0, str(BRIDGE))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import gpmc_bridge  # noqa: E402
import test_bridge  # noqa: E402


def _called_names():
    source = (BRIDGE / "gpmc_bridge.py").read_text() + (BRIDGE / "replicate.py").read_text()
    names = {"Client": set(), "Api": set()}
    for api, name in re.findall(r"\bclient\.(api\.)?([A-Za-z_]\w*)", source):
        if api:
            names["Api"].add(name)
        elif name != "api":
            names["Client"].add(name)
    return names


class GpmcSurfaceTests(unittest.TestCase):
    def test_every_gpmc_call_in_the_bridge_is_declared(self):
        for owner, names in _called_names().items():
            self.assertLessEqual(names, set(gpmc_bridge.GPMC_SURFACE[owner]), owner)

    def test_unit_fake_provides_the_declared_surface(self):
        client = test_bridge.FakeClient()
        for name in gpmc_bridge.GPMC_SURFACE["Client"]:
            self.assertTrue(hasattr(client, name), f"FakeClient.{name}")
        for name in gpmc_bridge.GPMC_SURFACE["Api"]:
            if name != "_new_session":  # verify-original tests stub it per case; album read-back needs get_download_urls
                self.assertTrue(hasattr(type(client.api), name), f"FakeApi.{name}")

    def test_end_to_end_fake_provides_the_declared_surface(self):
        sys.path.insert(0, str(ROOT / "Tests" / "E2E" / "fake_gpmc"))
        try:
            fake = importlib.import_module("gpmc")
            missing = gpmc_bridge.missing_gpmc_surface(fake.Client, fake.Api)
        finally:
            sys.path.pop(0)
            sys.modules.pop("gpmc", None)
        # The end-to-end fake never runs verify-original; it does read keys back for albums.
        self.assertEqual([m for m in missing if m != "Api._new_session"], [])

    def test_every_gpmc_function_the_bridge_imports_is_declared(self):
        source = (BRIDGE / "gpmc_bridge.py").read_text() + (BRIDGE / "replicate.py").read_text()
        imported = {f"{module}.{name.strip()}" for module, names in re.findall(r"from (gpmc\.\w+) import ([\w, ]+)", source)
                    for name in names.split(",")}
        declared = {f"{module}.{name}" for module, names in gpmc_bridge.GPMC_FUNCTIONS.items() for name in names}
        self.assertEqual(imported, declared)

    def test_end_to_end_fake_provides_the_declared_functions(self):
        sys.path.insert(0, str(ROOT / "Tests" / "E2E" / "fake_gpmc"))
        try:
            self.assertEqual(gpmc_bridge.missing_gpmc_functions(), [])
        finally:
            sys.path.pop(0)
            for name in [m for m in sys.modules if m == "gpmc" or m.startswith("gpmc.")]:
                sys.modules.pop(name)

    def test_a_missing_function_is_reported(self):
        self.assertEqual(gpmc_bridge.missing_gpmc_functions(lambda name: object()), ["gpmc.db_update_parser.parse_db_update"])
        self.assertEqual(gpmc_bridge.missing_gpmc_functions(lambda name: (_ for _ in ()).throw(ImportError(name))),
                         ["gpmc.db_update_parser.parse_db_update"])

    @unittest.skipUnless(os.environ.get("GPMC_SITE_PACKAGES"), "set GPMC_SITE_PACKAGES to a real gpmc install")
    def test_real_gpmc_has_the_declared_functions(self):
        sys.path.insert(0, os.environ["GPMC_SITE_PACKAGES"])
        try:
            self.assertEqual(gpmc_bridge.missing_gpmc_functions(), [])
        finally:
            sys.path.pop(0)

    @unittest.skipUnless(os.environ.get("GPMC_SITE_PACKAGES"), "set GPMC_SITE_PACKAGES to a real gpmc install")
    def test_real_gpmc_has_the_declared_surface(self):
        sys.path.insert(0, os.environ["GPMC_SITE_PACKAGES"])
        try:
            from gpmc import Client
            from gpmc.api import Api
        finally:
            sys.path.pop(0)
        self.assertEqual(gpmc_bridge.missing_gpmc_surface(Client, Api), [])


if __name__ == "__main__":
    unittest.main()
