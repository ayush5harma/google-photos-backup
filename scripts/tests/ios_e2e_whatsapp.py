#!/usr/bin/env python3
"""A made-up WhatsApp data folder for scripts/ios-e2e.sh.

`make FOLDER PHOTO` writes the three tables with the columns the app reads and tiny
files that are not real media; `grow FOLDER` adds one photo to the first chat
and renames it. manifest.json beside the data says what Google should end up
holding; scripts/tests/ios_e2e_check.py reads it. PHOTO is a file that is in
the Photos library too: the same bytes are sent in the second chat.
"""

from __future__ import annotations

import hashlib
import json
import sqlite3
import sys
from pathlib import Path

DATA = "group.net.whatsapp.WhatsApp.shared"


def media(db: sqlite3.Connection, data: Path, chat: int, name: str, content: str) -> str:
    path = f"Media/1555010{chat}@s.whatsapp.net/0/0/{name}.jpg"
    file = data / "Message" / path
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_text(content, encoding="utf-8")
    row = db.execute("SELECT COUNT(*) FROM ZWAMESSAGE").fetchone()[0] + 1
    db.execute("INSERT INTO ZWAMESSAGE VALUES (?,?,?,1,0)", (row, chat, 700000000 + row))
    db.execute("INSERT INTO ZWAMEDIAITEM VALUES (?,?,?,0,0)", (row, path, row))
    return path


def make(folder: Path, photo: Path) -> None:
    data = folder / DATA
    data.mkdir(parents=True)
    db = sqlite3.connect(data / "ChatStorage.sqlite")
    db.executescript(
        "CREATE TABLE ZWACHATSESSION (Z_PK INTEGER PRIMARY KEY, ZCONTACTJID TEXT, ZPARTNERNAME TEXT,"
        " ZSESSIONTYPE INTEGER, ZARCHIVED INTEGER, ZHIDDEN INTEGER, ZREMOVED INTEGER);"
        "CREATE TABLE ZWAMESSAGE (Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER, ZMESSAGEDATE TIMESTAMP,"
        " ZMESSAGETYPE INTEGER, ZISFROMME INTEGER);"
        "CREATE TABLE ZWAMEDIAITEM (Z_PK INTEGER PRIMARY KEY, ZMEDIALOCALPATH TEXT, ZMESSAGE INTEGER,"
        " ZFILESIZE INTEGER, ZMOVIEDURATION INTEGER);"
    )
    for chat, name, hidden in ((1, "E2E Chat One", 0), (2, "E2E Chat Two", 0), (3, "E2E Chat Off", 0),
                               (4, "E2E Chat Hidden", 1)):
        db.execute("INSERT INTO ZWACHATSESSION VALUES (?,?,?,0,0,?,0)",
                   (chat, f"1555010{chat}@s.whatsapp.net", name, hidden))
    one = [media(db, data, 1, "e2e-wa-1", "one"), media(db, data, 1, "e2e-wa-2", "two"),
           media(db, data, 1, "e2e-wa-3", "sent in both")]
    two = [media(db, data, 2, "e2e-wa-4", "sent in both"), media(db, data, 2, "e2e-wa-5", "five")]
    shared = media(db, data, 2, "e2e-wa-9", "")
    (data / "Message" / shared).write_bytes(photo.read_bytes())
    two.append(shared)
    # Google holds these bytes before the chat sends them (the fake is started
    # with their SHA-1), so they are filed and never archived.
    there = media(db, data, 2, "e2e-wa-10", "already in Google")
    two.append(there)
    absent = [media(db, data, 3, "e2e-wa-6", "off"), media(db, data, 4, "e2e-wa-7", "hidden")]
    db.commit()
    db.close()
    save(folder, {"albums": {"WhatsApp \u2013 E2E Chat One": one, "WhatsApp \u2013 E2E Chat Two": two},
                  "absent": absent, "photos": [shared], "existing": [there],
                  "private": ["E2E Chat", "1555010", "e2e-wa-"]})


def existing(folder: Path) -> None:
    """The SHA-1 Google is to hold already."""
    manifest = json.loads((folder / "manifest.json").read_text(encoding="utf-8"))
    for path in manifest["existing"]:
        print(hashlib.sha1((folder / DATA / "Message" / path).read_bytes()).hexdigest())


def grow(folder: Path) -> None:
    data = folder / DATA
    db = sqlite3.connect(data / "ChatStorage.sqlite")
    path = media(db, data, 1, "e2e-wa-8", "came later")
    db.execute("UPDATE ZWACHATSESSION SET ZPARTNERNAME = 'E2E Chat Renamed' WHERE Z_PK = 1")
    db.commit()
    db.close()
    manifest = json.loads((folder / "manifest.json").read_text(encoding="utf-8"))
    manifest["albums"]["WhatsApp \u2013 E2E Chat One"].append(path)
    save(folder, manifest)


def save(folder: Path, manifest: dict) -> None:
    (folder / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")


if __name__ == "__main__":
    {"make": make, "grow": grow, "existing": existing}[sys.argv[1]](*map(Path, sys.argv[2:]))
