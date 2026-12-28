# Replicate: design and bridge contract

[Back to the technical reference](REFERENCE.md) · Issue #85

Replicate brings every other signed-in Google account in line with one
reference account chosen by the owner: the same photos, the same albums with
the same contents, the same archive and favourite state. A normal backup fills
each account from the Mac's Photos library; Replicate copies what was done in
Google Photos itself.

## What was measured before building

On a gpmc library cache of a real account (2026-11-30, 109,993 rows):

- 28,334 rows are canonical library items; 81,659 are not. Every
  non-canonical row is one album entry: its `collection_id` is the album's id
  (182 ids equal the album ids Google's web listing gives; group sizes equal
  the album sizes, for example 1,295 and 1,295).
- An album entry has its own media key, different from the library item's.
  The two are joined by `dedup_key`, which is the URL-safe base64 of the
  content SHA-1 (81,501 of 81,659 entries have a library item with the same
  key; the other 158 are items that exist only inside an album, such as other
  people's photos in a shared album).
- `is_archived` matched the account's archive exactly (6,412). The row also
  carries `is_favorite`, `trash_timestamp` and `quota_charged_bytes`
  (zero on every row of this account, which only ever received Pixel XL
  uploads).
- 248 canonical rows have `is_locked` set: Locked Folder items are in the
  sync like any other.
- 589 rows have no content hash; gpmc falls back to the media key for them.
  An account always has some, so this alone says nothing is wrong.

Measured on gpmc 0.9.0's decoder with real protobuf bytes (the review of this
feature): gpmc pins only the file name when it decodes a library page, and
blackboxprotobuf guesses every other field from the first entry of the page.
A dedup key that happens to parse as protobuf came back as a dict on 108 of
20,000 pages, and a short album title ("Hi", "P1") did the same and pushed
every later title on its page under another key. Read loosely, the first
makes a photo look gone from the reference and the second hides albums.

So the mobile sync gpmc already speaks is enough to read a whole account. Not
yet measured on a live account: the album list with titles (sync field 3,
whose parser gpmc 0.9.0 has commented out), and downloading an item that
exists only inside an album.

gpmc 0.9.0 has no call that takes an item out of an album. Replicate therefore
lists album removals but cannot apply them; trashing is supported.

## Rules

1. **Nothing counts against storage.** Every byte that lands in an account is
   sent by `Client.upload` with `upload_flags("original")` (the Pixel XL
   commit), exactly as a backup does. No server-side copy or "save to
   library" call exists in the code. After a run the target is read again and
   `quota_charged_bytes` of every copied item is reported.
2. **Match by content.** Items are matched across accounts by `dedup_key`,
   never by media key or file name.
3. **Additive unless confirmed.** Removals are planned only against a ledger
   of the last completed run (so "the target has something extra" is never a
   removal), shown in full, and applied only when the request says
   `confirm_removals: true`. A removal is a move to the trash. A removal
   that was not confirmed stays in the ledger and is shown again on every
   run until it is confirmed or no longer applies (the reference has the
   item again, or the target no longer has it).
4. **A full read every time.** A snapshot is a complete initial sync, not a
   delta: the 2026-11-30 cache held 572 album ids for 203 live albums, so a
   delta cache keeps entries of albums that no longer exist.
5. **Both directions busy.** Downloads from the reference and uploads to the
   target overlap: an item starts uploading as soon as it is on disk.
6. **Resumable.** The ledger is rewritten after every album the run creates,
   so a stopped run never creates the same album twice.
7. **Read strictly, and hold back when the read is not whole.** The library
   pages are decoded with every length-delimited field Replicate reads
   pinned to its type (`LIBRARY_PAGE_TYPE` in `gpmc_bridge.py`): strings,
   the hash bytes, and the containers of the flags as messages. Scalars are
   left to the decoder, because a scalar's wire type is not a guess; pinning
   one as a varint made a fixed64 read as 0. Whatever still does not have
   the pinned type, on a row, the page or the root, is counted as
   `undecoded`, and a snapshot with any is not `complete`. A row that
   tripped is never filed with default values: it is filed as unreadable
   (`u`) and left alone like a locked item, on both sides. No removal is planned or applied from a reference snapshot
   that is not complete, and no album is created on a target whose snapshot
   is not complete or has albums without a title.
