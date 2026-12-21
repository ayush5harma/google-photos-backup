"""The Replicate planner: snapshot dicts and a ledger in, a plan out, no I/O.

Every rule of docs/REPLICATE.md has a test here. The helpers build snapshots in
the shape `snapshot` writes, with short dedup keys: the planner never looks
inside a key, only compares them.
"""

import copy
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import replicate  # noqa: E402

ALL = {"photos": True, "albums": True, "archive": True, "favourites": True, "removals": True}


def item(key, *, archived=0, favourite=0, trashed=0, name=None, size=10, time=1000, locked=0, unreadable=0):
    row = {"k": f"mk-{key}", "n": name or f"{key}.jpg", "s": size, "t": time, "a": archived, "f": favourite, "x": trashed, "q": 0, "l": locked}
    if unreadable:
        row["u"] = 1
    return row


def snapshot(items=(), albums=None, album_only=None, complete=True, untitled=0, unhashed=0, taken="2026-12-20T00:00:00Z", undecoded=0,
             untitled_albums=None):
    items = {key: value for key, value in items}
    data = {"v": 1, "taken_at": taken, "complete": complete and not undecoded, "items": items,
            "albums": albums or {}, "album_only": album_only or {}, "untitled": untitled, "unhashed": unhashed,
            "undecoded": undecoded, "locked": sum(1 for value in items.values() if value.get("l"))}
    if untitled_albums is not None:
        # {"<album id>": [member dedup keys]}, with `untitled` counting them unless given
        data["untitled_albums"] = {aid: {"total": len(members), "members": {key: f"entry-{aid}-{key}" for key in members}}
                                   for aid, members in untitled_albums.items()}
        data["untitled"] = untitled or len(untitled_albums)
    return data


def album(title, members, total=None, type_=1, others=0, **extra):
    """Without `sharing` this is the shape of a read by 0.9.1 or earlier; with it, of a read
    that took the album record's own sharing state (1 is private)."""
    return {"title": title, "total": len(members) if total is None else total, "type": type_, "others": others,
            "members": {key: f"entry-{title}-{key}" for key in members}, **extra}


def ledger(library=(), albums=None):
    return {"v": 1, "written_at": "2026-12-01T00:00:00Z", "library": list(library), "albums": albums or {}}


def plan(source, target, led=None, scopes=None):
    return replicate.plan_replicate(source, target, led, {**ALL, **(scopes or {})})


def copied(result):
    return [entry["dedup"] for entry in result["copy"]]


