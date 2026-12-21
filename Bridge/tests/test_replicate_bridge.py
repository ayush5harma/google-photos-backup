"""`snapshot` and `replicate-plan` through the bridge's own run() and serve().

The library pages are made by hand in gpmc's decoded shape (the collection list
under root "1", field "3"); the parser gpmc ships is replaced by a stand-in that
reads the parsed items from the page, because gpmc is not installed for these
tests. gpmc's own decode and parser, fed encoded protobuf bytes, are covered in
test_library_page_types.py, skipped unless GPMC_SITE_PACKAGES names a real install.
"""

import hashlib
import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import gpmc_bridge  # noqa: E402
import replicate  # noqa: E402

# Windows has no owner-only mode bits (os.chmod only toggles read-only there), so a
# writable file always reads back as 0o666; measured on the windows-2025 runner.
PRIVATE_MODE = 0o666 if os.name == "nt" else 0o600

AUTH = "androidId=abc&Email=someone%40example.com&lang=en_US&Token=t"


def dedup(name):
    return replicate.dedup_of_sha1(hashlib.sha1(name.encode()).digest())


def row(name, *, canonical=True, collection="", archived=False, favourite=False, trashed=0, size=10, time=1000, quota=0, key=None, dedup_key=None,
        locked=False):
    return SimpleNamespace(media_key=key or (f"mk-{name}" if canonical else f"entry-{collection}-{name}"), file_name=name,
                           dedup_key=dedup_key or dedup(name), is_canonical=canonical, collection_id=collection,
                           size_bytes=size, utc_timestamp=time, is_archived=archived, is_favorite=favourite,
                           trash_timestamp=trashed, quota_charged_bytes=quota, is_locked=locked)


def collection(key, album_id, title, total, type_=1):
    """A collection as gpmc decodes it: key d["1"], album id d["4"]["2"]["3"], title d["2"]["5"], total d["2"]["7"], type d["2"]["8"]."""
    # 2.14.1 is the record's sharing state; 1, as on every private album of the real reads.
    return {"1": key, "2": {"5": title, "7": total, "8": type_, "14": {"1": 1}}, "4": {"2": {"3": album_id}}}


def page(items=(), collections=(), resume="", deletions=()):
    return {"1": {"3": list(collections)}, "_items": list(items), "_resume": resume, "_del": list(deletions)}


def parse(raw):
    return "", raw["_resume"], list(raw["_items"]), list(raw["_del"])


class FakeLibraryApi:
    def __init__(self, pages, error=None):
        self.pages = list(pages)
        self.calls = []
        self.error = error

    @property
    def bearer_token(self):
        return "token"

    def get_library_state(self, sync_token=""):
        self.calls.append(("state", sync_token))
        return self._next(0)

    def get_library_page_init(self, resume_token=""):
        self.calls.append(("page", resume_token))
        return self._next(len(self.calls) - 1)

    def _next(self, index):
        if self.error and index >= self.error[0]:
            raise self.error[1]
        return self.pages[index]


class LibraryClient:
    def __init__(self, pages, error=None):
        self.api = FakeLibraryApi(pages, error)


def run(request, client=None, stop=None):
    events, calls = [], []

    def factory(auth_data, timeout):
        calls.append(auth_data)
        return client

    with mock.patch.object(gpmc_bridge, "_db_update_parser", lambda: parse):
        code = gpmc_bridge.run(request, events.append, client_factory=factory, stop=stop)
    return code, events, calls


def of_type(events, kind):
    return [event for event in events if event["type"] == kind]


def mode(path):
    return stat.S_IMODE(os.stat(path).st_mode)


