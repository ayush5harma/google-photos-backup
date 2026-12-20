"""The stand-in for gpmc.db_update_parser: parse_db_update reads the same
decoded field numbers gpmc 0.9.0's does (media key d["1"], collection id
d["2"]["1"]["1"], name d["2"]["4"], props d["2"]["5"] with 27 marking an album
entry, time d["2"]["7"], size d["2"]["10"], dedup key under d["2"]["21"],
trash d["2"]["16"]["3"], archived d["2"]["29"]["1"], favourite d["2"]["31"]["1"],
quota d["2"]["35"]["2"], Locked Folder d["2"]["39"]["1"] == 1), so the bridge's reading of a page is held to those
numbers, not to whatever the fake invented. Deletions are field "9"; the
collection list (field "3") is left to the caller, as in gpmc 0.9.0."""

from types import SimpleNamespace


def _nested(data, *path):
    for key in path:
        if not isinstance(data, dict) or key not in data:
            return None
        data = data[key]
    return data


def _media_item(d):
    d2 = d.get("2", {})
    dedup = next((value for key, value in d2.get("21", {}).items() if str(key).startswith("1")), "") or d["1"]
    props = d2.get("5", [])
    return SimpleNamespace(
        media_key=d["1"], file_name=d2.get("4") or f"{d['1']}.bin", dedup_key=dedup,
        is_canonical=not any(isinstance(prop, dict) and prop.get("1") == 27 for prop in props),
        collection_id=str(_nested(d2, "1", "1") or ""), size_bytes=int(d2.get("10") or 0), utc_timestamp=int(d2.get("7") or 0),
        quota_charged_bytes=int(_nested(d2, "35", "2") or 0), trash_timestamp=int(_nested(d2, "16", "3") or 0),
        is_archived=_nested(d2, "29", "1") == 1, is_favorite=_nested(d2, "31", "1") == 1, is_locked=_nested(d2, "39", "1") == 1)


def _items(data, key):
    root = data.get("1", {}) if isinstance(data, dict) else {}
    items = root.get(key, []) if isinstance(root, dict) else []
    return [items] if isinstance(items, dict) else items


def parse_db_update(data):
    root = data.get("1", {})
    media = [_media_item(d) for d in _items(data, "2") if isinstance(d, dict)]
    deletions = [d["1"]["2"]["1"] for d in _items(data, "9") if _nested(d, "1", "1") == 1]
    return root.get("6") or "", root.get("1") or "", media, deletions