8. **The Locked Folder is left alone.** A locked item is never copied, never
   added to an album, never has a flag changed and never becomes a removal,
   on either side.
9. **A trash is confirmed twice.** By the owner, and by the reference: just
   before an item is trashed on a target the reference is asked for it by
   content hash, and an item it still holds is not trashed.
10. **Nothing is added to an album whose record does not say it is
    private.** That is the test for "other people can see it", read from the
    album's record (under `sharing` below, with what it was measured on and
    what it was not). Such an album is never added to, whoever's photos it
    holds. An existing private album paired only by
    its title is added to only with `allow_title_fills: true`, which the app
    sends after the owner has seen the titles and confirmed for that
    account; an album Replicate made itself, or one confirmed once, is paired
    in the ledger and needs no asking again.
11. **Private data stays local.** Snapshots, plans and ledgers are 0600 files
   under the app's Application Support folder; snapshots are deleted when a
   run ends. Titles, file names and addresses are redacted before they reach
   the timeline or a diagnostic report.

## Bridge commands (protocol 1, additions only)

All three follow the existing conventions of `Bridge/gpmc_bridge.py`: one JSON
request, newline-delimited events carrying `type` and `v`, `fatal`/`stopped`
last, the same exit codes, `auth_data` only in the request body, usable both
one-shot and in a `serve` session.

### `snapshot`

```json
{"command": "snapshot", "auth_data": "...", "out": "/abs/snapshot.json", "timeout": 60}
```

Walks `Api.get_library_state("")` and then `Api.get_library_page_init(token)`
until no resume token is left. Writes `out` atomically with mode 0600:

```json
{"v": 1, "taken_at": "2026-12-20T01:02:03Z", "complete": true, "account": "0123456789abcdef",
 "items": {"<dedup_key>": {"k": "<media key>", "n": "IMG_1.HEIC", "s": 123, "t": 1700000000000,
                          "a": 0, "f": 0, "x": 0, "q": 0, "l": 0, "u": 0}},
 "albums": {"<album id>": {"title": "Trip", "total": 12, "type": 1, "key": "<collection id>",
                           "fields": ["1", "2", "4"], "others": 0, "unmatched": [], "sharing": 1,
                           "shape": ["1=text(22)", "2.5=text(4)", "2.7=12", "2.8=1"],
                           "members": {"<dedup_key>": "<album entry media key>"}}},
 "album_only": {"<dedup_key>": {"n": "IMG_9.JPG", "s": 456, "t": 1700000000000}},
 "untitled": 0, "unhashed": 0, "undecoded": 0, "unreadable": 0, "locked": 0}
```

- `account` is the first 16 hex digits of the SHA-256 of the signed-in
  address, lower-cased, with Gmail's dots and `+tag` dropped; it ties a snapshot, a plan and a ledger to their
  accounts without writing an address anywhere.
- `items` holds canonical items only, keyed by `dedup_key`. `a` archived, `f`
  favourite, `x` trashed, `l` in the Locked Folder, `q` quota charged bytes,
  `t` capture time in milliseconds. An item whose dedup key is not a content hash (gpmc falls
  back to the media key) is left out and counted in `unhashed`.
- `albums` is built from the non-canonical items grouped by `collection_id`,
  with title, total and type from the collection list (sync field 3). The
  collection is looked up by both of its ids (`d["1"]` and
  `d["4"]["2"]["3"]`), because which of the two the items carry is not
  measured yet. A group whose collection has no title is not written to
  `albums`: it is counted in `untitled` and kept under `untitled_albums`
  (`{"<album id>": {"total": N, "members": {...}}}`, absent in a snapshot of
  0.9.0 and read as empty), which the planner uses to hold back an album it
  might duplicate. `albums` is keyed by the id the entries carry;
  `key` is the collection's own id (`d["1"]`), the one `create_album`
  returns and `add_media_to_album` takes, so the two may differ.
- `fields` lists the field numbers of the album's collection entry, and
  `type` its type. Nothing acts on either.