class Scratch(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.dir = Path(self.temp.name)

    def path(self, name):
        return str(self.dir / name)

    def write(self, name, data):
        Path(self.path(name)).write_text(json.dumps(data))
        return self.path(name)

    def read(self, name):
        return json.loads(Path(self.path(name)).read_text())


class SnapshotTests(Scratch):
    def snapshot(self, pages, **extra):
        client = LibraryClient(pages)
        code, events, calls = run({"command": "snapshot", "auth_data": AUTH, "out": self.path("s.json"), **extra}, client)
        return code, events, client

    def test_reads_every_page_and_writes_a_private_file(self):
        pages = [page([row("a")], resume="r1"), page([row("b", archived=True, favourite=True, quota=5)], resume="r2"), page([row("c", trashed=99)])]
        code, events, client = self.snapshot(pages)

        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(client.api.calls, [("state", ""), ("page", "r1"), ("page", "r2")])
        data = self.read("s.json")
        self.assertEqual(sorted(data["items"]), sorted(dedup(n) for n in "abc"))
        self.assertEqual(data["items"][dedup("b")], {"k": "mk-b", "n": "b", "s": 10, "t": 1000, "a": 1, "f": 1, "x": 0, "q": 5, "l": 0})
        self.assertEqual(data["items"][dedup("c")]["x"], 1)
        self.assertTrue(data["complete"])
        self.assertRegex(data["taken_at"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
        self.assertEqual(mode(self.path("s.json")), PRIVATE_MODE)
        self.assertEqual([p.name for p in self.dir.iterdir()], ["s.json"], "no temp file is left")
        summary = of_type(events, "snapshot")[0]
        self.assertEqual({k: summary[k] for k in ("items", "albums", "entries", "archived", "favourites", "trashed", "untitled", "unhashed", "complete", "quota_bytes")},
                         {"items": 3, "albums": 0, "entries": 0, "archived": 1, "favourites": 1, "trashed": 1, "untitled": 0, "unhashed": 0, "complete": True, "quota_bytes": 5})
        self.assertEqual(events[-1]["type"], "done")
        self.assertTrue(of_type(events, "snapshot_progress"))
        for event in events:
            self.assertEqual(event["v"], gpmc_bridge.PROTOCOL_VERSION)

    def test_albums_are_grouped_by_collection_and_titled_from_the_list(self):
        pages = [page([row("a"), row("a", canonical=False, collection="album-1"), row("b", canonical=False, collection="album-1")],
                      [collection("ck-1", "album-1", "Trip", 2)])]
        data = self.run_and_read(pages)
        self.assertEqual(data["albums"], {"album-1": {"title": "Trip", "total": 2, "type": 1, "key": "ck-1", "fields": ["1", "2", "4"], "others": 1, "sharing": 1,
                                                      "unmatched": [dedup("b")],
                                                      "shape": ["1=text(4)", "2.14.1=1", "2.5=text(4)", "2.7=2", "2.8=1", "4.2.3=text(7)"],
                                                      "members": {dedup("a"): "entry-album-1-a", dedup("b"): "entry-album-1-b"}}})
        # "b" has no canonical item: it is the album-only case, with what a copy needs.
        self.assertEqual(data["album_only"], {dedup("b"): {"n": "b", "s": 10, "t": 1000}})

    def run_and_read(self, pages):
        code, _, _ = self.snapshot(pages)
        self.assertEqual(code, 0)
        return self.read("s.json")

    def test_a_collection_is_found_by_either_of_its_ids(self):
        # Which id the album entries carry is not measured: d["1"] or d["4"]["2"]["3"].
        pages = [page([row("a", canonical=False, collection="by-key"), row("b", canonical=False, collection="by-album-id")],
                      [collection("by-key", "other-1", "First", 1), collection("other-2", "by-album-id", "Second", 1)])]
        data = self.run_and_read(pages)
        self.assertEqual({k: v["title"] for k, v in data["albums"].items()}, {"by-key": "First", "by-album-id": "Second"})

    def test_a_collection_on_a_later_page_titles_an_earlier_group(self):
        pages = [page([row("a", canonical=False, collection="c1")], resume="r"), page([], [collection("k", "c1", "Late", 1)])]
        self.assertEqual(self.run_and_read(pages)["albums"]["c1"]["title"], "Late")

    def test_a_single_collection_decodes_as_a_dict_not_a_list(self):
        raw = page([row("a", canonical=False, collection="c1")])
        raw["1"]["3"] = collection("k", "c1", "Solo", 1)
        self.assertEqual(self.run_and_read([raw])["albums"]["c1"]["title"], "Solo")

    def test_bytes_titles_are_decoded(self):
        pages = [page([row("a", canonical=False, collection="c1")], [collection("k", "c1", "Caf\u00e9".encode(), 1)])]
        self.assertEqual(self.run_and_read(pages)["albums"]["c1"]["title"], "Caf\u00e9")

    def test_a_group_without_a_title_is_counted_and_not_written(self):
        pages = [page([row("a", canonical=False, collection="c1"), row("b", canonical=False, collection="c2"), row("c", canonical=False, collection="c3")],
                      [collection("k", "c1", "", 1), collection("k2", "c2", "Named", 1)])]
        code, events, _ = self.snapshot(pages)
        data = self.read("s.json")
        self.assertEqual(list(data["albums"]), ["c2"])
        self.assertEqual(data["untitled"], 2)
        self.assertEqual(of_type(events, "snapshot")[0]["untitled"], 2)
        # The untitled albums themselves are kept apart from `albums`, with their members.
        self.assertEqual(sorted(data["untitled_albums"]), ["c1", "c3"])
        self.assertEqual({k: list(v["members"]) for k, v in data["untitled_albums"].items()}, {"c1": [dedup("a")], "c3": [dedup("c")]})
        self.assertEqual(data["untitled_albums"]["c1"]["total"], 1, "the collection's own total")
        self.assertEqual(data["untitled_albums"]["c3"]["total"], 1, "no collection at all: the entries read")
        self.assertTrue(all(isinstance(entry, str) and entry for v in data["untitled_albums"].values() for entry in v["members"].values()))

    def test_locked_items_are_flagged_and_counted(self):
        data, event = self.undecoded_snapshot([page([row("a", locked=True), row("b"), row("c", locked=True, trashed=5)])])
        self.assertEqual({k: v["l"] for k, v in data["items"].items()}, {dedup("a"): 1, dedup("b"): 0, dedup("c"): 1})
        self.assertEqual((data["locked"], event["locked"]), (2, 2))
        self.assertTrue(data["complete"], "locked items are normal, not a read problem")

    def test_each_album_records_its_type_and_the_field_numbers_of_its_entry(self):
        entry = collection("ck-1", "album-1", "Shared", 1, type_=7)
        entry["9"], entry["12"] = {"1": 1}, "x"
        data = self.undecoded_snapshot([page([row("a", canonical=False, collection="album-1")], [entry])])[0]
        self.assertEqual((data["albums"]["album-1"]["type"], data["albums"]["album-1"]["fields"]), (7, ["1", "2", "4", "9", "12"]))

    def test_the_snapshot_names_the_account_by_a_hash_of_its_lower_cased_address(self):
        import hashlib

        code, events, _ = self.snapshot([page([row("a")])], auth_data="androidId=abc&Email=Someone%40Example.COM&Token=t")
        expected = hashlib.sha256(b"someone@example.com").hexdigest()[:16]
        self.assertEqual(self.read("s.json")["account"], expected)
        self.assertNotIn("someone", json.dumps(self.read("s.json")).lower())

    def test_a_credential_without_an_address_gives_an_empty_account(self):
        self.snapshot([page([row("a")])], auth_data="androidId=abc&Token=t")
        self.assertEqual(self.read("s.json")["account"], "")

    def test_an_album_record_keeps_its_layout_and_none_of_its_text(self):
        record = collection("ck-1", "album-1", "A private title", 2)
        record["2"].update({"11": 1, "12": 1_700_000_000_000, "16": {"1": "someone@example.com", "2": b"\x01\x02"}})
        record["19"] = [{"1": "a name"}, {"1": "another"}, {"1": "x"}, {"1": "y"}]
        pages = [page([row("a"), row("a", canonical=False, collection="album-1")], [record])]
        shape = self.run_and_read(pages)["albums"]["album-1"]["shape"]
        self.assertEqual(shape, ["1=text(4)", "19=list(4)", "19[0].1=text(6)", "19[1].1=text(7)", "19[2].1=text(1)",
                                 "2.11=1", "2.12=number", "2.14.1=1", "2.16.1=text(19)", "2.16.2=bytes(2)", "2.5=text(15)", "2.7=2", "2.8=1",
                                 "4.2.3=text(7)"])
        self.assertNotIn("private", json.dumps(shape))
        self.assertNotIn("example", json.dumps(shape))

    def test_an_albums_sharing_state_is_read_from_its_record(self):
        def with_state(key, album_id, title, state):
            record = collection(key, album_id, title, 1)
            record["2"]["14"] = {"1": state, "2": 0, "3": 0}
            if state == "absent":
                del record["2"]["14"]
            return record
        states = {"Private": 1, "Shared": 2, "Odd": "2", "Flag": True, "Missing": "absent"}
        rows = [row("a")] + [row("a", canonical=False, collection=f"c-{title}") for title in states]
        pages = [page(rows, [with_state(f"k-{title}", f"c-{title}", title, state) for title, state in states.items()])]
        code, events, _ = self.snapshot(pages)
        data = self.read("s.json")
        self.assertEqual({a["title"]: a["sharing"] for a in data["albums"].values()},
                         {"Private": 1, "Shared": 2, "Odd": None, "Flag": None, "Missing": None})
        # Only the album whose record says private is not counted as shared.
        self.assertEqual(of_type(events, "snapshot")[0]["shared_albums"], 4)

    def test_an_album_counts_the_members_that_are_other_peoples_photos(self):
        pages = [page([row("a"), row("a", canonical=False, collection="c1"), row("b", canonical=False, collection="c1"),
                       row("c", canonical=False, collection="c1"), row("d", canonical=False, collection="c2")],
                      [collection("k1", "c1", "Shared", 3), collection("k2", "c2", "Mine", 1)])]
        pages[0]["_items"].append(row("d"))
        code, events, _ = self.snapshot(pages)
        data = self.read("s.json")
        self.assertEqual({a["title"]: a["others"] for a in data["albums"].values()}, {"Shared": 2, "Mine": 0})
        self.assertEqual(of_type(events, "snapshot")[0]["shared_albums"], 1)

    def test_an_album_entry_paired_with_an_unhashed_canonical_item_is_the_accounts_own(self):
        # gpmc gives a canonical row with no hash its media key as dedup key, so an album
        # entry that carries the hash never matches it; name, size and time pair them.
        own = row("p", dedup_key="mk-p")
        pages = [page([own, row("p", canonical=False, collection="c1"), row("q", canonical=False, collection="c1"),
                       row("r", canonical=False, collection="c2", size=99)],
                      [collection("k1", "c1", "Mine", 2), collection("k2", "c2", "Other", 1)])]
        pages[0]["_items"].append(row("r", dedup_key="mk-r"))
        code, events, _ = self.snapshot(pages)
        data = self.read("s.json")
        # q has no canonical item: someone else's; r differs in size from its unhashed canonical row, so it is not paired
        self.assertEqual({a["title"]: a["others"] for a in data["albums"].values()}, {"Mine": 1, "Other": 1})
        # The members counted are named, so that which photos they are can be looked into.
        self.assertEqual({a["title"]: a["unmatched"] for a in data["albums"].values()}, {"Mine": [dedup("q")], "Other": [dedup("r")]})
        self.assertIn(dedup("p"), data["album_only"], "still copyable")
        self.assertEqual(data["unhashed"], 2)

    def test_an_album_of_only_paired_entries_is_not_shared(self):
        pages = [page([row("p", dedup_key="mk-p"), row("p", canonical=False, collection="c1")], [collection("k1", "c1", "Mine", 1)])]
        code, events, _ = self.snapshot(pages)
        self.assertEqual(self.read("s.json")["albums"]["c1"]["others"], 0)
        self.assertEqual(of_type(events, "snapshot")[0]["shared_albums"], 0)

    def undecoded_snapshot(self, raw_pages):
        code, events, _ = self.snapshot(raw_pages)
        self.assertEqual(code, 0)
        return self.read("s.json"), of_type(events, "snapshot")[0]

    def test_a_collection_that_decoded_wrongly_is_counted_and_makes_the_snapshot_incomplete(self):
        good = collection("k2", "c2", "Named", 1)
        shapes = {
            "dict title": collection("k1", "c1", {"10": 97}, 1),
            "shifted title": {"1": "k1", "2": {"5-1": "Trip", "7": 1, "8": 1}, "4": {"2": {"3": "c1"}}},
            "dict key": collection({"8": [1]}, "c1", "T", 1),
            "stringified id": collection("k1", "{'8': [1]}", "T", 1),
            "total of another type": {"1": "k1", "2": {"5": "T", "7": "x", "8": 1}, "4": {"2": {"3": "c1"}}},
            "alternate album id": {"1": "k1", "2": {"5": "T", "7": 1, "8": 1}, "4": {"2": {"3": "c1", "3-1": "x"}}},
            "no id at all": {"2": {"5": "T", "7": 1, "8": 1}},
        }
        for name, bad in shapes.items():
            with self.subTest(name):
                data, event = self.undecoded_snapshot([page([row("a", canonical=False, collection="c2")], [bad, good])])
                self.assertEqual((data["undecoded"], event["undecoded"], data["complete"], event["complete"]), (1, 1, False, False))
                self.assertEqual({a["title"] for a in data["albums"].values()}, {"Named"})

    def test_an_item_that_decoded_wrongly_is_counted_not_hashed_or_dropped_silently(self):
        for name, bad in {"stringified dedup": row("b", dedup_key="{'8': [1, 2]}"), "stringified media key": row("b", key="{'1': 2}"),
                          "dict media key": row("b", key={"1": 2})}.items():
            with self.subTest(name):
                data, event = self.undecoded_snapshot([page([row("a"), bad])])
                self.assertEqual((data["undecoded"], data["unhashed"], data["complete"]), (1, 0, False))
                self.assertEqual(list(data["items"]), [dedup("a")])

    def test_an_alternate_type_key_on_a_read_field_of_a_raw_item_is_counted(self):
        raw = page([row("a")])
        raw["1"]["2"] = [{"1": "mk-a", "2": {"4": "a", "21": {"1": "x"}, "21-1": 5}}, {"1": "mk-b", "2": {"4": "b", "13": {"1-1": 3}}},
                         {"1": "mk-c", "2": {"4": "c", "99-1": 3}}, {"1": "mk-d", "2": {"4": "d", "7-1": {}}}, "not a dict"]
        data, _ = self.undecoded_snapshot([raw])
        # the first, second and fourth have an alternate key on a field read, the fifth is not an entry
        self.assertEqual((data["undecoded"], data["complete"]), (4, False))

    def test_every_field_the_snapshot_reads_is_guarded_against_alternate_types_and_wrong_types(self):
        shapes = {
            "locked as varint": {"39-1": 1}, "locked inner": {"39": {"1-1": "x"}}, "locked a dict": {"39": {"1": {"2": 1}}},
            "props alternate": {"5-1": {"1": 27}}, "props inner": {"5": [{"1-1": 27}]}, "trash": {"16-1": 5}, "trash inner": {"16": {"3-1": "x"}},
            "archived": {"29-1": 1}, "favourite": {"31": {"1-1": 1}}, "quota": {"35": {"2-1": "x"}}, "quota bytes": {"35": {"2": b"x"}},
            "time as bytes": {"7": b"x"}, "size alternate": {"10-1": b"x"}}
        for name, extra in shapes.items():
            with self.subTest(name):
                raw = page([row("a")])
                raw["1"]["2"] = [{"1": "mk-a", "2": {"4": "a", **extra}}]
                data, _ = self.undecoded_snapshot([raw])
                self.assertEqual((data["undecoded"], data["complete"]), (1, False))
        raw = page([row("a")])
        raw["1"]["2"] = [{"1": "mk-a", "2": {"4": "a", "5": [{"1": 27}, {"1": 3}], "7": 5, "10": 6, "16": {"3": 0}, "29": {"1": 1}, "31": {"1": 0},
                                              "35": {"2": 9}, "39": {"1": 0}}}, {"2": {"4": "no key"}}]
        data, _ = self.undecoded_snapshot([raw])
        self.assertEqual(data["undecoded"], 1, "only the item without a key")

    def test_unhashed_items_are_normal_and_do_not_block_completeness(self):
        data, _ = self.undecoded_snapshot([page([row("a"), row("b", dedup_key="mk-b")])])
        self.assertEqual((data["unhashed"], data["undecoded"], data["complete"]), (1, 0, True))

    def test_items_whose_dedup_key_is_not_a_content_hash_are_left_out_and_counted(self):
        pages = [page([row("a"), row("b", dedup_key="mk-b"), row("c", dedup_key="short"), row("d", canonical=False, collection="c1", dedup_key="mk-entry")],
                      [collection("k", "c1", "T", 1)])]
        code, events, _ = self.snapshot(pages)
        data = self.read("s.json")
        self.assertEqual(list(data["items"]), [dedup("a")])
        self.assertEqual(data["albums"], {})
        self.assertEqual(data["unhashed"], 3)
        self.assertEqual(of_type(events, "snapshot")[0]["unhashed"], 3)

    def test_a_deletion_on_a_later_page_removes_the_item(self):
        pages = [page([row("a"), row("b")], resume="r"), page([], deletions=["mk-a"])]
        self.assertEqual(list(self.run_and_read(pages)["items"]), [dedup("b")])

    def test_an_unpageable_library_is_marked_incomplete_not_looped_on(self):
        pages = [page([row("a")], resume="r"), page([row("b")], resume="r")]
        data = self.run_and_read(pages)
        self.assertFalse(data["complete"])

    def test_an_empty_library_is_a_valid_snapshot(self):
        data = self.run_and_read([page()])
        self.assertEqual((data["items"], data["albums"], data["complete"]), ({}, {}, True))

    def test_the_request_is_checked_before_any_sign_in(self):
        for request in ({"command": "snapshot", "auth_data": AUTH}, {"command": "snapshot", "auth_data": AUTH, "out": "relative.json"},
                        {"command": "snapshot", "auth_data": AUTH, "out": ""}, {"command": "snapshot", "auth_data": AUTH, "out": 5}):
            code, events, calls = run(request, LibraryClient([page()]))
            self.assertEqual(code, gpmc_bridge.EXIT_REQUEST, request)
            self.assertEqual(events[-1]["type"], "fatal")
            self.assertEqual(events[-1]["kind"], "request")
            self.assertEqual(calls, [])

    def test_a_missing_auth_data_is_a_request_error(self):
        code, events, _ = run({"command": "snapshot", "out": self.path("s.json")}, LibraryClient([page()]))
        self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_REQUEST, "request"))

    def test_nothing_is_written_when_a_page_fails(self):
        client = LibraryClient([page([row("a")], resume="r")], error=(1, RuntimeError("boom")))
        code, events, _ = run({"command": "snapshot", "auth_data": AUTH, "out": self.path("s.json")}, client)
        self.assertEqual(code, gpmc_bridge.EXIT_INTERNAL)
        self.assertEqual(events[-1]["type"], "fatal")
        self.assertFalse(Path(self.path("s.json")).exists())

    def test_a_429_ends_the_request_as_rate_limit(self):
        class Http429(Exception):
            response = SimpleNamespace(status_code=429)

        client = LibraryClient([page([row("a")], resume="r")], error=(1, Http429("429")))
        code, events, _ = run({"command": "snapshot", "auth_data": AUTH, "out": self.path("s.json")}, client)
        self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_RATE_LIMIT, "rate_limit"))

    def test_a_stop_between_pages_ends_with_stopped_and_writes_nothing(self):
        stop = gpmc_bridge.StopSignal()
        client = LibraryClient([page([row("a")], resume="r"), page([row("b")])])
        original = client.api.get_library_state

        def state(token=""):
            result = original(token)
            stop.requested = True
            return result

        client.api.get_library_state = state
        code, events, _ = run({"command": "snapshot", "auth_data": AUTH, "out": self.path("s.json")}, client, stop=stop)
        self.assertEqual((code, events[-1]["type"]), (gpmc_bridge.EXIT_STOPPED, "stopped"))
        self.assertFalse(Path(self.path("s.json")).exists())

    def test_the_snapshot_is_the_same_through_a_serve_session(self):
        import test_uplink

        pages = [page([row("a")], [])]
        with mock.patch.object(gpmc_bridge, "_db_update_parser", lambda: parse):
            code, events, calls = test_uplink.serve(
                [{"command": "snapshot", "auth_data": AUTH, "out": self.path("s.json")}], LibraryClient(pages))
        self.assertEqual(code, 0)
        (reply_code, reply), = test_uplink.answers(events)
        self.assertEqual((reply_code, reply[-1]["type"]), (0, "done"))
        self.assertEqual(list(self.read("s.json")["items"]), [dedup("a")])

    def test_no_secret_reaches_an_event(self):
        code, events, _ = self.snapshot([page([row("a")])])
        self.assertNotIn("Token", json.dumps(events))
        self.assertNotIn(AUTH, json.dumps(events))


