"""gpmc 0.9.0's library pages decoded as Google sends them, through gpmc's own code.

gpmc decodes a library page with a schema that pins only the file name;
blackboxprotobuf guesses every other field from the first entry of each
repeated group. A key, id or title whose bytes happen to parse as protobuf
comes back as a dict (gpmc then stringifies a dict key into "{'8': ...}"), and
every later entry of that group shifts to an alternate-type key ("5-1"). The
reviewer measured it: 108 of 20,000 random pages lost the first item's hash,
and a title like "Hi", "P1", "xo" or "hihi" first on a page became a dict.

These tests encode real protobuf bytes and run them through the real
`Api.get_library_state` / `get_library_page_init` and `parse_db_update`; they
run when GPMC_SITE_PACKAGES points at a real gpmc install.
"""

import base64
import hashlib
import os
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import gpmc_bridge  # noqa: E402
import replicate  # noqa: E402

SITE = os.environ.get("GPMC_SITE_PACKAGES")


def varint(number):
    out = b""
    while True:
        low, number = number & 0x7F, number >> 7
        if number:
            out += bytes([low | 0x80])
        else:
            return out + bytes([low])


def ld(field, payload):
    return varint(field << 3 | 2) + varint(len(payload)) + payload


def vi(field, number):
    return varint(field << 3) + varint(number)


def media(key, dedup, name="IMG.JPG", *, canonical=True, collection="", locked=False, sha1=None):
    inner = ld(4, name.encode()) + vi(7, 1700000000000) + vi(10, 321)
    if collection:
        inner = ld(1, ld(1, collection.encode())) + inner
    if sha1 is not None:
        inner += ld(13, ld(1, sha1))
    if dedup is not None:
        inner += ld(21, ld(1, dedup.encode()))
    if locked:
        inner += ld(39, vi(1, 1))
    if not canonical:
        inner += ld(5, vi(1, 27))
    return ld(1, key.encode()) + ld(2, inner)


def collection(key, album_id, title, total=1, kind=1):
    body = ld(5, title.encode()) + vi(7, total) + vi(8, kind)
    return ld(1, key.encode()) + ld(2, body) + ld(4, ld(2, ld(3, album_id.encode())))


def page(items=(), collections=(), resume="tok"):
    root = b"".join(ld(2, item) for item in items) + b"".join(ld(3, entry) for entry in collections)
    if resume:
        root = ld(1, resume.encode()) + root
    return ld(1, root)


def dedup_with_prefix(prefix: bytes) -> str:
    """A plain 27-character dedup key (a SHA-1 in base64) that starts differently per prefix."""
    return base64.urlsafe_b64encode(hashlib.sha1(prefix).digest()).decode().rstrip("=")