- `sharing` is field 2.14.1 of the album's record, or null when the record
  has no plain number there. Measured 2026-12-21 on reads of three real
  accounts: 2 on the seven albums the owner of one account had shared (known
  from the web) and 1 on its other 197; 1 on all 834 albums of the other two
  accounts. A test the same day on the reference account, with three albums
  of one photo each made on the web: the one left alone read 1 some forty
  minutes after it was made; the one shared by a link read 2; the one
  shared by inviting a person, with no link, read 2; and both shared ones
  read 1 again, with the same layout as the one left alone, at the next
  read after "Make private" (turning the link off, or removing the only
  person, is that same step on the web). So the field follows sharing by
  link and by invitation in both directions, and no value other than 1 and
  2 has been read on 1,041 albums. **An album is private only when
  `sharing` is exactly 1.** Not measured: an album joined from someone else
  (none has come with a record of its own), partner sharing, an album
  shared from a phone, how long after a change the read shows it (the reads
  here came 9 to 40 minutes later), and what the record carries in the
  moments after an album is created. The claim stays "the record says
  private" and the owner's confirmation of the titles stays the last
  check; nothing re-reads an album between the preview and the run, so an
  album shared in that window is still filled.
  A state of 2 and a state that is not a reading (null, a number other
  than 1 and 2, or an album with `shape` and no `sharing`) are both
  "shared" for filling, and differ in one thing. Beside a shared album the
  reference album of that title gets a new private album. Beside an unread
  one that would be a second album of the same photos, and one for every
  matching title if the field ever moved or changed its numbers, so a
  target with any unread album gets no album created at all:
  `held.album_create` is `target_incomplete`, as for a read that was cut
  short, and the page says its albums could not all be read. The page does
  not name the album; `summary.albums_unread` in the plan file counts them,
  and a paired album in that state is listed with the shared ones.
- `others` is the number of an album's members that have no canonical item
  in this account: other people's photos. An entry whose hash pairs with an
  unhashed canonical item of the same name, size and time is the account's
  own and is not counted (measured on the old cache: 7 such entries in 5
  private albums, which would otherwise have read as shared). It is a
  floor, not a test: an album joined from someone else showed 139 foreign
  entries of 144, but the owner's own shared albums showed 0 or 1.
  `unmatched` lists the dedup keys counted; nothing acts on the list. The
  count was the test for "shared" up to 0.9.1 and is wrong both ways: it is
  zero on an album the owner has shared, and above zero on private albums
  (2026-12-21: six of 213 to 3,267 photos on one account held 1 to 10 such
  members, every one a photo the reference holds in its own library; why
  that account has the entry without the item is not established). It also
  moves with a run's own copies. It is still used in two places. A snapshot
  with no `sharing` key (0.9.1 or earlier) is judged by it as before; an
  album with `shape` and no `sharing` is not such a snapshot and reads as
  shared. And a private album in which a tenth or more of the members are
  such entries is held all the same (the private albums measured had at
  most 0.66%, and the smallest of them 213 photos; an album of ten
  photos or fewer with one such entry is therefore still taken for shared and
  gets a second album, which is not measured either way): no album joined from another person has been read with a
  record of its own (in those reads they had none, so no title, and were
  never candidates), and should one come with a private state this is what
  is left to stop it. That is a floor, not a proof, and for that one
  unobserved case it is weaker than 0.9.1 was: a run copies the reference's
  photos into the library, so if the reference also holds the joined
  album's photos the album falls under the tenth once more than nine tenths
  of them are copied, where 0.9.1 held it until the last one. An empty album
  is in no snapshot (the read leaves it out), so where apply takes over an
  album after a failed create it asks the record's `sharing` directly.
- `shape` is the layout of the album's record: every path with the kind of
  value there, a number below 1,000 as it is, a larger one as `number`, text
  and bytes as a length. Nothing acts on it. It is how `sharing` was found
  (the top-level field numbers are the same for a shared and a private
  album), and it stays so the next unknown can be read the same way. An
  untitled album whose record was read carries it too.
- `u` marks an item whose row could not be read; `unreadable` counts them,
  and an album carries its own `unreadable` count when an entry of its was
  dropped for that reason (the album then reads as partial).