class PlanCommandTests(Scratch):
    def files(self, source=None, target=None):
        from test_replicate_plan import item, snapshot

        self.write("source.json", source or snapshot([("a", item("a"))]))
        self.write("target.json", target or snapshot())

    def request(self, **extra):
        return {"command": "replicate-plan", "source": self.path("source.json"), "target": self.path("target.json"),
                "ledger": self.path("ledger.json"), "out": self.path("plan.json"), **extra}

    def test_plans_from_files_without_auth_or_a_client(self):
        self.files()
        code, events, calls = run(self.request())
        self.assertEqual(code, gpmc_bridge.EXIT_OK)
        self.assertEqual(calls, [], "no client is built")
        plan = self.read("plan.json")
        self.assertEqual([c["dedup"] for c in plan["copy"]], ["a"])
        self.assertEqual(mode(self.path("plan.json")), PRIVATE_MODE)
        event = of_type(events, "plan")[0]
        self.assertEqual((event["summary"], event["alarm"], event["path"]), (plan["summary"], False, self.path("plan.json")))
        self.assertEqual(set(event["skipped"]), {"target_trashed", "untitled_albums", "unhashed", "locked", "unreadable"})
        self.assertEqual(event["held"], {"removals": None, "album_create": None})
        self.assertEqual(events[-1]["type"], "done")

    def test_the_plan_carries_both_accounts_and_a_ledger_of_another_pair_is_refused(self):
        from test_replicate_plan import item, snapshot

        self.files({**snapshot([("a", item("a"))]), "account": "aaaaaaaaaaaaaaaa"}, {**snapshot(), "account": "bbbbbbbbbbbbbbbb"})
        self.write("ledger.json", {"v": 1, "written_at": "t", "library": [], "albums": {}, "source_account": "aaaaaaaaaaaaaaaa",
                                   "target_account": "bbbbbbbbbbbbbbbb"})
        code, events, _ = run(self.request())
        self.assertEqual(code, gpmc_bridge.EXIT_OK, events[-1])
        plan = self.read("plan.json")
        self.assertEqual((plan["source_account"], plan["target_account"]), ("aaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbb"))
        for side in ("source", "target"):
            with self.subTest(side):
                self.write("ledger.json", {"v": 1, "written_at": "t", "library": [], "albums": {}, f"{side}_account": "cccccccccccccccc"})
                code, events, _ = run(self.request())
                self.assertEqual((code, events[-1]["type"], events[-1]["kind"]), (gpmc_bridge.EXIT_REQUEST, "fatal", "request"))
                self.assertIn(side, events[-1]["message"])

    def test_a_ledger_with_no_accounts_is_planned_against_any_pair(self):
        self.files()
        self.write("ledger.json", {"v": 1, "written_at": "t", "library": [], "albums": {}})
        self.assertEqual(run(self.request())[0], gpmc_bridge.EXIT_OK)

    def test_a_missing_ledger_means_additive_only(self):
        self.files()
        run(self.request())
        self.assertEqual(self.read("plan.json")["removals"]["trash"], [])

    def test_a_ledger_enables_removals(self):
        from test_replicate_plan import item, snapshot

        self.files(snapshot(), snapshot([("gone", item("gone"))]))
        self.write("ledger.json", {"v": 1, "written_at": "t", "library": ["gone"], "albums": {}})
        run(self.request())
        self.assertEqual([r["dedup"] for r in self.read("plan.json")["removals"]["trash"]], ["gone"])

    def test_scopes_are_honoured_and_checked(self):
        self.files()
        run(self.request(scopes={"photos": False}))
        self.assertEqual(self.read("plan.json")["copy"], [])
        for bad in ({"photos": "yes"}, {"nonsense": True}, [], "all"):
            code, events, _ = run(self.request(scopes=bad))
            self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_REQUEST, "request"), bad)

    def test_bad_requests_are_refused_before_anything_is_written(self):
        self.files()
        for patch in ({"source": "relative.json"}, {"out": "plan.json"}, {"ledger": 3}, {"target": self.path("missing.json")}):
            code, events, _ = run({**self.request(), **patch})
            self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_REQUEST, "request"), patch)
        self.assertFalse(Path(self.path("plan.json")).exists())

    def test_a_file_that_is_not_a_snapshot_is_refused(self):
        self.files()
        self.write("source.json", {"hello": "world"})
        code, events, _ = run(self.request())
        self.assertEqual((code, events[-1]["kind"]), (gpmc_bridge.EXIT_REQUEST, "request"))
        Path(self.path("source.json")).write_text("{not json")
        self.assertEqual(run(self.request())[0], gpmc_bridge.EXIT_REQUEST)

    def test_a_ledger_that_is_not_a_ledger_is_refused_rather_than_ignored(self):
        self.files()
        self.write("ledger.json", {"hello": "world"})
        self.assertEqual(run(self.request())[0], gpmc_bridge.EXIT_REQUEST)

    def test_it_runs_in_a_serve_session_without_a_client(self):
        import test_uplink

        self.files()
        code, events, calls = test_uplink.serve([self.request()], clients=[AssertionError("a client must not be made")])
        self.assertEqual(code, 0)
        self.assertEqual(calls, [])
        (reply_code, reply), = test_uplink.answers(events)
        self.assertEqual((reply_code, reply[-1]["type"]), (0, "done"))


if __name__ == "__main__":
    unittest.main()
