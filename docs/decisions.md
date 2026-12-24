# Architecture decisions

This index summarises the technical decisions that shape EasyNotes. Entries
describe the design, not a guarantee that a feature has been fully validated;
see the [project status](../README.md#project-status) and
[security policy](../SECURITY.md).

Each entry has a stable anchor (`#adr-0001`, `#adr-0002`, and so on) used by
comments throughout the repository.

<a id="adr-0001"></a>
## ADR 0001 — CRDT: Yrs, with items in a map and fractional order keys

**Accepted.** Notes are Yrs documents. Items live in a map and are ordered by
fractional order keys, so two people editing the same list merge without a
central sequence. Yrs was chosen on runtime and bundle-size measurements over
Automerge.

<a id="adr-0002"></a>
## ADR 0002 — One Rust core everywhere, including the web

**Accepted.** `easynotes-core` holds crypto, the CRDT, storage and sync, and
compiles natively and to `wasm32-unknown-unknown`. There is no second
implementation for the browser. The Flutter UI is the only platform layer.

In a tab, only `#[frb(sync)]` bridge methods run the core on the page's thread,
and those only read or hand something over. Every other method, `async` ones
included, runs on a Web Worker, and so does the sync engine: the page's thread
may not wait for a lock, and one it cannot take leaves the core locked for good
(`app/rust/src/executor.rs`).

<a id="adr-0003"></a>
## ADR 0003 — Relay: Rust and axum, Postgres for the log

**Accepted.** The relay is a Rust service built on axum. Each note's log is an
append-only set of rows in Postgres. The relay shares the envelope parser with
the client and stores ciphertext, not note content.

<a id="adr-0004"></a>
## ADR 0004 — Sync: a derived outbox and an echoed acknowledgement

**Accepted, amended by ADR 0016 and ADR 0017.** The outbox is derived from the
local log rather than stored separately. The relay echoes what it has stored,
and settlement trims the outbox. Later decisions batch typing and multiplex
every note on one socket per device.

<a id="adr-0005"></a>
## ADR 0005 — The local store: SQLite with sealed values, not SQLCipher

**Accepted.** The local store is plain SQLite from the bundled amalgamation.
Every value that is not already an envelope is sealed under the master key with
the core's own XChaCha20-Poly1305. No second crypto library, no SQLCipher.

<a id="adr-0006"></a>
## ADR 0006 — Compaction: the log keeps what the relay has not acknowledged

**Accepted.** Compaction writes a snapshot and then replaces the log with the
envelopes the relay has not acknowledged. The snapshot is written first, so an
interrupted compaction leaves a readable log.

<a id="adr-0007"></a>
## ADR 0007 — The note list: opening every note, because the titles are ciphertext

**Accepted, amended by ADR 0009 and ADR 0017.** Listing notes originally meant
opening every note and summarising its document, because titles are encrypted.
ADR 0009 adds a sealed index so the list does not have to open every log.

<a id="adr-0008"></a>
## ADR 0008 — The account document: a document like any other, made of registers

**Accepted.** Personal state — placement, labels, settings, reminders — is a
CRDT under a reserved ID. It is sealed into the same envelopes, appended to the
same log and replayed like a note. Each field is a register, so two devices do
not overwrite unrelated settings.

<a id="adr-0009"></a>
## ADR 0009 — Local search, over a sealed index that the note list reads too

**Accepted.** A per-note sealed metadata row holds the title, item text, counts
and ordering. Search and the note list read that index instead of opening the
full note. The index is encrypted like the note.

<a id="adr-0010"></a>
## ADR 0010 — Forgetting a note: what a delete removes, and what it cannot

**Accepted.** Deleting removes the note's log, snapshot, metadata and key from
the local store. The relay's copy, collaborators' copies and backups are
separate concerns, addressed by ADR 0022 and ADR 0026.

<a id="adr-0011"></a>
## ADR 0011 — The store a browser gets, and the promise it cannot keep

**Accepted.** The browser store reads from memory and hands every mutation to
Dart as a batch of key-value changes. Writes are told, not awaited, because the
web platform cannot promise a synchronous flush of IndexedDB.

<a id="adr-0012"></a>
## ADR 0012 — Compacting the account document: the snapshot goes in the log

**Accepted.** The account document's snapshot is an envelope in its own log.
Compaction replaces the log with that envelope, and opening the account calls
it when the replayed log is longer than the snapshot warrants.

<a id="adr-0013"></a>
## ADR 0013 — The recovery phrase, and what it derives

**Accepted, amended by ADR 0023.** A person is a twelve-word BIP-39 phrase:
128 bits of entropy and a checksum. It derives the account root and the account
keys, but not note keys. It is generated once, shown once and never stored.

<a id="adr-0014"></a>
## ADR 0014 — What the relay learns about a person

**Accepted.** The relay does not learn that two devices belong to one person,
and it has no account identity. It sees opaque note IDs, device public keys,
sizes, timing, addresses and which device keys touch which notes.

<a id="adr-0015"></a>
## ADR 0015 — Invite links: a secret that asks, and an owner who answers

**Accepted, amended by ADR 0023, ADR 0025 and ADR 0030.** An invite is a random
secret carried in the URL fragment, so a browser never sends it to a server.
The owner seals a grant for that secret. Later decisions remove the approval
step and pre-seal the grant so the first person can join while the owner is
offline.

<a id="adr-0016"></a>
## ADR 0016 — Batching edits: typing waits for a pause, and goes as one envelope

**Accepted, amended 2026-10-26.** Typing is held until a pause and folded into
one envelope; a tick or other single gesture goes at once. The amendment sets a
calmer pace and says where a field takes a remote change.

<a id="adr-0017"></a>
## ADR 0017 — One socket per device

**Accepted, amends ADR 0004 and ADR 0007.** One authenticated WebSocket carries
every note, with the note named in each message. A session keeps a per-note
subscription map, and reading never waits for writing.

<a id="adr-0018"></a>
## ADR 0018 — Revocation is a creator-signed key generation

**Accepted, amended by ADR 0023.** Revocation is a creator-signed generation of
the note key. Remaining members receive the new key wrapped for their devices,
and the relay drops the removed key's subscription. The removed person keeps
what they already read.

<a id="adr-0019"></a>
## ADR 0019 — Reminders are account state mirrored to local schedulers

**Accepted.** A reminder is an encrypted account record with a random ID, the
note it belongs to, a UTC fire time, a repeat rule and an IANA time zone. Local
schedulers mirror the records; the relay sees none of the content.

<a id="adr-0020"></a>
## ADR 0020 — An encrypted collaborator directory

**Superseded by ADR 0023.** An earlier design that identified invited devices
and their chosen display names. It was replaced by account member keys and
access packages, where a collaborator is a person rather than a device.

<a id="adr-0021"></a>
## ADR 0021 — Stateless relay tokens

**Accepted.** Relay tokens are signed, versioned payloads containing an expiry,
the device's Ed25519 public key and a random nonce. Every instance can verify
one without a server-side session map, so restarts and extra instances do not
invalidate connected devices.

<a id="adr-0022"></a>
## ADR 0022 — Permanent deletion across one person's devices

**Accepted, amended by ADR 0026.** Permanent deletion writes a monotonic
`deleted:<note-id>` marker to the person's account document. It propagates to
their other devices and overrides note keys, placement and reminders.

<a id="adr-0023"></a>
## ADR 0023 — Share with people: account member keys and access packages

**Accepted, amended by ADR 0025.** Sharing is by account, not by device. The
recovery phrase derives account member keys, and an access package carries the
note key wrapped for the person's devices. A person is one collaborator however
many devices they use.

<a id="adr-0024"></a>
## ADR 0024 — A storage quota for an anonymous relay

**Accepted and built.** A relay enforces per-note and global byte ceilings.
Members compact a note's log to a base to stay under them, and any member may
compact, so a shared note does not depend on its owner being online.

<a id="adr-0025"></a>
## ADR 0025 — A link lets its first person in, once

**Accepted, amended by ADR 0030.** The relay takes one request per invite. The
first guest to present the secret claims it; every later request gets `410`.
There is no owner approval step and no safety code.

<a id="adr-0026"></a>
## ADR 0026 — Deleting an account, and what the relay forgets

**Accepted, amended by ADR 0034.** A signed purge request names one topic. The
relay deletes what the account owns and keeps a tombstone, so a deleted account
does not come back through a stale client. ADR 0034 adds the record a guest
leaves in notes they joined. A purge of a topic with an owner or a registered
compaction key needs no device token, so a person whose access was taken away
can still delete what they shared or compacted. A topic with neither, including
one the relay never stored, is purged only for a caller that may write: with a
device token on a gated relay, and on an open one at a cost to the caller's
write budget for a topic never stored. Such orphan tombstones are counted and
capped by `RELAY_MAX_ORPHAN_TOMBSTONES`.

<a id="adr-0027"></a>
## ADR 0027 — Attachments: descriptors in the note, sealed chunks beside it

**Accepted and built.** Each attachment is a descriptor on the note. Its bytes
are sealed in chunks under a key derived for that attachment and transferred
over HTTP. The relay stores the chunks but cannot read them. Removed
attachments' bytes are reclaimed after a compaction no longer lists them.

**PDFs, accepted 2026-12-23.** A PDF is an attachment like the others, up to
50 MB, with a picture of its first page and its page count in the descriptor.
Other file types are not taken. It is drawn inside the app by PDFium, from
memory: no other app is handed the file, its links do nothing and no scripts
run. The device that adds a PDF reads the picture and the page count from it;
one with a password, or damaged, is attached without them. It took two releases:
0.1.20 draws PDFs and offers no way to add one, the next adds them. An app from
before 0.1.20 cannot show a PDF, but leaves it on the note and keeps its bytes on
the relay. It does leave the PDF out of a backup file, and does not copy it when
it moves an account to another server.

**Scanning, accepted 2026-12-24.** A phone can turn paper into such a PDF with
the scanner its system offers: VisionKit on iOS, Google's ML Kit document scanner
on Android. Neither hands the pages to a server. The PDF lies readable in a
folder of the app's own until it is sealed, and is then deleted; what a killed
process leaves there goes at the next start. Google's scanner is proprietary and
runs in Play services, so a phone without them is not offered it, and a build for
F-Droid has to leave it out, as it must the barcode reader the app already had.

<a id="adr-0028"></a>
## ADR 0028 — Who may write to a relay

**Accepted.** A relay access key is proven at the handshake, with a per-address
write budget as a second line. A relay open to strangers is a separate decision
and has not been taken. Self-hosted relays may use the same key gate.

<a id="adr-0029"></a>
## ADR 0029 — Compatibility across releases

**Accepted.** From the first release tag, stored formats stay readable or are
refused with an explicit protocol version. Migrations are tested against a
fixture set written by every earlier release. Once a set is released it is
never regenerated; a change gets a migration instead.

What a released app does to something new in a note is tested by running that
release's core beside this one (`tools/released-client`).

<a id="adr-0030"></a>
## ADR 0030 — A link lets its first person in, without the owner's phone

**Accepted.** The invite carries a pre-sealed grant. The first person to open
the link can join while the owner's device is offline, and the relay never
needs to ask the owner to approve.

<a id="adr-0031"></a>
## ADR 0031 — Sync is a server and the account that belongs to it

**Accepted, amends ADR 0008 and ADR 0013.** A profile has a sync server if and
only if it has an account. A local-only profile has neither and is not backed
up. "Backup" means the encrypted replica on the relay plus the recovery phrase
that makes it readable; the relay operator cannot restore it.

<a id="adr-0032"></a>
## ADR 0032 — A name that follows the person

**Accepted.** Each member signs their own display name into the note. A rename
reaches every note the person is on, in both directions, without letting one
member rewrite another's name.

<a id="adr-0034"></a>
## ADR 0034 — A guest leaves when their account is deleted

**Accepted.** Before deleting an account, the guest signs a "left" record into
every note they joined. The owner sees the record, removes the member and
rotates the note key on the next sync, so the deleted account does not linger
in other people's People lists.

<a id="adr-0036"></a>
## ADR 0036 — An item's text merges like a body

**Accepted.** A checklist item's text is the CRDT's own text type, as a note
body already was, so two people typing into one item at the same moment both
keep their words; a true collision shows them side by side rather than losing
one. Closing a note no longer deletes a blank item it made: the item is marked
dropped and hidden only while blank, so text a peer typed into it meanwhile
brings it back. A note that was just joined is not seeded with a blank item,
because its items are still arriving. Item text written by releases before
this is not read; those releases' documents keep everything else.

<a id="adr-0037"></a>
## ADR 0037 — A heading is a flag on an item, not a container

**Accepted.** A checklist section is a heading item (`heading: true`) that owns
the rows after it until the next heading. There is no second ordered list and no
parent/child link, so which rows a section holds is read off their positions:
moves, merges and deletions need no new rule, and two people editing at once can
never produce half a section. An older build reads a heading as an ordinary item
with the same text, so nothing is lost in either direction. A heading has no
checkbox; a tick that a build which does not know the flag puts on it merges as
an ordinary field and does not undo the heading. Removing a heading never removes
its items — they join the section above. Folding a section is local to the
device, kept in the note's sealed metadata rather than in the account document,
because folding an aisle on one phone should not fold it on a partner's.

Share and paste use the same two line forms on the way out and in — `# Heading`
and `- [x] item` — so a list shared out with its sections comes back with them.
Converting a checklist to text also writes heading and task markers, preserving
sections and checked state when either collaborator switches it back. This uses
the existing text body and parser, with no new stored fields or wire format.

<a id="adr-0038"></a>
## ADR 0038 — Per-device relay access tokens

**Accepted, amends ADR 0014, ADR 0021 and ADR 0028.** A relay can accept one
random access token per device in addition to shared access keys. A token binds
to the device key on first use and can be revoked, made read-only or unbound
through a private admin API. External services manage any customer-to-token
mapping; the relay has no billing logic. Self-hosters can manage tokens with
the relay CLI. See the [relay guide](relay.md#device-access-tokens).

<a id="adr-0039"></a>
## ADR 0039 — Hosted-service policy stays outside the relay

Hosted-service commercial policy is outside the scope of this technical index.
The relay stores no subscription or trial state; external services control
access through the device-token API described in ADR 0038. This anchor is
retained for existing references.

<a id="adr-0040"></a>
## ADR 0040 — Moving to another relay

**Proposed; the move, the old relay telling other devices where the notes went, deleting the copy left there, and moving into a collection of the same account already on the new relay are implemented and offered in Sync & devices.** A move is driven by the
devices, not by the relays, because the case it exists for is a relay that is
gone. Before a device connects to the new relay it reseeds: the account
document and every note it syncs go into its own log as one fresh envelope
each, its sync cursors are rewound so the outbox holds them again, every
access package is marked as not on the relay so it is sent again whoever made
it, and a purge the old relay made is forgotten. The sync engine then uploads
all of it as it uploads any offline edit. Each device moves on its own, in any
order; the CRDT merges what several devices send, and a deletion one of them
made on the new relay holds against a device that still had the note. Shared
notes keep their ID, key and members, so whoever moves to the same relay stays
shared with the others. A note too large for one envelope is reported, not
lost. Running a reseed twice is harmless, which is what makes an interrupted
move resumable. Attachments go up from whichever device holds their bytes, and
a device that asks for bytes nobody has brought yet waits for them rather than
failing.

A device that can still reach the old relay first writes where it is going
into the account document there: the new relay's address, never its key. The
devices still on the old relay then say the notes moved, and offer the same
move with that address filled in. A relay that is gone or does not answer is
no obstacle; the person then moves each device as before.

The copy on the old relay can be deleted after a move, never automatically,
and only from a device that was caught up with the old relay when it left,
since nothing else can tell what only that relay held. It goes only once the
new relay has acknowledged everything of that device's, and only for the notes
this person owns and shares with nobody, and then the account document: a
shared note stays for the members who still read it there, and a note too
large to send whole stays as well. Attachments the new relay lacks are copied
across through the device first. Nothing local is touched. A device still on
the old relay keeps its notes and is told the account was deleted or moved, in
words that do not send it to the step that would delete them here; it can
move later. The old relay keeps a tombstone for every topic it purged, so these
notes cannot be moved back to it.

A device that already has a collection of the same account on the new relay
moves into it rather than beside it: the moving collection uploads to the new
relay as a device of its own, and the device switches to the collection there
only once the new relay has acknowledged everything and every attachment. Two
accounts are never put together; another account's collection there refuses
the move. The collection left behind stays as it was until the
person removes it. A device whose old relay is gone and told it nothing can
follow another of its devices by scanning that device's pairing QR code: the
code names the new relay, and a device that already has the account moves
there instead of adopting it.

Before the move is confirmed, the device asks the old relay whether it
answers, catching up with it if it does, and says which of three it found: it
answers, it answers but is read-only, or it does not answer. It then counts
what goes, read without writing anything: the notes, how many of them are
shared, the notes it cannot open, and the photos and recordings the notes name
that it does not hold, with their size. While the old relay answers, those can
be downloaded first, with progress and a way to stop, so that the move takes
them along. A relay that does not answer leaves them for another device to
bring. Neither step is needed for the move itself.

<a id="adr-0041"></a>
## ADR 0041 — A backup file, and a readable export

**Proposed; both exports are implemented. The backup file is saved and restored from the menu, and offered before a move to another relay; restoring into a new device goes through setting up sync with the twelve words first.** Two exports, for two jobs.
The readable export writes every note, including the archive and the trash,
as a Markdown file in one zip: checklists in the interchange format, labels,
colour, pin state and reminders in front matter, and the attachments that are
on the device beside each note. It is not encrypted, it cannot be read back as
notes, and it is built only from what the app already shows, so it does not
share code with sync. The backup file holds the same encrypted
envelopes a relay would hold, sealed again under a key derived from the
account root. It is restorable with the twelve words into the same account or
into a new collection during sync setup.

A backup holds the account document's log, which is always the whole
document, and for every note the log as it stands and the whole document as
one envelope, sealed under a counter the device then never uses again; and
the attachment variants the device holds, sealed as a relay holds them. The
stream is framed like an attachment, with each frame bound to its index and to
whether it is the last, and it must end in a record that counts what came
before. A restore reads the whole file once before it applies anything, so a
damaged file changes nothing, and then applies every envelope the way an
arrival from a relay is applied: it adds, and cannot undo a deletion made
after the backup. What it brought is put into the device's own log whole, so
the next connection publishes it. The notes come first in the file and the
attachments after them, so that a device writes and reads them a chunk at a
time, straight from its media store into the file the person chose and back,
without holding the file in memory or keeping the notes locked while it copies.
A file that could not be finished is removed. The browser, and saving on iOS,
have no file to write into and still go by way of memory.

A note someone else shared with this person comes back with its key: the
access package in the file grants it to this person's box key, and the restore
takes the key up itself rather than waiting for a relay to settle the note, so
the note opens with the old relay gone and the device is a member on whichever
relay the owner moved to.

A backup file is a stored format like any other (ADR 0029): from the next
release on, each compatibility set holds the owner's backup, and every later
build restores it with the set's phrase and compares it with what the set
expects.

<a id="adr-0042"></a>
## ADR 0042 — Tables hang off the body, and their cells off the root

**Proposed.** A
table stands where a `U+FFFC` character stands in the note's body, on a line of
its own and marked with the table's ID. The table is a map under `t:<id>`
holding its rows and columns, each with a fractional order key like a checklist
item. Every cell is a text of its own under `x:<table>:<row>:<column>`. All of it
is new keys, so there is no migration, and older builds skip and keep it.

The anchor is a character and not an embedded object because older builds work
out where to edit from the body as a string: they do not see an embed, and every
edit after one would land a place early. They show the bare character instead.
If one of them deletes or rewrites it, the table is drawn at the end of the note
rather than lost. Cells are at the root because nobody creates the cell where
one person's new row crosses another's new column; two people who start typing
there both keep their words.

Deleting a row or column wins over somebody typing in it or moving it, as for
an item. A table with no rows or no columns left is not drawn. Switching a note
to a checklist keeps its tables, under the items. A table is given at most 100
rows and 20 columns; a merge can go over that and is still shown.

The anchor never leaves the app. A copy, a share and the readable export have
each table as a Markdown table with its first row as the header, and a card and
a search see each row as one line of its cells. The core writes both and reads
Markdown and tab-separated tables back, in one module
(`core/src/interchange.rs`), so the two directions cannot disagree.

On the screen there is a text field for each stretch of text between two tables,
and still one body: every field sends its change as a change to the whole text
(`app/lib/ui/note_body.dart`). A selection therefore ends at a table.
A table's cells are drawn as text, and only the one being edited is a field
(`app/lib/ui/note_table.dart`).

Turning a table into text and text into a table are one edit each: the anchor
and the Markdown trade places in the same transaction that removes or makes the
table, so nobody sees both or neither. The text is found again when the person
agrees, because it may have moved since it was pasted; if it has been changed,
it stays text.

<a id="adr-0043"></a>
## ADR 0043 — Suggestions complete the row being typed in

**Accepted.** A checklist offers back the lines a person adds over and over,
and an offer is only ever a way to finish the row that has the keyboard.
Accepting one puts its words in that row and then does what Enter does, so the
row saves it as typing and the next row opens under it. Nothing else writes the
item.

**What is offered.** The lines this device remembers for this note, and the
lines crossed off on it, whoever wrote those: a list reused by ticking has to
offer "Milk" again. A line that is still open is not offered. Ranking stays the
count, halved every 60 days, and being crossed off adds one. On a blank row a
line needs to have been added twice or be crossed off; once there are letters,
any line that starts with them will do. At most five are offered.

**What is remembered.** A use is a line this person added, when they leave the
row. Ticking is not a second use: it would count the same line twice, and count
mis-taps and other people's lines. Correcting a line moves its use to the new
words, so a typo that was fixed is forgotten. The history stays per note, on the
device and in its present format. Lines from other notes are not offered.

**Where it appears.** Only for a row that was blank when it took the keyboard or
has been emptied since, with the caret at the end; never for a heading or a
crossed-off row. On Android and iOS, in the browser too, suggestions take the
place of the note's toolbar, which is already above the keyboard and just as
high. On desktop they are a menu laid over the rows under the one being typed
in, or over those above it at the foot of the window. Neither is a row of the list or changes its height, so the list never moves.

**Keys and screen readers.** The desktop menu opens on typing, or with Down on a
blank row. Nothing in it is chosen until Down is pressed, so Enter still makes a
new row; Escape closes it. The keyboard focus stays in the row throughout. The
menu says how many suggestions there are when it opens and reads each one as it
is reached. On a phone they are ordinary buttons and are not announced.