- `undecoded` counts items and collections that did not have the pinned
  types, and keys of blackboxprotobuf's alternate-type form (`5-1`) where
  the snapshot reads. Any makes `complete` false.
- `album_only` gives the name, size and time of every album member that has
  no canonical item in this account: a copy needs them and `members` does
  not carry them.
- Events: `snapshot_progress {pages, items}` at most twice a second, then
  `snapshot {items, albums, entries, archived, favourites, trashed, untitled,
  unhashed, undecoded, unreadable, locked, shared_albums, complete, quota_bytes}` and `done`.

### `replicate-plan`

```json
{"command": "replicate-plan", "source": "/abs/source.json", "target": "/abs/target.json",
 "ledger": "/abs/ledger.json", "out": "/abs/plan.json",
 "scopes": {"photos": true, "albums": true, "archive": true, "favourites": true, "removals": true}}
```

No `auth_data`, no network. `ledger` may name a file that does not exist.
Writes `out` (0600):

```json
{"v": 1, "source_taken_at": "...", "target_taken_at": "...",
 "source_account": "0123456789abcdef", "target_account": "fedcba9876543210",
 "held": {"removals": null, "album_create": null},
 "copy": [{"dedup": "...", "key": "<source media key>", "name": "IMG_1.HEIC", "size": 123,
           "time": 1700000000000, "album_only": false}],
 "albums": [{"source": "<album id>", "title": "Trip", "target": "<album id>" , "add": ["<dedup>"],
             "partial": false, "matched": "title", "held": null}],
 "archive": {"set": ["<dedup>"], "clear": ["<dedup>"]},
 "favourite": {"set": ["<dedup>"], "clear": ["<dedup>"]},
 "removals": {"trash": [{"dedup": "...", "name": "IMG_2.HEIC"}],
              "album": [{"source": "<album id>", "target": "<album id>", "title": "Trip",
                         "dedup": "...", "name": "IMG_3.HEIC"}],
              "albums_deleted": ["Old trip"], "alarm": false},
 "skipped": {"target_trashed": 0, "untitled_albums": 0, "unhashed": 0, "locked": 0, "unreadable": 0},
 "summary": {"copy": 1, "copy_bytes": 123, "albums_create": 0, "albums_fill": 1, "album_adds": 1,
             "title_fills": 1, "title_fill_adds": 1, "albums_held_shared": 0,
             "archive": 1, "favourite": 0, "trash": 1, "album_removals": 1}}
```

With S the source's canonical items that are not trashed and not locked, T
the same for the target, and X the target's trashed items:

- **held**: `removals` is `"source_incomplete"` when the source snapshot is
  not complete, and then no removal is planned. `album_create` is
  `"target_incomplete"` when the target snapshot is not complete, and then
  no album is planned for creation (an existing album can still be filled).
  An album without a title on the target no longer holds every creation
  (0.9.0 did, and one such album stopped two unrelated albums on the first
  real run): the hold is per album, below. A locked item on
  either side is in no part of the plan; the reference's are counted in
  `skipped.locked`, and for removals a locked reference item counts as
  still there.
- A ledger that names other accounts than the two snapshots is refused
  (`fatal`, kind `request`).

- **copy** (`photos`): every key in S that is in neither T nor X. With
  `albums`, also every album member that has no canonical item in the source
  and is in neither T nor X (`album_only: true`, `key` is the album entry's
  media key). A key in X is never restored; it is counted in
  `skipped.target_trashed`.