class CopyTests(unittest.TestCase):
    def test_copies_what_the_target_lacks(self):
        source = snapshot([("a", item("a")), ("b", item("b", name="IMG_B.HEIC", size=7, time=5))])
        target = snapshot([("a", item("a"))])
        result = plan(source, target)
        self.assertEqual(result["copy"], [{"dedup": "b", "key": "mk-b", "name": "IMG_B.HEIC", "size": 7, "time": 5, "album_only": False}])
        self.assertEqual(result["summary"]["copy"], 1)
        self.assertEqual(result["summary"]["copy_bytes"], 7)

    def test_a_source_item_in_the_trash_is_not_copied(self):
        source = snapshot([("a", item("a", trashed=1))])
        self.assertEqual(plan(source, snapshot())["copy"], [])

    def test_an_item_the_target_trashed_is_never_restored_and_is_counted(self):
        source = snapshot([("a", item("a")), ("b", item("b"))])
        target = snapshot([("a", item("a", trashed=1))])
        result = plan(source, target)
        self.assertEqual(copied(result), ["b"])
        self.assertEqual(result["skipped"]["target_trashed"], 1)

    def test_a_trashed_target_item_does_not_count_as_held(self):
        # Nothing is added to an album from it, and archive flags are not set on it.
        source = snapshot([("a", item("a", archived=1))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a", trashed=1))])
        result = plan(source, target)
        self.assertEqual(result["albums"], [])
        self.assertEqual(result["archive"]["set"], [])

    def test_album_only_items_are_copied_with_the_albums_scope(self):
        source = snapshot([], albums={"s1": album("Shared", ["z"])}, album_only={"z": {"n": "Z.JPG", "s": 3, "t": 9}})
        result = plan(source, snapshot())
        self.assertEqual(result["copy"], [{"dedup": "z", "key": "entry-Shared-z", "name": "Z.JPG", "size": 3, "time": 9, "album_only": True}])
        self.assertEqual(result["albums"][0]["add"], ["z"])

    def test_album_only_items_are_left_alone_without_the_albums_scope(self):
        source = snapshot([], albums={"s1": album("Shared", ["z"])}, album_only={"z": {"n": "Z.JPG", "s": 3, "t": 9}})
        self.assertEqual(plan(source, snapshot(), scopes={"albums": False})["copy"], [])

    def test_an_album_only_item_the_target_trashed_is_skipped(self):
        source = snapshot([], albums={"s1": album("Shared", ["z"])}, album_only={"z": {"n": "Z", "s": 3, "t": 9}})
        target = snapshot([("z", item("z", trashed=1))])
        result = plan(source, target)
        self.assertEqual(result["copy"], [])
        self.assertEqual(result["skipped"]["target_trashed"], 1)

    def test_an_album_only_item_in_two_albums_is_copied_once(self):
        source = snapshot([], albums={"s1": album("A", ["z"]), "s2": album("B", ["z"])}, album_only={"z": {"n": "Z", "s": 3, "t": 9}})
        self.assertEqual(copied(plan(source, snapshot())), ["z"])

    def test_a_member_whose_canonical_item_is_trashed_in_the_source_is_not_album_only(self):
        source = snapshot([("a", item("a", trashed=1))], albums={"s1": album("Trip", ["a"])})
        self.assertEqual(plan(source, snapshot())["copy"], [])

    def test_the_photos_scope_off_copies_nothing_from_the_library(self):
        source = snapshot([("a", item("a"))])
        self.assertEqual(plan(source, snapshot(), scopes={"photos": False})["copy"], [])

    def test_the_copy_order_is_capture_time_then_key(self):
        source = snapshot([("b", item("b", time=1)), ("a", item("a", time=2)), ("c", item("c", time=1))])
        self.assertEqual(copied(plan(source, snapshot())), ["b", "c", "a"])

    def test_skipped_counts_carry_the_snapshots_own(self):
        result = plan(snapshot(untitled=3, unhashed=2), snapshot())
        self.assertEqual((result["skipped"]["untitled_albums"], result["skipped"]["unhashed"]), (3, 2))


class AlbumTests(unittest.TestCase):
    def test_an_album_the_target_lacks_is_created_with_the_members_that_will_exist(self):
        source = snapshot([("a", item("a")), ("b", item("b"))], albums={"s1": album("Trip", ["a", "b"])})
        target = snapshot([("a", item("a"))])
        result = plan(source, target)
        self.assertEqual(result["albums"], [{"source": "s1", "title": "Trip", "target": None, "add": ["a", "b"], "partial": False,
                                             "matched": "new", "held": None}])
        self.assertEqual(result["summary"]["albums_create"], 1)
        self.assertEqual(result["summary"]["album_adds"], 2)

    def test_add_is_limited_to_members_that_exist_or_will_exist(self):
        # "ghost" is in the album, the target trashed it, so it is not copied
        # and is not in the target library either.
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a", "ghost"])})
        target = snapshot([("ghost", item("ghost", trashed=1))])
        self.assertEqual(plan(source, target)["albums"][0]["add"], ["a"])

    def test_without_the_photos_scope_only_members_already_held_are_added(self):
        source = snapshot([("a", item("a")), ("b", item("b"))], albums={"s1": album("Trip", ["a", "b"])})
        target = snapshot([("a", item("a"))])
        result = plan(source, target, scopes={"photos": False})
        self.assertEqual(result["albums"][0]["add"], ["a"])

    def test_the_ledger_mapping_wins_over_a_title_match(self):
        source = snapshot([("a", item("a")), ("b", item("b"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a")), ("b", item("b"))], albums={"t-title": album("Trip", ["a"]), "t-mapped": album("Renamed", ["b"])})
        led = ledger(["a", "b"], {"s1": {"target": "t-mapped", "title": "Trip", "members": ["b"]}})
        result = plan(source, target, led)
        self.assertEqual(result["albums"][0]["target"], "t-mapped")
        self.assertEqual(result["albums"][0]["add"], ["a"])

    def test_a_ledger_target_named_by_the_albums_key_is_found(self):
        # create_album returns the collection's key; a later snapshot groups
        # the album under whichever id its entries carry.
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"])})
        renamed = album("Not the same title", ["a"])
        renamed["key"] = "created-id"
        target = snapshot([("a", item("a"))], albums={"group-id": renamed})
        led = ledger(["a"], {"s1": {"target": "created-id", "title": "Trip", "members": ["a"]}})
        self.assertEqual(plan(source, target, led)["albums"][0]["target"], "group-id")

    def test_a_ledger_mapping_to_a_vanished_album_falls_back_to_the_title(self):
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a"))], albums={"t2": album("Trip", [])})
        led = ledger(["a"], {"s1": {"target": "gone", "title": "Trip", "members": ["a"]}})
        self.assertEqual(plan(source, target, led)["albums"][0]["target"], "t2")

    def test_a_unique_title_is_taken_whatever_the_overlap(self):
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a"))], albums={"t1": album("Trip", [])})
        self.assertEqual(plan(source, target)["albums"][0]["target"], "t1")

    def test_titles_are_compared_exactly(self):
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a"))], albums={"t1": album("trip", ["a"])})
        self.assertIsNone(plan(source, target)["albums"][0]["target"])

    def test_duplicate_titles_on_the_target_go_to_the_one_sharing_most_members(self):
        source = snapshot([(k, item(k)) for k in "abcd"], albums={"s1": album("Trip", ["a", "b", "c"])})
        target = snapshot([(k, item(k)) for k in "abcd"],
                          albums={"t1": album("Trip", ["d"]), "t2": album("Trip", ["a", "b"]), "t3": album("Trip", ["a"])})
        result = plan(source, target)
        self.assertEqual(result["albums"][0]["target"], "t2")
        self.assertEqual(result["albums"][0]["add"], ["c"])

    def test_an_overlap_tie_goes_to_the_larger_then_the_smaller_id(self):
        source = snapshot([(k, item(k)) for k in "ab"], albums={"s1": album("Trip", ["a"])})
        larger = snapshot([(k, item(k)) for k in "ab"], albums={"t1": album("Trip", ["a"]), "t2": album("Trip", ["a", "b"])})
        self.assertEqual(plan(source, larger)["albums"][0]["target"], "t2")
        equal = snapshot([(k, item(k)) for k in "ab"], albums={"t9": album("Trip", ["a"]), "t2": album("Trip", ["a"])})
        self.assertEqual(plan(source, equal)["albums"][0]["target"], "t2")

    def test_two_source_albums_with_one_title_take_two_target_albums_largest_first(self):
        source = snapshot([(k, item(k)) for k in "abc"],
                          albums={"small": album("Trip", ["c"]), "big": album("Trip", ["a", "b"])})
        target = snapshot([(k, item(k)) for k in "abc"], albums={"t1": album("Trip", ["c"]), "t2": album("Trip", ["a", "b"])})
        by_source = {entry["source"]: entry["target"] for entry in plan(source, target)["albums"]}
        self.assertEqual(by_source, {"big": "t2", "small": "t1"})

    def test_a_third_album_with_the_same_title_is_created_when_the_target_has_two(self):
        source = snapshot([(k, item(k)) for k in "abc"],
                          albums={"s1": album("Trip", ["a", "b"]), "s2": album("Trip", ["c"]), "s3": album("Trip", ["a"])})
        target = snapshot([(k, item(k)) for k in "abc"], albums={"t1": album("Trip", ["a", "b"]), "t2": album("Trip", ["c"])})
        by_source = {entry["source"]: entry["target"] for entry in plan(source, target)["albums"]}
        self.assertEqual(by_source, {"s1": "t1", "s2": "t2", "s3": None})

    def test_a_ledger_mapped_target_is_not_stolen_by_a_title_match(self):
        source = snapshot([(k, item(k)) for k in "ab"], albums={"s1": album("Trip", ["a"]), "s2": album("Trip", ["b"])})
        target = snapshot([(k, item(k)) for k in "ab"], albums={"t1": album("Trip", ["b"]), "t2": album("Trip", ["a"])})
        led = ledger("ab", {"s1": {"target": "t1", "title": "Trip", "members": []}})
        by_source = {entry["source"]: entry["target"] for entry in plan(source, target, led)["albums"]}
        self.assertEqual(by_source, {"s1": "t1", "s2": "t2"})

    def test_untitled_and_empty_source_albums_are_not_planned(self):
        # The snapshot never writes an album without a title; an album with no
        # members is not in the snapshot either, so only a hand-made file can
        # hold either, and the planner still must not act on it.
        source = snapshot([("a", item("a"))], albums={"s1": album("", ["a"]), "s2": album("Empty", [])})
        self.assertEqual(plan(source, snapshot())["albums"], [])

    def test_an_album_nothing_can_be_added_to_and_with_no_target_is_not_created(self):
        source = snapshot([], albums={"s1": album("Trip", ["ghost"])})
        target = snapshot([("ghost", item("ghost", trashed=1))])
        self.assertEqual(plan(source, target)["albums"], [])

    def test_a_mapped_album_with_nothing_to_add_stays_in_the_plan(self):
        # So that the apply step records the pairing in the ledger.
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a"))], albums={"t1": album("Trip", ["a"])})
        result = plan(source, target)
        self.assertEqual(result["albums"], [{"source": "s1", "title": "Trip", "target": "t1", "add": [], "partial": False,
                                             "matched": "title", "held": None}])
        self.assertEqual(result["summary"]["albums_fill"], 0)

    def test_partial_when_the_members_read_differ_from_the_total(self):
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"], total=5)})
        self.assertTrue(plan(source, snapshot())["albums"][0]["partial"])

    def test_the_albums_scope_off_plans_no_album(self):
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"])})
        self.assertEqual(plan(source, snapshot(), scopes={"albums": False})["albums"], [])


class FlagTests(unittest.TestCase):
    def test_archive_and_favourite_follow_the_source_in_both_directions(self):
        source = snapshot([("a", item("a", archived=1)), ("b", item("b", archived=0)), ("c", item("c", favourite=1)), ("d", item("d"))])
        target = snapshot([("a", item("a")), ("b", item("b", archived=1)), ("c", item("c")), ("d", item("d", favourite=1))])
        result = plan(source, target)
        self.assertEqual(result["archive"], {"set": ["a"], "clear": ["b"]})
        self.assertEqual(result["favourite"], {"set": ["c"], "clear": ["d"]})
        self.assertEqual((result["summary"]["archive"], result["summary"]["favourite"]), (2, 2))

    def test_copied_items_get_the_source_flags(self):
        source = snapshot([("a", item("a", archived=1, favourite=1)), ("b", item("b"))])
        result = plan(source, snapshot())
        self.assertEqual(result["archive"], {"set": ["a"], "clear": []})
        self.assertEqual(result["favourite"], {"set": ["a"], "clear": []})

    def test_flags_of_items_not_copied_are_left_alone(self):
        source = snapshot([("a", item("a", archived=1))])
        result = plan(source, snapshot(), scopes={"photos": False})
        self.assertEqual(result["archive"]["set"], [])

    def test_each_scope_switch_empties_its_part(self):
        source = snapshot([("a", item("a", archived=1, favourite=1))])
        target = snapshot([("a", item("a"))])
        self.assertEqual(plan(source, target, scopes={"archive": False})["archive"], {"set": [], "clear": []})
        self.assertEqual(plan(source, target, scopes={"favourites": False})["favourite"], {"set": [], "clear": []})


class RemovalTests(unittest.TestCase):
    def test_nothing_is_removed_without_a_ledger(self):
        source = snapshot()
        target = snapshot([("extra", item("extra"))], albums={"t1": album("Trip", ["extra"])})
        result = plan(source, target, None)
        self.assertEqual(result["removals"], {"trash": [], "album": [], "albums_deleted": [], "alarm": False})

    def test_an_item_the_target_has_extra_is_not_a_removal_even_with_a_ledger(self):
        target = snapshot([("extra", item("extra"))])
        self.assertEqual(plan(snapshot(), target, ledger([]))["removals"]["trash"], [])

    def test_an_item_gone_from_the_source_is_trashed_on_the_target(self):
        source = snapshot([("kept", item("kept"))])
        target = snapshot([("kept", item("kept")), ("gone", item("gone", name="OLD.JPG"))])
        result = plan(source, target, ledger(["kept", "gone"]))
        self.assertEqual(result["removals"]["trash"], [{"dedup": "gone", "name": "OLD.JPG"}])
        self.assertEqual(result["summary"]["trash"], 1)

    def test_an_item_the_source_trashed_is_trashed_on_the_target(self):
        source = snapshot([("a", item("a", trashed=1))])
        target = snapshot([("a", item("a"))])
        self.assertEqual([r["dedup"] for r in plan(source, target, ledger(["a"]))["removals"]["trash"]], ["a"])

    def test_an_item_already_gone_from_the_target_is_not_listed(self):
        self.assertEqual(plan(snapshot(), snapshot(), ledger(["gone"]))["removals"]["trash"], [])

    def test_an_item_the_target_already_trashed_is_not_listed(self):
        target = snapshot([("gone", item("gone", trashed=1))])
        self.assertEqual(plan(snapshot(), target, ledger(["gone"]))["removals"]["trash"], [])

    def test_an_album_member_the_source_dropped_is_an_album_removal(self):
        source = snapshot([("a", item("a")), ("b", item("b"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a")), ("b", item("b", name="B.JPG"))], albums={"t1": album("Trip", ["a", "b"])})
        led = ledger("ab", {"s1": {"target": "t1", "title": "Trip", "members": ["a", "b"]}})
        result = plan(source, target, led)
        self.assertEqual(result["removals"]["album"], [{"source": "s1", "target": "t1", "title": "Trip", "dedup": "b", "name": "B.JPG"}])
        self.assertEqual(result["removals"]["trash"], [])
        self.assertEqual(result["summary"]["album_removals"], 1)

    def test_a_member_the_target_added_by_hand_is_not_removed(self):
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a")), ("h", item("h"))], albums={"t1": album("Trip", ["a", "h"])})
        led = ledger("a", {"s1": {"target": "t1", "title": "Trip", "members": ["a"]}})
        self.assertEqual(plan(source, target, led)["removals"]["album"], [])

    def test_a_partial_source_album_removes_nothing(self):
        source = snapshot([("a", item("a")), ("b", item("b"))], albums={"s1": album("Trip", ["a"], total=2)})
        target = snapshot([("a", item("a")), ("b", item("b"))], albums={"t1": album("Trip", ["a", "b"])})
        led = ledger("ab", {"s1": {"target": "t1", "title": "Trip", "members": ["a", "b"]}})
        self.assertEqual(plan(source, target, led)["removals"]["album"], [])

    def test_an_item_planned_for_the_trash_is_not_also_an_album_removal(self):
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a")), ("b", item("b"))], albums={"t1": album("Trip", ["a", "b"])})
        led = ledger("ab", {"s1": {"target": "t1", "title": "Trip", "members": ["a", "b"]}})
        result = plan(source, target, led)
        self.assertEqual([r["dedup"] for r in result["removals"]["trash"]], ["b"])
        # Trashing it takes it out of the target's albums; listing it twice would show it twice.
        self.assertEqual(result["removals"]["album"], [])
        self.assertEqual((result["summary"]["trash"], result["summary"]["album_removals"]), (1, 0))

    def test_a_member_dropped_from_an_album_but_still_in_the_library_stays_an_album_removal(self):
        source = snapshot([("a", item("a")), ("b", item("b")), ("c", item("c"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a")), ("b", item("b")), ("c", item("c"))], albums={"t1": album("Trip", ["a", "b", "c"])})
        led = ledger("abc", {"s1": {"target": "t1", "title": "Trip", "members": ["a", "b", "c"]}})
        result = plan(source, target, led)
        self.assertEqual([r["dedup"] for r in result["removals"]["album"]], ["b", "c"])
        self.assertEqual(result["removals"]["trash"], [])

    def test_albums_the_source_no_longer_has_are_named_and_not_acted_on(self):
        target = snapshot([("a", item("a"))], albums={"t1": album("Old trip", ["a"])})
        led = ledger("a", {"s1": {"target": "t1", "title": "Old trip", "members": ["a"]}})
        result = plan(snapshot([("a", item("a"))]), target, led)
        self.assertEqual(result["removals"]["albums_deleted"], ["Old trip"])
        self.assertEqual(result["removals"]["album"], [])

    def test_the_alarm_threshold_is_fifty_or_five_percent_of_the_ledger_library(self):
        def removals_of(library_size, gone):
            keys = [f"k{i:05d}" for i in range(library_size)]
            target = snapshot([(k, item(k)) for k in keys])
            source = snapshot([(k, item(k)) for k in keys[gone:]])
            return plan(source, target, ledger(keys))["removals"]

        self.assertFalse(removals_of(100, 50)["alarm"])
        self.assertTrue(removals_of(100, 51)["alarm"])
        # 5 percent of 2,000 is 100: above 50, so the percentage rules.
        self.assertFalse(removals_of(2000, 100)["alarm"])
        self.assertTrue(removals_of(2000, 101)["alarm"])

    def test_the_removals_scope_off_empties_the_removals(self):
        target = snapshot([("gone", item("gone"))])
        result = plan(snapshot(complete=False), target, ledger(["gone"]), scopes={"removals": False})
        self.assertEqual(result["removals"], {"trash": [], "album": [], "albums_deleted": [], "alarm": False})


class ShapeAndIdempotenceTests(unittest.TestCase):
    def test_the_plan_carries_both_snapshot_times_and_a_summary(self):
        result = plan(snapshot(taken="2026-12-20T01:00:00Z"), snapshot(taken="2026-12-20T02:00:00Z"))
        self.assertEqual((result["v"], result["source_taken_at"], result["target_taken_at"]), (1, "2026-12-20T01:00:00Z", "2026-12-20T02:00:00Z"))
        self.assertEqual(set(result["summary"]), {"copy", "copy_bytes", "albums_create", "albums_fill", "title_fills", "title_fill_adds", "albums_held_shared",
                                                      "albums_held_untitled", "albums_unread", "album_adds", "archive", "favourite", "trash", "album_removals"})
        self.assertTrue(replicate.is_empty(result))

    def test_the_planner_changes_none_of_its_inputs(self):
        source = snapshot([("a", item("a", archived=1))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("b", item("b"))])
        led = ledger(["b"])
        before = copy.deepcopy((source, target, led))
        plan(source, target, led)
        self.assertEqual((source, target, led), before)

    def test_planning_again_after_applying_a_plan_gives_an_empty_plan(self):
        source = snapshot(
            [("a", item("a", archived=1)), ("b", item("b", favourite=1)), ("c", item("c")), ("t", item("t", trashed=1))],
            albums={"s1": album("Trip", ["a", "b", "z"]), "s2": album("Dup", ["c"]), "s3": album("Dup", ["a"])},
            album_only={"z": {"n": "Z.JPG", "s": 3, "t": 9}})
        target = snapshot([("c", item("c", archived=1)), ("x", item("x"))], albums={"t1": album("Dup", ["c"])})
        led = ledger(["x"], {})
        first = plan(source, target, led)
        self.assertFalse(replicate.is_empty(first))

        # Confirmed: an unconfirmed removal stays pending by design (PendingRemovalTests).
        after_target, targets = apply_to_target(first, source, target, confirm=True)
        new_ledger = ledger_after(first, source, after_target, targets, led)
        second = plan(source, after_target, new_ledger)
        self.assertTrue(replicate.is_empty(second), second)
        # And the pairing the ledger recorded keeps the next run on the same albums.
        self.assertEqual({e["source"]: e["target"] for e in second["albums"]},
                         {s: v["target"] for s, v in new_ledger["albums"].items()})

    def test_applying_removals_then_planning_again_is_empty(self):
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a")), ("gone", item("gone"))], albums={"t1": album("Trip", ["a", "gone"])})
        led = ledger(["a", "gone"], {"s1": {"target": "t1", "title": "Trip", "members": ["a", "gone"]}})
        first = plan(source, target, led)
        self.assertEqual(first["summary"]["trash"], 1)
        after, targets = apply_to_target(first, source, target, confirm=True)
        second = plan(source, after, ledger_after(first, source, after, targets, led))
        self.assertTrue(replicate.is_empty(second), second)


class PendingRemovalTests(unittest.TestCase):
    """An unconfirmed removal is offered again on every run until it is applied
    or no longer applies: the ledger an apply writes keeps what proposes it."""

    def setup_gone_and_dropped(self):
        source = snapshot([("kept", item("kept")), ("moved", item("moved"))], albums={"s1": album("Trip", ["kept"])})
        target = snapshot([("kept", item("kept")), ("moved", item("moved")), ("gone", item("gone", name="GONE.JPG"))],
                          albums={"t1": album("Trip", ["kept", "moved"])})
        led = ledger(["kept", "moved", "gone"], {"s1": {"target": "t1", "title": "Trip", "members": ["kept", "moved"]}})
        return source, target, led

    def removals(self, result):
        removals = result["removals"]
        return ([r["dedup"] for r in removals["trash"]], [(r["source"], r["dedup"]) for r in removals["album"]])

    def test_an_unconfirmed_run_leaves_the_same_removals_for_the_next_plan(self):
        source, target, led = self.setup_gone_and_dropped()
        first = plan(source, target, led)
        self.assertEqual(self.removals(first), (["gone"], [("s1", "moved")]))
        after, targets = apply_to_target(first, source, target, confirm=False)
        written = ledger_after(first, source, after, targets, led)
        self.assertIn("gone", written["library"])
        self.assertIn("moved", written["albums"]["s1"]["members"])
        for _ in range(2):
            again = plan(source, after, written)
            self.assertEqual(self.removals(again), self.removals(first))
            self.assertEqual(again["summary"], first["summary"])
            written = ledger_after(again, source, after, targets, written)

    def test_a_confirmed_run_drops_the_trashed_ones_and_keeps_the_album_removal(self):
        source, target, led = self.setup_gone_and_dropped()
        first = plan(source, target, led)
        after, targets = apply_to_target(first, source, target, confirm=True)
        written = ledger_after(first, source, after, targets, led)
        self.assertNotIn("gone", written["library"])
        again = plan(source, after, written)
        # Album removals are never applied, so they wait for the source or the target to change.
        self.assertEqual(self.removals(again), ([], [("s1", "moved")]))

    def test_a_pending_album_removal_ends_when_the_target_album_no_longer_has_the_item(self):
        source, target, led = self.setup_gone_and_dropped()
        first = plan(source, target, led)
        after, targets = apply_to_target(first, source, target, confirm=True)
        written = ledger_after(first, source, after, targets, led)
        del after["albums"]["t1"]["members"]["moved"]
        self.assertEqual(self.removals(plan(source, after, written)), ([], []))

    def test_a_pending_removal_ends_when_the_source_has_the_item_again(self):
        source, target, led = self.setup_gone_and_dropped()
        first = plan(source, target, led)
        after, targets = apply_to_target(first, source, target, confirm=False)
        written = ledger_after(first, source, after, targets, led)
        source["items"]["gone"] = item("gone")
        self.assertEqual(self.removals(plan(source, after, written))[0], [])

    def test_everything_else_is_still_idempotent_with_removals_pending(self):
        source, target, led = self.setup_gone_and_dropped()
        source["items"]["new"] = item("new", archived=1)
        first = plan(source, target, led)
        after, targets = apply_to_target(first, source, target, confirm=False)
        again = plan(source, after, ledger_after(first, source, after, targets, led))
        summary = dict(again["summary"])
        self.assertEqual((summary["trash"], summary["album_removals"]), (1, 1))
        for name in ("copy", "copy_bytes", "albums_create", "albums_fill", "album_adds", "archive", "favourite"):
            self.assertEqual(summary[name], 0, name)


class LockedFolderTests(unittest.TestCase):
    """Locked Folder items are private to the reference account: Replicate
    never copies them into another account's main library (REPLICATE.md)."""

    def test_a_locked_reference_item_is_never_copied(self):
        source = snapshot([("a", item("a", locked=1)), ("b", item("b"))])
        result = plan(source, snapshot())
        self.assertEqual(copied(result), ["b"])
        self.assertEqual(result["skipped"]["locked"], 1)

    def test_a_locked_reference_item_is_not_added_to_an_album_even_when_the_target_holds_it(self):
        source = snapshot([("a", item("a", locked=1)), ("b", item("b"))], albums={"s1": album("Trip", ["a", "b"])})
        target = snapshot([("a", item("a")), ("b", item("b"))])
        result = plan(source, target)
        self.assertEqual(result["albums"][0]["add"], ["b"])

    def test_a_locked_reference_item_gets_no_archive_or_favourite_change(self):
        source = snapshot([("a", item("a", locked=1, archived=1, favourite=1))])
        target = snapshot([("a", item("a"))])
        result = plan(source, target)
        self.assertEqual((result["archive"], result["favourite"]), ({"set": [], "clear": []}, {"set": [], "clear": []}))

    def test_a_locked_reference_item_clears_nothing_either(self):
        source = snapshot([("a", item("a", locked=1))])
        target = snapshot([("a", item("a", archived=1, favourite=1))])
        result = plan(source, target)
        self.assertEqual((result["archive"]["clear"], result["favourite"]["clear"]), ([], []))

    def test_a_locked_reference_item_is_never_a_trash_candidate_on_the_target(self):
        # In the ledger because it was synced before it was locked.
        target = snapshot([("a", item("a"))])
        for flags in ({"locked": 1}, {"locked": 1, "trashed": 1}):
            with self.subTest(flags):
                result = plan(snapshot([("a", item("a", **flags))]), target, ledger(["a"]))
                self.assertEqual(result["removals"]["trash"], [])

    def test_a_locked_reference_member_is_never_an_album_removal_candidate(self):
        source = snapshot([("a", item("a", locked=1)), ("b", item("b"))], albums={"s1": album("Trip", ["b"])})
        target = snapshot([("a", item("a")), ("b", item("b"))], albums={"t1": album("Trip", ["a", "b"])})
        led = ledger("ab", {"s1": {"target": "t1", "title": "Trip", "members": ["a", "b"]}})
        result = plan(source, target, led)
        # "a" is not in the source album, but it is still the source's: not a removal, not trashed.
        self.assertEqual(result["removals"]["trash"], [])

    def test_a_locked_target_item_is_never_trashed(self):
        target = snapshot([("gone", item("gone", locked=1)), ("also", item("also"))])
        result = plan(snapshot(), target, ledger(["gone", "also"]))
        self.assertEqual([r["dedup"] for r in result["removals"]["trash"]], ["also"])

    def test_a_locked_target_item_is_never_changed_or_filed(self):
        source = snapshot([("a", item("a", archived=1, favourite=1))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a", locked=1))])
        result = plan(source, target)
        self.assertEqual((result["archive"]["set"], result["favourite"]["set"]), ([], []))
        self.assertEqual(result["albums"], [])
        self.assertEqual(result["copy"], [])

    def test_a_locked_target_album_member_is_never_an_album_removal(self):
        source = snapshot([("a", item("a")), ("b", item("b"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a")), ("b", item("b", locked=1))], albums={"t1": album("Trip", ["a", "b"])})
        led = ledger("ab", {"s1": {"target": "t1", "title": "Trip", "members": ["a", "b"]}})
        self.assertEqual(plan(source, target, led)["removals"]["album"], [])

    def test_album_only_entries_are_left_as_they_are(self):
        # They carry no flag to check (REPLICATE.md): copied like any other.
        source = snapshot([], albums={"s1": album("Shared", ["z"])}, album_only={"z": {"n": "Z", "s": 3, "t": 9}})
        self.assertEqual(copied(plan(source, snapshot())), ["z"])

    def test_the_ledger_never_records_a_locked_item(self):
        source = snapshot([("a", item("a", locked=1)), ("b", item("b"))])
        target = snapshot([("a", item("a")), ("b", item("b"))])
        first = plan(source, target)
        written = ledger_after(first, source, target, {}, None)
        self.assertEqual(written["library"], ["b"])

    def test_a_locked_item_leaving_the_library_does_not_offer_its_removal_later(self):
        # Synced while unlocked, locked in the reference, then the user deletes it there.
        source = snapshot([("a", item("a", locked=1))])
        target = snapshot([("a", item("a"))])
        written = ledger_after(plan(source, target, ledger(["a"])), source, target, {}, ledger(["a"]))
        later = plan(snapshot(), target, written)
        self.assertEqual(later["removals"]["trash"], [])


class HeldTests(unittest.TestCase):
    """A snapshot that may be partial blocks what a partial read would corrupt."""

    def trip_source(self):
        return snapshot([("a", item("a")), ("b", item("b"))], albums={"s1": album("Trip", ["a"]), "s2": album("New", ["b"])})

    def test_a_complete_pair_holds_nothing(self):
        self.assertEqual(plan(snapshot(), snapshot())["held"], {"removals": None, "album_create": None})

    def test_an_incomplete_source_plans_no_removals_at_all(self):
        source = snapshot([("kept", item("kept"))], complete=False, albums={"s1": album("Trip", ["kept"])})
        target = snapshot([("kept", item("kept")), ("gone", item("gone"))], albums={"t1": album("Trip", ["kept", "gone"])})
        led = ledger(["kept", "gone"], {"s1": {"target": "t1", "title": "Trip", "members": ["kept", "gone"]}, "s9": {"target": "t9", "title": "Old", "members": []}})
        result = plan(source, target, led)
        self.assertEqual(result["removals"], {"trash": [], "album": [], "albums_deleted": [], "alarm": False})
        self.assertEqual(result["held"]["removals"], "source_incomplete")
        self.assertEqual(result["summary"]["trash"] + result["summary"]["album_removals"], 0)

    def test_an_undecoded_source_counts_as_incomplete(self):
        target = snapshot([("gone", item("gone"))])
        result = plan(snapshot(undecoded=2), target, ledger(["gone"]))
        self.assertEqual((result["held"]["removals"], result["removals"]["trash"]), ("source_incomplete", []))

    def test_an_incomplete_source_still_copies_what_it_has(self):
        self.assertEqual(copied(plan(snapshot([("a", item("a"))], complete=False), snapshot())), ["a"])

    def test_an_incomplete_source_keeps_every_pending_removal_in_the_ledger(self):
        source = snapshot([("kept", item("kept"))], complete=False)
        target = snapshot([("kept", item("kept")), ("gone", item("gone"))])
        led = ledger(["kept", "gone"])
        first = plan(source, target, led)
        written = ledger_after(first, source, target, {}, led)
        self.assertEqual(sorted(written["library"]), ["gone", "kept"])
        # Next time the source is whole and the removal is offered.
        whole = snapshot([("kept", item("kept"))])
        self.assertEqual([r["dedup"] for r in plan(whole, target, written)["removals"]["trash"]], ["gone"])

    def test_an_incomplete_target_creates_no_albums_but_fills_the_ones_it_has(self):
        target = snapshot([("a", item("a")), ("b", item("b"))], albums={"t1": album("Trip", [])}, complete=False)
        result = plan(self.trip_source(), target)
        self.assertEqual(result["held"]["album_create"], "target_incomplete")
        self.assertEqual([(e["title"], e["target"], e["add"]) for e in result["albums"]], [("Trip", "t1", ["a"])])
        self.assertEqual(result["summary"]["albums_create"], 0)

    def test_an_untitled_target_album_no_longer_holds_every_creation(self):
        target = snapshot([("a", item("a")), ("b", item("b"))], albums={"t1": album("Trip", [])}, untitled_albums={"u1": []})
        result = plan(self.trip_source(), target)
        self.assertEqual(result["held"]["album_create"], None)
        self.assertEqual([e["title"] for e in result["albums"]], ["Trip", "New"])

    def test_an_undecoded_target_holds_creation_as_incomplete(self):
        target = snapshot([("a", item("a")), ("b", item("b"))], undecoded=1)
        self.assertEqual(plan(self.trip_source(), target)["held"]["album_create"], "target_incomplete")

    def test_the_ledger_pairing_still_fills_when_creation_is_held(self):
        led = ledger("a", {"s1": {"target": "t1", "title": "Renamed", "members": []}})
        target = snapshot([("a", item("a"))], albums={"t1": album("Other", [])}, complete=False)
        source = snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"])})
        self.assertEqual([(e["target"], e["add"]) for e in plan(source, target, led)["albums"]], [("t1", ["a"])])

    def test_the_removals_scope_off_keeps_the_ledgers_pending_removals(self):
        source = snapshot([("kept", item("kept")), ("moved", item("moved"))], albums={"s1": album("Trip", ["kept"])})
        target = snapshot([("kept", item("kept")), ("gone", item("gone")), ("moved", item("moved"))], albums={"t1": album("Trip", ["kept", "moved"])})
        led = ledger(["kept", "gone", "moved"], {"s1": {"target": "t1", "title": "Trip", "members": ["kept", "moved"]}})
        first = plan(source, target, led, scopes={"removals": False})
        self.assertEqual(first["summary"]["trash"], 0)
        written = ledger_after(first, source, target, {"s1": "t1"}, led)
        self.assertIn("gone", written["library"])
        self.assertIn("moved", written["albums"]["s1"]["members"])
        again = plan(source, target, written)
        self.assertEqual(([r["dedup"] for r in again["removals"]["trash"]], [r["dedup"] for r in again["removals"]["album"]]), (["gone"], ["moved"]))


class UntitledTargetAlbumTests(unittest.TestCase):
    """An untitled album on the target holds back only the reference albums it may be a copy of."""

    def source(self):
        return snapshot([("a", item("a")), ("b", item("b")), ("c", item("c")), ("d", item("d"))],
                        albums={"sA": album("A", ["a", "b"]), "sB": album("B", ["c", "d"])})

    def target(self, groups, **extra):
        items = [(key, item(key)) for key in "abcd"]
        return snapshot(items, untitled_albums=groups, **extra)

    def test_an_album_sharing_a_member_with_an_untitled_one_is_held_and_an_unrelated_one_is_created(self):
        result = plan(self.source(), self.target({"u1": ["b", "z"]}))
        self.assertEqual(result["held"]["album_create"], None)
        by_title = {e["title"]: e for e in result["albums"]}
        self.assertEqual(by_title["A"], {"source": "sA", "title": "A", "target": None, "add": [], "partial": False, "matched": "new",
                                         "held": "target_untitled", "would_add": 2})
        self.assertEqual((by_title["B"]["target"], by_title["B"]["add"], by_title["B"]["held"]), (None, ["c", "d"], None))
        self.assertNotIn("would_add", by_title["B"])
        summary = result["summary"]
        self.assertEqual((summary["albums_create"], summary["albums_held_untitled"], summary["albums_held_shared"], summary["album_adds"]), (1, 1, 0, 2))

    def test_an_empty_untitled_album_holds_nothing(self):
        result = plan(self.source(), self.target({"u1": []}))
        self.assertEqual([(e["title"], e["held"]) for e in result["albums"]], [("A", None), ("B", None)])
        self.assertEqual(result["summary"]["albums_held_untitled"], 0)

    def test_an_untitled_album_with_none_of_the_photos_holds_nothing(self):
        result = plan(self.source(), self.target({"u1": ["x", "y"]}))
        self.assertEqual(result["summary"]["albums_create"], 2)
        self.assertEqual(result["summary"]["albums_held_untitled"], 0)

    def test_every_untitled_album_is_considered(self):
        result = plan(self.source(), self.target({"u1": ["x"], "u2": ["d"]}))
        self.assertEqual({e["title"]: e["held"] for e in result["albums"]}, {"A": None, "B": "target_untitled"})

    def test_an_album_paired_by_the_ledger_or_by_title_is_filled_whatever_is_untitled(self):
        led = ledger("ab", {"sA": {"target": "t1", "title": "A", "members": []}})
        target = self.target({"u1": ["a", "c"]}, albums={"t1": album("A", []), "t2": album("B", [])})
        result = plan(self.source(), target, led)
        self.assertEqual({e["title"]: (e["target"], e["held"], len(e["add"])) for e in result["albums"]}, {"A": ("t1", None, 2), "B": ("t2", None, 2)})

    def test_the_comparison_uses_the_untitled_albums_readable_members(self):
        # The snapshot lists only entries that decoded; a member Google did not
        # let it read cannot make an album look like a copy.
        target = self.target({"u1": ["x"]})
        target["untitled_albums"]["u1"]["total"] = 5
        self.assertEqual(plan(self.source(), target)["summary"]["albums_held_untitled"], 0)

    def test_an_incomplete_target_still_holds_every_creation(self):
        result = plan(self.source(), self.target({"u1": ["b"]}, complete=False))
        self.assertEqual((result["held"]["album_create"], result["albums"]), ("target_incomplete", []))
        self.assertEqual(result["summary"]["albums_held_untitled"], 0)

    def test_an_untitled_album_that_shares_only_a_few_of_its_photos_holds_nothing(self):
        # 2026-12-21, a real account: an untitled album of 71 shared 1 to 9 photos with six albums.
        result = plan(self.source(), self.target({"u1": ["a", "x", "y"], "u2": ["c", "d", "p", "q", "r"]}))
        self.assertEqual([(e["title"], e["held"]) for e in result["albums"]], [("A", None), ("B", None)])
        self.assertEqual((result["summary"]["albums_create"], result["summary"]["albums_held_untitled"]), (2, 0))

    def test_an_untitled_album_with_half_its_photos_in_an_album_holds_it(self):
        result = plan(self.source(), self.target({"u1": ["a", "x"]}))
        self.assertEqual({e["title"]: e["held"] for e in result["albums"]}, {"A": "target_untitled", "B": None})

    def test_an_older_snapshot_that_counts_untitled_albums_without_listing_them_keeps_the_old_hold(self):
        # 0.9.0 wrote `untitled` only: nothing to compare with, so every creation is held as it was then.
        target = self.target(None, untitled=2)
        self.assertNotIn("untitled_albums", target)
        result = plan(self.source(), target)
        self.assertEqual((result["held"]["album_create"], result["summary"]["albums_create"], result["summary"]["albums_held_untitled"]), ("target_untitled", 0, 0))

    def test_an_older_snapshot_with_no_untitled_album_holds_nothing(self):
        target = self.target(None)
        self.assertNotIn("untitled_albums", target)
        result = plan(self.source(), target)
        self.assertEqual((result["held"]["album_create"], result["summary"]["albums_create"]), (None, 2))

    def test_a_held_album_is_not_something_a_run_can_do(self):
        source = snapshot([("a", item("a"))], albums={"sA": album("A", ["a"])})
        result = plan(source, snapshot([("a", item("a"))], untitled_albums={"u1": ["a"]}))
        self.assertEqual(result["summary"]["albums_held_untitled"], 1)
        self.assertTrue(replicate.is_empty(result))

    def test_the_ledger_records_no_pairing_for_a_held_album(self):
        source = snapshot([("a", item("a"))], albums={"sA": album("A", ["a"])})
        target = snapshot([("a", item("a"))], untitled_albums={"u1": ["a"]})
        result = plan(source, target)
        self.assertEqual(ledger_after(result, source, target, {}, None)["albums"], {})


class SharedAlbumTests(unittest.TestCase):
    """Nothing lands in an album other people can see."""

    def source(self):
        return snapshot([("a", item("a")), ("b", item("b"))], albums={"s1": album("Trip", ["a", "b"])})

    def test_a_target_album_with_a_foreign_member_is_never_a_title_candidate(self):
        target = snapshot([("a", item("a"))], albums={"t1": album("Trip", ["a"], others=1)})
        result = plan(self.source(), target)
        (entry,) = result["albums"]
        self.assertEqual((entry["target"], entry["matched"], entry["held"]), (None, "new", None))
        self.assertEqual(entry["add"], ["a", "b"])
        self.assertEqual((result["summary"]["albums_create"], result["summary"]["albums_held_shared"], result["summary"]["title_fills"]), (1, 0, 0))

    def test_a_private_album_of_the_same_title_is_still_matched_when_a_shared_one_also_exists(self):
        target = snapshot([("a", item("a"))], albums={"t1": album("Trip", ["a"], others=2), "t2": album("Trip", ["a"])})
        (entry,) = plan(self.source(), target)["albums"]
        self.assertEqual((entry["target"], entry["matched"]), ("t2", "title"))

    def test_a_ledger_mapped_shared_target_keeps_its_mapping_but_its_fill_is_held(self):
        target = snapshot([("a", item("a"))], albums={"t1": album("Trip", ["a"], others=1)})
        led = ledger(["a"], {"s1": {"target": "t1", "title": "Trip", "members": ["a"]}})
        result = plan(self.source(), target, led)
        (entry,) = result["albums"]
        self.assertEqual((entry["target"], entry["matched"], entry["held"], entry["add"], entry["would_add"]), ("t1", "ledger", "target_shared", [], 1))
        self.assertEqual((result["summary"]["albums_held_shared"], result["summary"]["albums_fill"], result["summary"]["album_adds"]), (1, 0, 0))
        self.assertTrue(replicate.is_empty(plan(snapshot([("a", item("a"))], albums={"s1": album("Trip", ["a"])}),
                                                snapshot([("a", item("a"))], albums={"t1": album("Trip", ["a"], others=1)}), led)))

    def test_a_held_shared_album_still_copies_its_photos_into_the_main_library(self):
        target = snapshot([], albums={"t1": album("Trip", [], others=1)})
        led = ledger([], {"s1": {"target": "t1", "title": "Trip", "members": []}})
        result = plan(self.source(), target, led)
        self.assertEqual(copied(result), ["a", "b"])
        self.assertEqual(result["albums"][0]["would_add"], 2)

    # Whether an album is shared is in its record: field 2.14.1 read 2 on the seven albums
    # the owner of a real account had shared and 1 on its other 197, and 1 on all 834 albums
    # of two other accounts, six of which held 1 to 10 entries with no library item
    # (2026-12-21). A read that took that field is judged by it.

    KEYS = [f"k{number:02d}" for number in range(24)]

    def wide_source(self):
        return snapshot([(key, item(key)) for key in self.KEYS], albums={"s1": album("Trip", self.KEYS)})

    def wide_target(self, own=19, other=1, **extra):
        """An album of `own` photos of the library and `other` entries with no library item."""
        members = self.KEYS[:own] + self.KEYS[20:20 + other]
        return snapshot([(key, item(key)) for key in self.KEYS[:own]], albums={"t1": album("Trip", members, others=other, **extra)})

    def test_a_private_album_with_a_few_entries_outside_the_library_is_matched_by_title(self):
        result = plan(self.wide_source(), self.wide_target(sharing=1))
        (entry,) = result["albums"]
        self.assertEqual((entry["target"], entry["matched"], entry["held"], entry["add"]), ("t1", "title", None, self.KEYS[19:20] + self.KEYS[21:]))
        self.assertEqual((result["summary"]["albums_create"], result["summary"]["title_fills"], result["summary"]["albums_held_shared"]), (0, 1, 0))

    def test_an_album_the_account_has_shared_is_never_a_title_candidate_though_every_photo_is_its_own(self):
        result = plan(self.wide_source(), self.wide_target(other=0, sharing=2))
        (entry,) = result["albums"]
        self.assertEqual((entry["target"], entry["matched"], entry["held"]), (None, "new", None))
        self.assertEqual(result["summary"]["title_fills"], 0)

    def test_a_paired_album_that_has_since_been_shared_is_held(self):
        led = ledger(self.KEYS[:19], {"s1": {"target": "t1", "title": "Trip", "members": self.KEYS[:19]}})
        (entry,) = plan(self.wide_source(), self.wide_target(other=0, sharing=2), led)["albums"]
        self.assertEqual((entry["target"], entry["matched"], entry["held"], entry["add"], entry["would_add"]), ("t1", "ledger", "target_shared", [], 5))

    def test_the_one_state_seen_on_shared_albums_reads_as_shared_and_holds_nothing_else(self):
        result = plan(self.wide_source(), self.wide_target(other=0, sharing=2))
        (entry,) = result["albums"]
        self.assertEqual((entry["target"], entry["matched"], result["held"]["album_create"]), (None, "new", None))
        self.assertEqual(result["summary"]["albums_unread"], 0)

    def test_a_state_no_album_has_ever_shown_is_unread_and_not_shared(self):
        # 1 and 2 are the whole of what has been read (2026-12-21: 1,238 albums on three
        # accounts, and a test album taken through link sharing, an invitation and back
        # to private). Another number means the field has changed its meaning or the
        # decoder filed something else there: the album is not filled, and no second
        # album is made beside it or beside any other.
        for state in (0, 3, 7, -1):
            with self.subTest(state=state):
                result = self.unread(sharing=state)
                self.assertEqual(result["held"]["album_create"], "target_incomplete")
                self.assertEqual([(e["title"], e["target"], e["matched"]) for e in result["albums"]], [("Other", "t2", "title")])
                self.assertEqual((result["summary"]["albums_create"], result["summary"]["albums_unread"]), (0, 1))

    def test_what_is_not_an_album_record_is_unread(self):
        for value in (None, "album", 1, []):
            with self.subTest(value=value):
                self.assertTrue(replicate.sharing_unread(value))
                self.assertTrue(replicate.is_shared(value))

    def unread(self, **album_fields):
        """A target with a private album `Other` and an album `Trip` whose sharing state
        could not be read; the reference has both titles and a third."""
        source = self.wide_source()
        source["albums"]["s2"] = album("Other", self.KEYS[:3])
        source["albums"]["s3"] = album("Third", self.KEYS[3:6])
        target = self.wide_target(other=0, **album_fields)
        target["albums"]["t2"] = album("Other", self.KEYS[:2], sharing=1)
        return plan(source, target)

    def test_a_sharing_state_that_could_not_be_read_holds_every_creation_and_says_so(self):
        # An album whose state is unknown is not filled, and no second album is made beside
        # it either: were the field to move or be dropped, every album of a matching title
        # would otherwise get a duplicate (the harm of #89) with nothing on screen to say why.
        for state in (None, True, "1", 1.0, [1]):
            with self.subTest(state=state):
                result = self.unread(sharing=state)
                self.assertEqual(result["held"]["album_create"], "target_incomplete")
                self.assertEqual([(e["title"], e["target"], e["matched"], e["add"]) for e in result["albums"]],
                                 [("Other", "t2", "title", self.KEYS[2:3])], "the private album is still filled; nothing is created")
                self.assertEqual(result["summary"]["albums_create"], 0)

    def test_an_album_of_this_version_without_its_sharing_state_holds_every_creation(self):
        result = self.unread(shape=["2.14.1=1"])
        self.assertEqual(result["held"]["album_create"], "target_incomplete")
        self.assertEqual([e["title"] for e in result["albums"]], ["Other"])

    def test_an_unread_sharing_state_on_the_reference_holds_nothing(self):
        # A reference album arrives as a private album whatever it is there.
        source = self.wide_source()
        source["albums"]["s1"]["sharing"] = None
        result = plan(source, self.wide_target(other=0, sharing=1))
        (entry,) = result["albums"]
        self.assertEqual((entry["target"], entry["matched"], result["held"]["album_create"]), ("t1", "title", None))

    def test_an_album_of_an_earlier_read_is_judged_by_its_count(self):
        (entry,) = plan(self.wide_source(), self.wide_target(other=0))["albums"]
        self.assertEqual((entry["target"], entry["matched"]), ("t1", "title"))
        (entry,) = plan(self.wide_source(), self.wide_target(other=1))["albums"]
        self.assertEqual((entry["target"], entry["matched"]), (None, "new"))

    def test_a_private_album_with_a_tenth_of_its_entries_outside_the_library_is_still_held(self):
        # No joined album has been read with a record of its own, so nothing says what its
        # sharing state would be. On the real reads a private album had at most 0.66% such
        # entries; one with a tenth or more is not filled whatever its record says.
        for own, other in ((9, 1), (18, 2), (1, 1), (0, 4), (16, 4)):
            with self.subTest(own=own, other=other):
                (entry,) = plan(self.wide_source(), self.wide_target(own=own, other=other, sharing=1))["albums"]
                self.assertEqual((entry["target"], entry["matched"]), (None, "new"))
        for own, other in ((10, 1), (19, 2)):
            with self.subTest(own=own, other=other):
                (entry,) = plan(self.wide_source(), self.wide_target(own=own, other=other, sharing=1))["albums"]
                self.assertEqual((entry["target"], entry["matched"]), ("t1", "title"))

    def test_a_count_of_other_entries_that_is_not_a_count_reads_as_shared(self):
        for others in (1.0, "1", None, True, -1):
            with self.subTest(others=others):
                target = self.wide_target(sharing=1)
                target["albums"]["t1"]["others"] = others
                (entry,) = plan(self.wide_source(), target)["albums"]
                self.assertEqual((entry["target"], entry["matched"]), (None, "new"))

    def test_every_entry_says_how_it_was_matched(self):
        source = snapshot([("a", item("a")), ("b", item("b")), ("c", item("c"))],
                          albums={"s1": album("Ledger", ["a"]), "s2": album("Title", ["b"]), "s3": album("Brand new", ["c"])})
        target = snapshot([("a", item("a")), ("b", item("b")), ("c", item("c"))], albums={"t1": album("Other name", []), "t2": album("Title", [])})
        led = ledger("a", {"s1": {"target": "t1", "title": "Ledger", "members": []}})
        result = plan(source, target, led)
        self.assertEqual({e["title"]: (e["matched"], e["held"]) for e in result["albums"]},
                         {"Ledger": ("ledger", None), "Title": ("title", None), "Brand new": ("new", None)})
        self.assertEqual((result["summary"]["title_fills"], result["summary"]["title_fill_adds"]), (1, 1))

    def test_a_title_match_with_nothing_to_add_is_not_a_title_fill(self):
        target = snapshot([("a", item("a")), ("b", item("b"))], albums={"t1": album("Trip", ["a", "b"])})
        result = plan(self.source(), target)
        self.assertEqual((result["albums"][0]["matched"], result["summary"]["title_fills"], result["summary"]["title_fill_adds"]), ("title", 0, 0))


class IncompleteTargetLedgerTests(unittest.TestCase):
    def test_pending_keys_are_carried_forward_when_the_target_read_was_incomplete(self):
        source = snapshot([("kept", item("kept"))], albums={"s1": album("Trip", ["kept"])})
        target = snapshot([("kept", item("kept"))], albums={"t1": album("Trip", ["kept"])}, complete=False)
        led = ledger(["kept", "gone"], {"s1": {"target": "t1", "title": "Trip", "members": ["kept", "moved"]}})
        first = plan(source, target, led)
        written = ledger_after(first, source, target, {"s1": "t1"}, led, target_complete=False)
        self.assertEqual(sorted(written["library"]), ["gone", "kept"])
        self.assertEqual(written["albums"]["s1"]["members"], ["kept", "moved"])
        whole = ledger_after(first, source, target, {"s1": "t1"}, led, target_complete=True)
        self.assertEqual((whole["library"], whole["albums"]["s1"]["members"]), (["kept"], ["kept"]))

    def test_a_key_trashed_in_this_run_is_not_carried(self):
        source = snapshot([("kept", item("kept"))])
        target = snapshot([("kept", item("kept"))], complete=False)
        led = ledger(["kept", "gone"])
        first = plan(source, target, led)
        held = {"kept"}
        written = replicate.build_ledger(source, first, led, held, {}, {}, target_complete=False, trashed={"gone"})
        self.assertEqual(written["library"], ["kept"])


def ledger_after(result, source, after, targets, previous, target_complete=True):
    held = {key for key, value in after["items"].items() if not value["x"]}
    members = {album_id: set(value["members"]) for album_id, value in after["albums"].items()}
    return replicate.build_ledger(source, result, previous, held, members, targets, written_at="2026-12-20T03:00:00Z",
                                  target_complete=target_complete)


def apply_to_target(result, source, target, confirm=False):
    """What a completed apply leaves on the target (as a snapshot), and the
    target album each planned source album ended up with."""
    after = copy.deepcopy(target)
    for entry in result["copy"]:
        original = source["items"].get(entry["dedup"])
        after["items"][entry["dedup"]] = {**(original or {"n": entry["name"], "s": entry["size"], "t": entry["time"], "a": 0, "f": 0, "q": 0}),
                                          "k": f"new-{entry['dedup']}", "x": 0}
    for flag, name in (("a", "archive"), ("f", "favourite")):
        for key in result[name]["set"]:
            after["items"][key][flag] = 1
        for key in result[name]["clear"]:
            after["items"][key][flag] = 0
    targets = {}
    for entry in result["albums"]:
        target_id = entry["target"] or f"new-album-{entry['source']}"
        targets[entry["source"]] = target_id
        existing = after["albums"].setdefault(target_id, {"title": entry["title"], "total": 0, "type": 1, "members": {}})
        for key in entry["add"]:
            existing["members"][key] = f"entry-{target_id}-{key}"
        existing["total"] = len(existing["members"])
    if confirm:
        for removal in result["removals"]["trash"]:
            after["items"][removal["dedup"]]["x"] = 1
    return after, targets


if __name__ == "__main__":
    unittest.main()


class UnreadableItemTests(unittest.TestCase):
    """An item marked "u" is a row the decoder could not read as pinned: its
    lock and trash flags are unknown, so it is treated as a locked one on both sides."""

    def test_an_unreadable_reference_item_is_never_copied_added_flagged_or_trashed(self):
        source = snapshot([("a", item("a", unreadable=1, archived=1, favourite=1)), ("b", item("b"))],
                          albums={"s1": album("Trip", ["a", "b"])})
        for target in (snapshot(), snapshot([("a", item("a")), ("b", item("b"))])):
            result = plan(source, target, ledger(["a"]))
            self.assertNotIn("a", copied(result))
            self.assertEqual([e["add"] for e in result["albums"]], [["b"]])
            self.assertEqual((result["archive"], result["favourite"]), ({"set": [], "clear": []}, {"set": [], "clear": []}))
            self.assertEqual(result["removals"]["trash"], [])
            self.assertEqual((result["skipped"]["unreadable"], result["skipped"]["locked"]), (1, 0))

    def test_an_unreadable_reference_item_is_not_a_removal_candidate_whatever_its_flags(self):
        target = snapshot([("a", item("a"))])
        result = plan(snapshot([("a", item("a", unreadable=1))]), target, ledger(["a"]))
        self.assertEqual(result["removals"]["trash"], [])

    def test_an_unreadable_target_item_is_never_changed_filed_trashed_or_uploaded_over(self):
        source = snapshot([("a", item("a", archived=1, favourite=1)), ("g", item("g"))], albums={"s1": album("Trip", ["a"])})
        target = snapshot([("a", item("a", unreadable=1)), ("gone", item("gone", unreadable=1))])
        result = plan(source, target, ledger(["gone"]))
        self.assertEqual(copied(result), ["g"])
        self.assertEqual((result["archive"]["set"], result["favourite"]["set"], result["albums"]), ([], [], []))
        self.assertEqual(result["removals"]["trash"], [])

    def test_an_album_with_an_unreadable_entry_is_partial_and_plans_no_album_removals(self):
        source = snapshot([("a", item("a")), ("b", item("b"))], albums={"s1": {**album("Trip", ["a"], total=2), "unreadable": 1}})
        target = snapshot([("a", item("a")), ("b", item("b"))], albums={"t1": album("Trip", ["a", "b"])})
        led = ledger("ab", {"s1": {"target": "t1", "title": "Trip", "members": ["a", "b"]}})
        result = plan(source, target, led)
        self.assertTrue(result["albums"][0]["partial"])
        self.assertEqual(result["removals"]["album"], [])
        partial_by_count = {**album("Trip", ["a"], total=1), "unreadable": 1}
        self.assertTrue(plan(snapshot([("a", item("a"))], albums={"s1": partial_by_count}), snapshot())["albums"][0]["partial"])

    def test_the_ledger_never_records_an_unreadable_item(self):
        source = snapshot([("a", item("a", unreadable=1)), ("b", item("b"))])
        result = plan(source, snapshot([("a", item("a")), ("b", item("b"))]))
        written = replicate.build_ledger(source, result, None, {"a", "b"}, {}, {})
        self.assertEqual(written["library"], ["b"])
        # and its absence from a later source is a removal only if it was recorded: it never was
        later = plan(snapshot(), snapshot([("a", item("a"))]), written)
        self.assertEqual(later["removals"]["trash"], [])