@unittest.skipUnless(SITE, "set GPMC_SITE_PACKAGES to a real gpmc install")
class LibraryPageDecodeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        sys.path.insert(0, SITE)
        import gpmc.api
        from gpmc.db_update_parser import parse_db_update

        import blackboxprotobuf

        cls.bbp = blackboxprotobuf
        cls.api_module = gpmc.api
        cls.parse = staticmethod(parse_db_update)
        gpmc_bridge.pin_media_key_types(gpmc.api)
        # 27-character keys whose TEXT parses as protobuf: about one SHA-1 in
        # three hundred, found by search (the reviewer's probe saw 10 in 3,000
        # pages).
        cls.odd = []
        counter = 0
        while len(cls.odd) < 6:
            counter += 1
            text = dedup_with_prefix(b"odd%d" % counter)
            try:
                decoded, _ = blackboxprotobuf.decode_message(text.encode())
            except Exception:
                continue
            if decoded:
                cls.odd.append(text)

    def serve(self, content, method="get_library_page_init"):
        class Response:
            def raise_for_status(self):
                pass

        Response.content = content

        class Session:
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

            def post(self, *args, **kwargs):
                return Response()

        class OfflineApi(self.api_module.Api):
            bearer_token = "token"

            def _new_session(self):
                return Session()

        api = OfflineApi.__new__(OfflineApi)
        api.language, api.user_agent, api.timeout = "en_US", "ua", 5
        api.make, api.model, api.android_api_version = "Google", "Pixel XL", 28
        return getattr(api, method)("")

    def read(self, content, method="get_library_page_init"):
        raw = self.serve(content, method)
        sync, resume, items, deletions = self.parse(raw)
        return raw, resume, items

    def test_unpinned_gpmc_loses_a_dedup_key_that_parses_as_protobuf(self):
        # The defect the pinning exists for, shown on gpmc as shipped.
        raw, _ = self.bbp.decode_message(page([media("AF1QipA", self.odd[0]), media("AF1QipB", dedup_with_prefix(b"\x01\x02"))]),
                                         message_type=self.api_module.message_types.LIB_STATE_RESPONSE_FIX)
        self.assertIsInstance(raw["1"]["2"][0]["2"]["21"]["1"], dict)

    def test_a_first_on_page_dedup_key_that_parses_as_protobuf_stays_a_string(self):
        for method in ("get_library_page_init", "get_library_state"):
            for odd in self.odd[:3]:
                with self.subTest(method=method, odd=odd):
                    plain = dedup_with_prefix(b"\x01\x02\x03")
                    _, _, items = self.read(page([media("AF1QipA", odd), media("AF1QipB", plain)]), method)
                    self.assertEqual([(i.media_key, i.dedup_key) for i in items], [("AF1QipA", odd), ("AF1QipB", plain)])
                    self.assertTrue(all(replicate.is_content_hash(i.dedup_key, i.media_key) for i in items))

    def test_a_media_key_that_parses_as_protobuf_stays_a_string(self):
        odd_key = "AF1Qip34rQJYPppV1ZmOVvg5r3ULYJU8-hWPpeny98xi"
        digest = dedup_with_prefix(b"\x01\x02\x03")
        _, _, items = self.read(page([media(odd_key, digest), media("AF1QipB", digest)]))
        self.assertEqual(items[0].media_key, odd_key)

    def test_the_hash_under_field_13_still_falls_back(self):
        sha1, odd = hashlib.sha1(b"x").digest(), b"\x08\x01" + hashlib.sha1(b"y").digest()[2:]
        _, _, items = self.read(page([media("AF1QipA", None, sha1=odd), media("AF1QipB", None, sha1=sha1)]))
        self.assertEqual([i.dedup_key for i in items], [replicate.dedup_of_sha1(odd), replicate.dedup_of_sha1(sha1)])

    def test_short_titles_first_on_a_page_stay_strings_and_keep_their_neighbours(self):
        for title in ("Hi", "P1", "xo", "hihi", "hi", "Pa", "8D", "pq"):
            with self.subTest(title=title):
                raw = self.serve(page(collections=[collection("ck1", "album-1", title), collection("ck2", "album-2", "Trip")]))
                found, undecoded = replicate.scan_page(raw)
                self.assertEqual(undecoded, 0)
                self.assertEqual([(c["title"], c["ids"]) for c in found], [(title, ["ck1", "album-1"]), ("Trip", ["ck2", "album-2"])])

    def test_a_collection_with_a_different_field_shape_is_counted_not_guessed(self):
        odd = ld(1, b"ck3") + ld(2, ld(5, b"Goa") + ld(7, b"x") + vi(8, 1)) + ld(4, ld(2, ld(3, b"album-3")))
        raw = self.serve(page(collections=[collection("ck1", "album-1", "Trip"), odd]))
        found, undecoded = replicate.scan_page(raw)
        self.assertEqual(undecoded, 1)
        self.assertIn("Trip", [c["title"] for c in found])

    def test_a_collection_id_that_parses_as_protobuf_stays_a_string(self):
        found, undecoded = replicate.scan_page(self.serve(page(collections=[collection("\x08\x01zz", "\x12\x02ab", "Trip")])))
        self.assertEqual((undecoded, found[0]["ids"]), (0, ["\x08\x01zz", "\x12\x02ab"]))

    def test_a_whole_snapshot_from_encoded_pages_through_gpmc(self):
        # Odd keys first on the page, a short title first among the collections,
        # an album entry and a canonical item: what the reviewer's probes lost.
        odd, plain = self.odd[0], dedup_with_prefix(b"plain")
        builder = replicate.SnapshotBuilder()
        content = page([media("AF1QipA", odd, "A.JPG"), media("AF1QipB", plain, "B.JPG"),
                        media("entry-1", odd, "A.JPG", canonical=False, collection="album-1")],
                       [collection(self.odd[1], "album-1", "Hi"), collection("ck2", "album-2", "Trip")])
        raw, _, items = self.read(content, "get_library_state")
        collections, undecoded = replicate.scan_page(raw)
        builder.add_page(items, [], collections, undecoded)
        data = builder.build(True)
        self.assertEqual((data["complete"], data["undecoded"], data["unhashed"], data["untitled"]), (True, 0, 0, 0))
        self.assertEqual(sorted(data["items"]), sorted([odd, plain]))
        self.assertEqual({a["title"]: sorted(a["members"]) for a in data["albums"].values()}, {"Hi": [odd]})

    def body(self, key, extra=b"", name="a.jpg", dedup=None):
        """An item whose body is built by hand, to put any field in any wire type."""
        digest = dedup or dedup_with_prefix(key.encode())
        return ld(1, key.encode()) + ld(2, ld(4, name.encode()) + vi(7, 1700000000000) + vi(10, 5) + ld(21, ld(1, digest.encode())) + extra)

    def snapshot_of(self, content):
        raw, _, items = self.read(content)
        collections, undecoded = replicate.scan_page(raw)
        builder = replicate.SnapshotBuilder()
        builder.add_page(items, [], collections, undecoded)
        return builder.build(True), items

    def test_a_later_rows_locked_flag_in_another_wire_type_is_counted_not_read_as_unlocked(self):
        # The reviewer's reproduction: row one has field 39 as a message, row two as a varint,
        # which blackboxprotobuf files under "39-1"; is_locked then reads False.
        data, items = self.snapshot_of(page([self.body("AF1QipA", ld(39, vi(1, 0))), self.body("AF1QipB", vi(39, 1))]))
        self.assertEqual([bool(i.is_locked) for i in items], [False, False], "gpmc itself cannot tell")
        self.assertEqual((data["undecoded"], data["complete"]), (1, False))

    def test_a_locked_flag_whose_inner_field_has_another_type_is_counted(self):
        data, _ = self.snapshot_of(page([self.body("AF1QipA", ld(39, vi(1, 0))), self.body("AF1QipB", ld(39, ld(1, b"\x01")))]))
        self.assertEqual((data["undecoded"], data["complete"]), (1, False))

    def test_a_props_field_that_changes_type_is_counted_so_an_album_entry_is_not_taken_for_an_item(self):
        # "5-1" (props filed under an alternate type because an unpinned inner
        # field changed wire type between rows) made an album entry read as a
        # canonical item. Pinning 5.1 does not stop blackboxprotobuf guessing
        # the other inner fields, so the row is counted.
        data, items = self.snapshot_of(page([self.body("AF1QipA", ld(5, vi(1, 1) + vi(3, 5))),
                                            self.body("AF1QipB", ld(5, vi(1, 27) + ld(3, b"zz")))]))
        self.assertEqual([i.is_canonical for i in items], [True, True], "gpmc itself cannot tell")
        self.assertEqual((data["undecoded"], data["complete"]), (1, False))

    def test_props_with_the_same_shape_in_every_row_read_as_gpmc_reads_them(self):
        data, items = self.snapshot_of(page([self.body("AF1QipA", ld(5, vi(1, 1))), self.body("AF1QipB", ld(5, vi(1, 27)))]))
        self.assertEqual(([i.is_canonical for i in items], data["undecoded"]), ([True, False], 0))

    def test_the_flags_trash_and_quota_read_the_same_first_on_a_page_or_later(self):
        flags = ld(16, vi(3, 99)) + ld(29, vi(1, 1)) + ld(31, vi(1, 1)) + ld(35, vi(2, 77)) + ld(39, vi(1, 1))
        for order in ("first", "later"):
            with self.subTest(order):
                rows = [self.body("AF1QipA", flags), self.body("AF1QipB")]
                data, items = self.snapshot_of(page(rows if order == "first" else rows[::-1]))
                row = next(i for i in items if i.media_key == "AF1QipA")
                self.assertEqual((row.trash_timestamp, row.is_archived, row.is_favorite, row.quota_charged_bytes, row.is_locked), (99, True, True, 77, True))
                self.assertEqual(data["undecoded"], 0)

    def test_an_item_gpmc_could_not_parse_is_counted_instead_of_dropped_silently(self):
        # parse_db_update logs and skips an entry without a media key.
        data, items = self.snapshot_of(page([self.body("AF1QipA"), ld(2, ld(4, b"x.jpg"))]))
        self.assertEqual((len(items), data["undecoded"], data["complete"]), (1, 1, False))

    def test_a_flag_of_the_wrong_type_is_counted(self):
        for extra in (ld(29, ld(1, b"x")), ld(16, ld(3, b"x")), ld(35, ld(2, b"x"))):
            with self.subTest(extra=extra):
                data, _ = self.snapshot_of(page([self.body("AF1QipA", ld(29, vi(1, 1))), self.body("AF1QipB", extra)]))
                self.assertGreaterEqual(data["undecoded"], 1)

    def test_locked_items_are_flagged(self):
        _, _, items = self.read(page([media("AF1QipA", dedup_with_prefix(b"\x01"), locked=True), media("AF1QipB", dedup_with_prefix(b"\x02"))]))
        self.assertEqual([bool(i.is_locked) for i in items], [True, False])

    def test_the_pin_applies_only_to_the_two_library_calls(self):
        # gpmc's other pagers keep the schema gpmc passes.
        self.assertTrue(getattr(self.api_module, "_photos_backup_key_types", False))
        for name in gpmc_bridge.LIBRARY_PAGE_CALLS:
            self.assertTrue(hasattr(self.api_module.Api, name))
        self.assertIsNone(getattr(gpmc_bridge._decode_hint, "typedef", None))

    def test_the_hint_is_cleared_after_a_library_call_raises(self):
        with self.assertRaises(Exception):
            self.serve(b"\xff\xff\xff")
        self.assertIsNone(getattr(gpmc_bridge._decode_hint, "typedef", None))


if __name__ == "__main__":
    unittest.main()