- **albums** (`albums`): one entry per titled source album with at least one
  member. `target` is, in order: the album the ledger maps this source album
  to, if the target still has it; else a target album with the same title
  that no other source album has taken, the one sharing the most members
  when several have the title (ties: the larger, then the smaller id); else
  `null`, meaning create. Source albums are resolved in order of size,
  largest first, so two source albums with one title take two target albums.
  `add` is every member the target album lacks that is, or after `copy` will
  be, in the target's library. `partial` is true when the number of members
  read differs from the collection's `total`. A source album with no target
  and nothing that can be added is left out, so that planning again after a
  run reaches an empty plan; an album already mapped stays in with an empty
  `add`, so the ledger keeps the pairing. `matched` says how the target was
  found: `ledger`, `title` or `new`. A target album that is shared by the
  test above (`sharing` not exactly 1, or a tenth or more of its members with
  no library item) is never a title candidate: the source album gets a new
  private album. Two rules that tried to settle this from `others` alone
  were written and withdrawn, one in 0.9.1 (pair the album and hold it) and
  one before release (the album is the account's own when the reference
  holds every unmatched member): a run's own copies change `others`, so an
  album another person shared came to read as private part of the way
  through. Run on the saved reads of the account where the duplicates were
  found, the plan creates 3 albums where 0.9.1 planned 9 and pairs the six
  by title, with 0 to 31 photos to add. A shared album that
  the ledger maps keeps its pairing but gets nothing added: `held` is
  `"target_shared"`, `add` is empty and `would_add` says how many were held
  back. A reference album that would be created is held the same way, with
  `held` `"target_untitled"` and no target, when an album without a title on
  the target has at least half of its own readable members in it: that album
  may be the same one, and creating a second would duplicate it. An untitled
  album that shares fewer, or an empty one, holds nothing (2026-12-21, a
  read of a real account: an untitled album of 71 shared 1 to 9 photos with
  six albums of 213 to 3,257 and is a copy of none). Apply derives both
  holds again from the snapshots it is given: a plan that creates an album
  an untitled one holds back, or adds to an album with `others` above zero,
  is refused. So is a plan that names a target album by anything but the id
  the target snapshot files it under (an album has a second id that Google
  accepts, and under that one its `others` could not be read), one that
  creates an album the source snapshot does not list, and one that creates
  any album from a target snapshot that is not complete. The summary
  counts these in `albums_held_untitled`, and `albums_create` counts only
  albums that will be created. Matching by the album's `type` is deliberately not done: what its
  values mean is not measured, and a shared reference album must still pair
  with its private mirror on a target.
- **archive**, **favourite**: for every key in both S and T whose flag
  differs, and for every key in `copy` whose source flag is set.
- **removals** (`removals`, and only when a ledger exists): `trash` is every
  key the ledger says was in the source that is no longer in S and is in T.
  `album` is every member the ledger recorded for a mapped album that the
  source album (still existing, not `partial`) no longer has and the target
  album still has, unless that member is already in `trash`: trashing takes
  it out of the album, and it is listed once. `albums_deleted` names ledger albums the source no longer
  has; nothing is done about them. `alarm` is true when `trash` is more than
  the larger of 50 and 5 percent of the ledger's library.
- A scope that is false leaves its part of the plan empty. `scopes` left out
  means every scope.

Events: `plan {summary, skipped, alarm, held, path}` and `done`.

### `replicate-apply`

```json
{"command": "replicate-apply", "auth_data": "<target>", "source_auth_data": "<source>",
 "plan": "/abs/plan.json", "source": "/abs/source.json", "target": "/abs/target.json",
 "ledger": "/abs/ledger.json", "work_dir": "/abs/tmp", "threads": 8,
 "confirm_removals": false, "allow_title_fills": false,
 "max_temp_bytes": 2147483648, "timeout": 60}
```

`threads` defaults to 4 and `max_temp_bytes` to 2 GiB. Refused before any
sign-in (`fatal`, kind `request`): two credentials of the same account; a
plan whose `source_taken_at`, `target_taken_at` or accounts differ from the
snapshot files given; a ledger of another pair; a credential whose address
does not match the plan's account for its side. A plan is therefore only ever
applied to the account it was made for, from the read it was made from.

In this order:

1. **Copy.** Each item is downloaded from the source account (an address
   from `get_download_urls(key)`, the same checks as `verify-original`:
   Google hosts only, no credentials on the download), written under
   `work_dir`, and accepted only when its SHA-1 is `dedup`. gpmc documents
   one address for the original, `1.5.2.6`. The first real run (2026-12-20)
   found six videos whose answer has no such field and an edited photo whose
   `1.5.2.6` is not the file its key hashes, so up to four addresses of the
   answer are tried in turn: `1.5.2.6`, those under `1.5.3`, any other
   under `1.5`, any elsewhere, and `1.5.2.5` (the edited photo) last. The
   hash is the only proof; bytes that do not match are never uploaded. A
   transfer that ends before the length Google declared is a failure to try
   again, not another file (an answer that comes encoded declares the bytes
   on the wire, so there the hash alone decides). A
   copy taken from another field logs `original for <dedup> came from field
   <path> (<host suffix>)`; one that finds nothing logs each address's field
   path and outcome and the answer's skeleton (field paths and kinds, never
   a value). Measured on 2026-12-21 with real accounts: six videos (.mp4
   and .mov, up to 131 MB) had their original at `1.5.3.5` and all six were
   copied; a copy Google Photos itself made of a photo (a "remix") had
   `1.5.2.6` and `1.5.2.5`, neither served the bytes its key hashes, and it
   is not copied. Other layouts are not measured. The file then has its modification time set to `time`, uploaded to the target with
   `upload_flags("original")`, and deleted. `threads` downloads and `threads`
   uploads run at once; downloads pause while the files waiting on disk
   exceed `max_temp_bytes` (a single larger file still goes, alone).
2. **Albums.** Create (`create_album`) or fill (`add_media_to_album`, 500
   keys a call, the existing retry and refusal handling). The ledger is
   rewritten after every album. A create is never retried in place: Google
   can make the album and still answer 500, and a retry then makes a second
   one. A create that fails that way is put aside; when the other albums
   are done the target is read once more, an album with that title that the
   target snapshot did not have is adopted (`albums_adopted`), and only what
   is still missing is created once more. An album is adopted only if no
   entry of this run owns it, its total is at most the number of keys the
   failed create sent, and it holds no photo of another account; if that
   read of the target was not sound, nothing is created and the album is
   reported failed and retryable. An album Google refuses for a reason other
   than the rate limit, the network or the sign-in is reported
   (`replicate_album_failed`) and the next album goes on.
   Only an entry with `matched: "ledger"` is filled without asking, and
   apply refuses a plan whose `ledger` entry the ledger file does not pair
   with that target, or whose `new` entry names a target: the plan sits on
   disk between preview and apply. Any other entry with a target (title, a
   missing or an unknown value) counts as matched by title.
   Without `allow_title_fills: true` an album with `matched: "title"` gets
   nothing added and its pairing is not written to the ledger, so the next
   plan says `title` again and the owner is asked again
   (`title_fills_unconfirmed`). A held album is skipped.
3. **Archive and favourites.** `set_archived` in batches of 500,
   `set_favorite` one key at a time on the thread pool. A change Google
   refuses for a reason other than a rate limit, the sign-in or the network
   is reported (`replicate_flag_failed`, `flags_failed`) and the run goes on;
   a refused archive batch is halved down to single keys, unless Google
   refuses every key, in which case the batch fails as one event with a
   count.
4. **Removals.** Only with `confirm_removals: true`, and never from a source
   snapshot that is not complete. Each candidate is first looked up in the
   reference by content hash (`find_remote_media_by_hash`): one the
   reference still holds, and that its snapshot does not list as trashed, is
   not trashed and stays pending (`removals_still_in_reference`); one whose
   lookup fails stays pending too (`removals_unchecked`). Whether Google
   answers that lookup for an item in the trash is not measured, which is
   why the snapshot's own trash flag is consulted. Then
   `move_remote_media_to_trash` in batches of 500. Album removals cannot be
   applied; on a confirmed run they are counted in
   `album_removals_unsupported`. Without confirmation every planned removal
   is counted, once per item, in `removals_unconfirmed`.
5. **Ledger.** Written (0600, atomic) with what is now true:

```json
{"v": 1, "written_at": "...", "library": ["<dedup>"],
 "albums": {"<source album id>": {"target": "<album id>", "title": "Trip", "members": ["<dedup>"]}}}
```

   `library` is every key of S that the target now holds, plus every planned
   trash key the target still holds; `members` is every member of the source
   album the target album now holds, plus every album-removal candidate.
   Keeping the two is what makes an unconfirmed removal come back. If a
   trash call fails, the ledger is written before the error is raised: the
   batches that went through are applied, the rest stay pending.

Events:

- `replicate_progress {phase, done, total, bytes_down, bytes_up}` with phase
  `copy`, `albums`, `archive`, `favourite` or `removals`, at most twice a
  second and once at the end of each phase.
- `replicate_item {dedup, media_key, status}` with status `uploaded` or
  `existing`, as Google confirms each copy.
- `replicate_item_failed {dedup, name, message, retryable}`.
- `replicate_album {source, target, title, created, added, matched, held, adopted?}` after each
  album; `held` is null, `target_shared`, `target_untitled` or `title_unconfirmed`.
- `replicate_flag_failed {dedup, name, message, retryable, count}`; `dedup` is null for a whole batch.
- `replicate_album_failed {source, title, message, retryable}`.
- `replicate_done {copied, existing, failed, albums_created, albums_filled, albums_failed,
  albums_adopted, album_adds, title_fills_unconfirmed, archived, unarchived, favourited,
  unfavourited, flags_failed, trashed, removals_unconfirmed, removals_still_in_reference, removals_unchecked,
  album_removals_unsupported}` and `done`.

An HTTP 429 anywhere ends the request with `fatal {kind: "rate_limit"}`, as an
upload does; the ledger written so far stands and the next run continues.

Failure messages for copied items are worded by the bridge ("Google refused
the upload (HTTP 413)") and never carry Google's own text, which can hold a
signed URL.

The code is `Bridge/replicate.py`, loaded only when one of these commands
runs. It never imports `gpmc_bridge`: the bridge passes itself in, because a
second import of the script would be a second module with its own stop
signal. A runtime that carries only `gpmc_bridge.py` still serves every other
command.

## The app

- A **Replicate** section in the sidebar. The owner picks the reference
  account; every other signed-in account whose storage check passed is a
  target.
- **Preview** reads the reference and each target (`snapshot`), plans each
  target (`replicate-plan`) and shows per target: photos to copy and their
  size, albums to create and to fill, archive and favourite changes, and
  removals.
- **Albums** to create, and existing albums that get photos added, are listed
  by title per target before a run. Existing albums are split into those
  paired by an earlier Replicate and those matched by title. The second
  group gets photos only after the owner confirms it for that account, from
  a sheet that lists the titles. An album whose record says it is shared is
  not in either group: it is listed as left alone, and so is a paired album
  whose record has come to say so since. The sheet tells the owner not to
  confirm if they know one of the listed albums is shared. A list that cannot
  be decoded, or that does not match any of the plan's counts (create, fill,
  title fills, and both held counts), is reported as unreadable: title fills
  cannot be confirmed, and the held counts are still shown from the plan.
- **Targets.** An account left out of backups is not a target, and every
  target has its own switch, so Replicate can be tried on one account.
- **Held back.** The page says when no removals are proposed because the
  reference could not be read whole, and when no albums are created on a
  target because its own albums could not all be read. It shows the Locked
  Folder count and the unreadable count of every read.
- **Removals** are listed by name in a warning sheet per target. They are
  applied only after the owner confirms that sheet; without it the run is
  additive. Album removals are shown as "do by hand".
- **Replicate** applies each target's plan (`replicate-apply`), then reads the
  target again and plans once more: what is left, and the storage charged for
  the copied items, are the result shown. The page says the copies cost
  nothing only when every copy was reported by the run, found again in a read
  that was whole, and read as 0 bytes; otherwise it says how many were not
  found again, or could not be read, and that their charge is not known.
- After a Stop, a failure or a rate-limit hold, a try ends without
  `replicate_done`: its counts are shown as "at least N" or "not known" (the
  trash, archive and favourite counts come only in that event), and an account
  that was not read again is marked stopped, failed or not checked, never done.
- Replicate and a backup never run at the same time. The first write to an
  account after a preview, by a backup, device import or Messages upload (an
  `upload` or `add-to-album` request) or by an iCloud backup (when it is handed
  to its helper, whose uploads the app cannot see coming), discards the plan
  ("A backup ran since the preview. Preview again."): `replicate-apply` checks
  a plan only against the snapshot files it was made from. A run that writes
  nothing leaves the plan.
- `threads` is the number chosen in Settings; on Automatic it is the width a
  backup ramps up to, so both directions are used in full from the start.
- A rate limit follows the backup's rule: wait the back-off, read and plan
  that target again, and continue with half the threads, at most three times
  per target. The owner's confirmation of removals carries over only if the
  new list is within the list they confirmed.
- Files live under `Application Support/<bundle id>/Replicate/`: snapshots and
  plans for the length of a run, one ledger per reference and target pair.
  Removing an account deletes its plans and snapshots and keeps the ledgers it
  is in, rewritten without the album titles (content hashes, album ids and a
  short hash of each address are what is left), so that adding it again fills
  the paired albums rather than creating second ones beside an album renamed or
  shared since. A ledger that cannot be rewritten is deleted. The kept ledger
  also keeps its `library` list, so the first plan after the account is added
  back can propose trashing an item the reference dropped while it was away
  (still only once the removals are confirmed).

### On Windows

[REFERENCE.md](REFERENCE.md#replicate-on-windows) lists where the Windows page
differs from the Mac's.

### On Android

The Android app sends the same three commands in process (`android_bridge.replicate`,
one client per request) from a foreground worker, and follows the rules above.
What differs:

- A target is every other account with **Include in backups** on; Android has no
  storage check, and an account added next to another starts off.
- The reviewed plan is held in memory and in the app's private files. A new
  process deletes the files, so nothing can apply a plan it never showed. A
  backup begun after the preview drops the plan too, as an account change does.
- Stopping and Google's 429 need the adapter's help, since there is no child
  process to end and Python logging is off: the bridge's own stop checks read
  Cancel directly, as they see SIGTERM on the Mac, and the adapter ends uploads
  at their next progress report, raises the 429 gpmc would only have logged, and
  returns only when the request's threads have ended.
- Accounts and switches are locked for the length of a run, so no target is left
  out part way.
- Snapshots, plans and ledgers are under `noBackupFilesDir/replicate`, downloads
  in the cache directory.
- Removing an account keeps its ledgers with every `albums.*.title` removed, so
  adding it again pairs as before: without a ledger, a target album renamed or
  shared since would be planned a second time. What remains is content hashes,
  album ids and a short hash of each address. A ledger that cannot be rewritten
  is deleted.

### On iOS

The iPhone and iPad app has a **Replicate** tab. The controller, its rules and
the page's wording are the Mac's own (`PhotosBackupCore`), and it sends the same
three commands to the same Python engine, run inside the app. Its engine
starts on a real iPad; no preview or run has been made on a device or against a
real account. What differs:

- The app has to stay open. iOS suspends an app that is not in front and
  Replicate asks for no background time, so leaving the app pauses a run, which
  may then fail or be ended with the app. The screen stays awake while a preview
  or a run is going. A run the app was closed under is reported as unfinished at
  the next launch, with nothing claimed about it.
- `max_temp_bytes` is 512 MiB, less when the device is short of space (never
  into the last 1 GB, but at least 64 MiB); one larger file still goes, alone.
  Free space is not checked for that one file: a video larger than what is
  free fills the device and then fails as that item, and the rest carry on.
- `threads` is 8, as many as a backup sends to one account from a phone.
- "When to back up" does not apply to Replicate. On a metered connection the
  page says so before a run.
- Replicate and a backup never run at the same time: no backup starts, from the
  app, a shortcut, the background task or Choose Photos, and an account cannot
  be removed while a run is going. A backup's first upload or album change
  discards the previewed plan; the app's own client announces each such call.
  An automatic backup that comes due during a preview or a run is not queued:
  it runs at its next ordinary trigger, not when Replicate ends.
- Stop cannot cut short a request that is already waiting on Google, as ending
  the engine's process does on the Mac. The run stops when that request
  answers or times out, which can take minutes.
- Snapshots, plans and ledgers are under `Application Support/<bundle id>/Replicate/`
  in the app's container, kept out of iCloud and computer backups.

## Not in this version

- Taking an item out of an album on a target.
- Restoring something from a target's trash.
