/// Every note this device holds, and what the UI may do with the set of them.
///
/// The split between this and [NoteCore] is the one the Rust side makes: a
/// library is the device — the list, the relay, the connections — and a core is
/// one note open on one screen. It is the same reason the screens are two: a
/// grid of notes and a checklist want different things and share a document
/// store.
///
/// Like [NoteCore] this is deliberately narrow and one-directional. The list
/// arrives on [watchNotes]; nothing here hands the UI a list it is expected to
/// keep and mutate.
library;

import 'package:flutter/foundation.dart';

import 'invites.dart';
import 'note_core.dart';
import 'note_view.dart';
import 'sync_status.dart';

export 'invites.dart';
export 'note_view.dart' show NoteColour, NoteKind;

/// [NoteLibrary.watchReminders] for both implementations: a note edit only
/// reaches the scheduler when it actually changed a reminder, or moved its note
/// into or out of the trash.
Stream<List<Reminder>> watchReminderChanges(NoteLibrary library) {
  List<(Reminder, bool)> snapshot() {
    final trashed = {for (final note in library.notes) note.id: note.trashed};
    return [
      for (final reminder in library.reminders)
        (reminder, trashed[reminder.noteId] ?? false),
    ];
  }

  return library
      .watchNotes()
      .map((_) => snapshot())
      .distinct(
        (a, b) =>
            a.length == b.length &&
            Iterable.generate(
              a.length,
            ).every((i) => a[i].$1 == b[i].$1 && a[i].$2 == b[i].$2),
      )
      .map((snapshot) => [for (final entry in snapshot) entry.$1]);
}

/// Whether the note list is a masonry grid or one column. A view setting, and so
/// a personal one: it lives in the account document beside the colours.
enum NoteLayout { grid, list }

/// How a personal reminder repeats. The selected date and time stay in the
/// reminder's timezone, so a daily 09:00 reminder remains 09:00 across a DST
/// change rather than drifting by an hour.
enum ReminderRepeat { never, daily, weekly, monthly, yearly }

/// One encrypted account-document reminder, as the Flutter app consumes it.
///
/// Reminders are intentionally separate from [NoteSummary]: a card stays cheap
/// to draw, while a device-level scheduler receives every reminder at once.
@immutable
class Reminder {
  const Reminder({
    required this.id,
    required this.noteId,
    required this.fireAt,
    required this.repeat,
    required this.timezone,
  });

  final String id;
  final String noteId;
  final DateTime fireAt;
  final ReminderRepeat repeat;
  final String timezone;

  @override
  bool operator ==(Object other) =>
      other is Reminder &&
      other.id == id &&
      other.noteId == noteId &&
      other.fireAt == fireAt &&
      other.repeat == repeat &&
      other.timezone == timezone;

  @override
  int get hashCode => Object.hash(id, noteId, fireAt, repeat, timezone);
}

/// The longest a label may be.
///
/// The same number the core cuts a name at (`MAX_TAG_LEN` in
/// `core/src/crdt/account.rs`), written twice because a field's `maxLength` has
/// to be a constant here. Being wrong costs a label that is quietly shortened,
/// not a label that is refused, and `a_label_is_cut_at_the_length_the_field_stops_at`
/// in the bridge test holds the two numbers together.
const maxLabelLength = 48;

/// One label on a note: what it is, and what to call it.
///
/// Two fields and not one because the name is the part that can change. A screen
/// draws the `name` and acts on the `id`, so a rename arriving between the two
/// is a redraw rather than a label that cannot be taken off any more.
@immutable
class Label {
  const Label({required this.id, required this.name});

  final String id;
  final String name;

  @override
  bool operator ==(Object other) =>
      other is Label && other.id == id && other.name == name;

  @override
  int get hashCode => Object.hash(id, name);

  @override
  String toString() => 'Label("$name")';
}

/// One label, and how many notes carry it.
///
/// The count is what the filter menu shows beside the name. It can be **zero**:
/// a label exists in its own right rather than only through the notes carrying
/// it, so taking a label off its last note leaves the label. Throwing it away is
/// a separate gesture ([`NoteLibrary.forgetTag`]).
@immutable
class Tag {
  const Tag({required this.id, required this.name, required this.notes});

  final String id;
  final String name;
  final int notes;

  @override
  bool operator ==(Object other) =>
      other is Tag &&
      other.id == id &&
      other.name == name &&
      other.notes == notes;

  @override
  int get hashCode => Object.hash(id, name, notes);

  @override
  String toString() => 'Tag("$name", $notes)';
}

/// One note as the grid draws it: enough for a card, without opening the note.
@immutable
class NoteSummary {
  const NoteSummary({
    required this.id,
    required this.title,
    required this.items,
    required this.checked,
    this.kind = NoteKind.checklist,
    this.preview = const [],
    this.images = 0,
    this.audio = 0,
    this.documents = 0,
    this.cover,
    this.coverWidth,
    this.coverHeight,
    this.colour,
    this.pinned = false,
    this.archived = false,
    this.trashed = false,
    this.tags = const [],
    this.collaborators = const [],
  });

  final String id;
  final List<Collaborator> collaborators;
  final NoteKind kind;
  final String title;

  /// Every item on the list, checked or not.
  final int items;
  final int checked;

  /// The first few lines of the body, then the first few items still to do,
  /// so a card can show what the note is about. Crossed-off items are left
  /// out. Most shopping lists never get a title.
  final List<String> preview;

  /// Live pictures and sound files on the note.
  final int images;
  final int audio;
  final int documents;

  /// The attachment a card shows above the title, and its thumbnail's size.
  /// Its bytes are [NoteLibrary.readCover].
  final String? cover;
  final int? coverWidth;
  final int? coverHeight;

  /// What this person has done with the note. Personal: it comes from the
  /// account document and is not on the note, so it is not shared with whoever
  /// else is on the list.
  final NoteColour? colour;
  final bool pinned;
  final bool archived;
  final bool trashed;

  /// The labels on this note, sorted, each once.
  final List<Label> tags;

  /// The IDs of those labels, which is what every question about membership is
  /// asked in. The names are for drawing.
  Set<String> get tagIds => {for (final tag in tags) tag.id};

  /// Whether this note belongs in the grid rather than in the archive or the
  /// trash. The trash wins: a note that was archived and then thrown away is in
  /// one place, not two.
  bool get inGrid => !archived && !trashed;

  @override
  bool operator ==(Object other) =>
      other is NoteSummary &&
      other.id == id &&
      other.kind == kind &&
      other.title == title &&
      other.items == items &&
      other.checked == checked &&
      other.images == images &&
      other.audio == audio &&
      other.documents == documents &&
      other.cover == cover &&
      other.coverWidth == coverWidth &&
      other.coverHeight == coverHeight &&
      other.colour == colour &&
      other.pinned == pinned &&
      other.archived == archived &&
      other.trashed == trashed &&
      listEquals(other.preview, preview) &&
      listEquals(other.collaborators, collaborators) &&
      listEquals(other.tags, tags);

  @override
  int get hashCode => Object.hash(
    id,
    kind,
    title,
    items,
    checked,
    images,
    audio,
    documents,
    Object.hash(cover, coverWidth, coverHeight),
    Object.hashAll(preview),
    colour,
    pinned,
    archived,
    trashed,
    Object.hashAll(tags),
    Object.hashAll(collaborators),
  );

  @override
  String toString() => 'NoteSummary($id, "$title", $checked/$items)';
}

/// One note a search found, and the line it was found on.
///
/// The line is here because a card shows four items and a shopping list has
/// twenty: a result with nothing on it to say why it matched reads as a bug
/// rather than as a match.
@immutable
/// What [NoteLibrary.prepareRelayMove] did, in counts of notes.
class RelayMoveReport {
  const RelayMoveReport({
    required this.notes,
    this.unreachable = 0,
    this.tooLarge = 0,
    this.heldBack = 0,
    this.caughtUp = false,
    this.merged = false,
  });

  /// Notes whose whole document goes to the new relay.
  final int notes;

  /// Notes this device has no key for. Another device of the account brings
  /// them.
  final int unreachable;

  /// Notes too large to send in one piece. What this device has of them in
  /// its log still goes.
  final int tooLarge;

  /// Notes whose changes wait until removing a person is finished.
  final int heldBack;

  /// Whether this device had everything the old relay held when it left.
  /// Only then is deleting the copy there offered
  /// ([NoteLibrary.clearOldRelay]).
  final bool caughtUp;

  /// Whether the notes went into a collection of the same account this device
  /// already had on the new relay, rather than taking the new relay along
  /// (ADR 0040 §9). The old collection is then still on this device, under
  /// its old server, until the person removes it.
  final bool merged;

  RelayMoveReport asMerged() => RelayMoveReport(
    notes: notes,
    unreachable: unreachable,
    tooLarge: tooLarge,
    heldBack: heldBack,
    caughtUp: caughtUp,
    merged: true,
  );
}

/// What a move to another relay would take, counted before anything changes
/// ([NoteLibrary.movePreview], ADR 0040 §7).
@immutable
class RelayMovePreview {
  const RelayMovePreview({
    required this.notes,
    this.shared = 0,
    this.unreachable = 0,
    this.missingAttachments = 0,
    this.missingBytes = 0,
  });

  /// Notes whose whole document would go.
  final int notes;

  /// Of those, the ones someone else is in.
  final int shared;

  /// Notes this device has no key for. Another device brings them.
  final int unreachable;

  /// Photo and recording variants (an original or a thumbnail) the notes
  /// name and this device does not hold. They do not move unless fetched
  /// first ([NoteLibrary.fetchMissingAttachments]).
  final int missingAttachments;

  /// What those weigh, as they would be downloaded.
  final int missingBytes;

  @override
  bool operator ==(Object other) =>
      other is RelayMovePreview &&
      other.notes == notes &&
      other.shared == shared &&
      other.unreachable == unreachable &&
      other.missingAttachments == missingAttachments &&
      other.missingBytes == missingBytes;

  @override
  int get hashCode =>
      Object.hash(notes, shared, unreachable, missingAttachments, missingBytes);
}

/// What went into a backup file (ADR 0041).
class BackupSummary {
  const BackupSummary({
    required this.notes,
    this.media = 0,
    this.missingMedia = 0,
  });

  /// Notes in it.
  final int notes;

  /// Photos, recordings and their previews in it.
  final int media;

  /// Photos, recordings and previews this device does not have, and the file
  /// therefore lacks. The notes still name them.
  final int missingMedia;
}

/// A backup file held in memory, ready to be saved.
class BackupFile {
  const BackupFile({required this.bytes, required this.summary});

  final Uint8List bytes;
  final BackupSummary summary;
}

/// What restoring a backup file did (ADR 0041 §3).
class BackupRestored {
  const BackupRestored({
    required this.notes,
    this.unchanged = 0,
    this.deleted = 0,
    this.media = 0,
  });

  /// Notes the file brought something new to.
  final int notes;

  /// Notes in the file this device already had all of.
  final int unchanged;

  /// Notes in the file deleted here since, which stay deleted.
  final int deleted;

  /// Photos, recordings and previews written.
  final int media;
}

/// What deleting the copy on the relay an account left did (ADR 0040 §6).
class OldRelayReport {
  const OldRelayReport({
    required this.deleted,
    required this.account,
    this.shared = 0,
    this.tooLarge = 0,
    this.copied = 0,
    this.waiting = 0,
  });

  /// Notes deleted from the old relay.
  final int deleted;

  /// Whether the account itself went from there too.
  final bool account;

  /// Notes kept there, because someone who has not moved still reads them.
  final int shared;

  /// Notes kept there, because the new relay could not be sent them whole.
  final int tooLarge;

  /// Attachment files the new relay lacked, copied across first.
  final int copied;

  /// Notes the new relay has not acknowledged yet. While there are any,
  /// nothing was deleted; ask again once sync has caught up.
  final int waiting;
}

class SearchHit {
  const SearchHit({required this.note, required this.matched});

  final NoteSummary note;

  /// The title, or the item, that the query matched.
  final String matched;

  @override
  bool operator ==(Object other) =>
      other is SearchHit && other.note == note && other.matched == matched;

  @override
  int get hashCode => Object.hash(note, matched);

  @override
  String toString() => 'SearchHit(${note.id}, "$matched")';
}

/// Whether this device is keeping what it is shown, and what went wrong if it
/// is not.
///
/// Its own interface, and a small one, so that it can be handed to a screen
/// that has no business with the rest of a library: a checklist is one note and
/// must not be given the device's other notes, its relay or its trash — but it
/// is where a person is typing, so it is exactly where "this is not being kept"
/// has to appear.
///
/// The question is a real one on one platform only. A device with a disk writes
/// and fsyncs before the edit returns ([ADR 0005](../../../docs/decisions.md#adr-0005)), so there is nothing to report
/// and [storageError] is null for ever. A browser's writes are handed out in
/// batches for Dart to apply ([ADR 0011](../../../docs/decisions.md#adr-0011)), the core hands each batch
/// over exactly once and keeps no copy, and so a batch the browser refuses —
/// out of quota, or a database cleared under the tab — is an edit that is gone.
/// A tab the browser gave no database at all has nowhere to hand a write: it
/// reports that from the start, because nothing typed there is kept either.
abstract interface class StorageHealth {
  /// What this device could not keep, in the browser's own words, or null while
  /// everything has been kept.
  ///
  /// It latches: once a write has failed it stays failed, because nothing can
  /// undo it. The edit is not in the queue — it was handed over and dropped —
  /// so there is no retry to offer and no later success that would make the
  /// first one true again. A tab with no store says so from its first edit, and
  /// for the same reason: nothing typed there is being kept, and that will not
  /// change while it is open. Telling someone their notes are safe after
  /// telling them they were not is worse than not telling them at all.
  String? get storageError;

  /// [storageError] now, and every version of it after that. Emits immediately.
  Stream<String?> watchStorageError();
}

abstract class NoteLibrary implements StorageHealth, Invites {
  /// The notes right now, newest first, for the first frame.
  List<NoteSummary> get notes;

  /// The list now, and every version of it after that. Emits immediately.
  Stream<List<NoteSummary>> watchNotes();

  /// Every personal reminder now, and whenever the account document changes.
  /// The account document's existing note-list stream is the invalidation path
  /// for a remote reminder too, so there is no local scheduler state that can
  /// drift from encrypted reminder truth.
  List<Reminder> get reminders;

  /// [watchNotes] mapped, and not an `async*` loop over it: an `async*`
  /// generator waiting in `await for` does not see a cancel until the next
  /// note event, so cancelling it on a quiet library never completed, and
  /// switching relay hung in the reminder scheduler's `dispose`.
  ///
  /// Only a change to the reminders themselves gets through. Every note edit
  /// reaches [watchNotes], and rescheduling every alarm on every keystroke is
  /// battery spent on nothing.
  Stream<List<Reminder>> watchReminders() => watchReminderChanges(this);

  /// Make one reminder for [noteId] and return its stable account-document ID.
  Future<String> createReminder({
    required String noteId,
    required DateTime fireAt,
    required ReminderRepeat repeat,
    required String timezone,
  });

  /// Amend a reminder without affecting other reminders on the same note.
  Future<void> setReminder(Reminder reminder);

  /// Delete one reminder.
  Future<void> forgetReminder(String reminderId);

  /// Make a new, empty note of [kind] and return its ID.
  Future<String> createNote({NoteKind kind = NoteKind.checklist});

  /// Hold the note list back while a batch of edits lands, then publish it
  /// once. Paired calls may nest.
  Future<void> beginBatch();

  Future<void> endBatch();

  /// Whether this device can join someone else's list.
  ///
  /// True wherever a relay can be reached, which since the browser transport
  /// landed is everywhere except a tab that has to keep its notes in memory —
  /// there a joined list could be received but not kept, and the tab would lose
  /// it on the next reload. The button is not offered rather than offered and
  /// disappointing.
  bool get canJoin;

  /// Every note whose text contains all of the query's words.
  ///
  /// Local, and local in the strong sense: it reads a sealed index this device
  /// keeps, so it works with no network and asks no relay anything. It searches
  /// the whole device, archive and trash included, with each hit carrying the
  /// note's placement — which of them to show is the screen's question, as it is
  /// for the list.
  Future<List<SearchHit>> search(String query);

  /// A handle to one note, for a screen that is about to show it.
  ///
  /// The caller disposes what it gets back. Two handles to one note are two
  /// views of one document, not two documents.
  ///
  /// A `Future` because opening a note can refresh what the list's watchers
  /// see, and in a browser that has to happen on a Web Worker rather than on
  /// the page's main thread (ADR 0002).
  Future<NoteCore> openNote(String noteId);

  /// Colour a note, or take its colour away.
  ///
  /// Shared, unlike everything beside it: the colour goes into the note's own
  /// document, so everyone on the note sees the same shade. Pins, the archive,
  /// the trash and labels stay personal.
  Future<void> setColour(String noteId, NoteColour? colour);

  /// Hold a note at the top of the grid, or stop.
  Future<void> setPinned(String noteId, bool pinned);

  /// Move a note so that it takes [targetId]'s place in the grid's order.
  ///
  /// What a drag reports, and it names a note rather than a position on purpose:
  /// the screen a drop landed on is filtered to a shelf or a label, and the
  /// order underneath is over every note this device has, so an index counted
  /// off the cards would mean something else by the time it arrived.
  ///
  /// Which side of the target it lands on follows the drag: a note dragged
  /// downwards onto a card ends up after it and one dragged upwards ends up
  /// before it, so the card you dropped on moves out of the way in the
  /// direction you came from. A note dropped on itself changes nothing.
  Future<void> moveNoteTo(String noteId, String targetId);

  /// Every label in use on this device, with how many notes carry each, in the
  /// order a menu wants them.
  ///
  /// Read straight through rather than watched: the note list already carries
  /// every note's labels, so anything drawing this is rebuilding on
  /// [watchNotes] anyway.
  List<Tag> get tags;

  /// Put a label on a note, and return the label it went on under.
  ///
  /// Null for something that is not a name — whitespace, or nothing. What comes
  /// back may not be a new label: a name differing only in case from one this
  /// device already has *is* that label, so the UI must draw what it is told
  /// rather than what was typed.
  Future<String?> addTag(String noteId, String name);

  /// Make a label that no note carries yet, and return it. An existing label
  /// with this name comes back rather than a second one being made.
  Future<String> makeTag(String name);

  /// Take a label off a note. Not an error if it was never on it.
  ///
  /// The label itself stays, with one fewer note on it. [forgetTag] is the one
  /// that throws a label away, and it is a separate gesture on purpose: a label
  /// that vanished because somebody tidied up the one note carrying it is a
  /// thing to have to explain.
  Future<void> removeTag(String noteId, String labelId);

  /// Rename a label. Every note carrying it keeps it.
  ///
  /// Returns the label that survived, which is **not** always the one passed in:
  /// renaming onto a name another label already has merges the two, and the
  /// survivor is the one that already had the name. Null for a name that is not
  /// a name, or a label this device does not have.
  Future<String?> renameTag(String labelId, String name);

  /// Throw a label away: off every note that has it, and gone from the menu.
  /// The notes themselves are untouched.
  Future<void> forgetTag(String labelId);

  /// Put a note out of the way, or bring it back.
  Future<void> setArchived(String noteId, bool archived);

  /// Throw a note away, or take it back out of the trash.
  ///
  /// Reversible, and nothing is destroyed: the note is still on the device and
  /// still syncing, and what has changed is that this person does not see it.
  /// [forgetNote] is the irreversible one.
  Future<void> setTrashed(String noteId, bool trashed);

  /// Delete a note for good: its content, its key and this person's placement of
  /// it all go, and there is no undo.
  ///
  /// It removes **this device's copy**. A note that has been shared is also on
  /// the relay and on every guest's device, under a key they hold, and nothing
  /// here reaches either of those — so the screen must not promise that it does.
  Future<void> forgetNote(String noteId);

  /// Delete every note in the trash for good. Returns how many there were.
  ///
  /// The trash is read when this is called, so it cannot match a count anyone
  /// saw: the UI deletes the set a confirmation named with [forgetNotes].
  Future<int> emptyTrash();

  // A selection of notes. Each of these is one change however many notes it
  // names — one envelope in the account document, one redraw of the grid — so
  // a peer never sees half a selection archived. They follow the rules of the
  // one-note calls above: archiving or trashing unpins, a label's name is
  // normalised, and taking off a label a note does not have is not an error.

  Future<void> setColourMany(List<String> noteIds, NoteColour? colour);

  Future<void> setPinnedMany(List<String> noteIds, bool pinned);

  Future<void> setArchivedMany(List<String> noteIds, bool archived);

  Future<void> setTrashedMany(List<String> noteIds, bool trashed);

  /// Put a label on every note named, and return the label it went on under;
  /// null for a name that is not a name.
  Future<String?> addTagMany(List<String> noteIds, String name);

  Future<void> removeTagMany(List<String> noteIds, String labelId);

  /// Delete every note named for good, as [forgetNote] does each. Returns how
  /// many. Each keeps its own deletion record, so unlike the rest this is not
  /// one change.
  Future<int> forgetNotes(List<String> noteIds);

  /// How this person last left the note list.
  NoteLayout get layout;

  Future<void> setLayout(NoteLayout layout);

  /// Whether a checklist shows its ticked items or folds them under their
  /// header. One setting for the person, kept in the account document, so a
  /// list unfolded on the phone is unfolded on the tablet too.
  bool get tickedShown;

  Future<void> setTickedShown(bool shown);

  /// Whether this device offers back the lines a person adds over and over.
  ///
  /// On unless it has been turned off. The setting is this person's and travels
  /// to their own devices; the history it governs never leaves the device that
  /// wrote it.
  bool get suggestionsEnabled;

  Future<void> setSuggestionsEnabled(bool enabled);

  /// Forget what this person has added on every note, and say how many lists
  /// there was something to forget for.
  ///
  /// What the settings sheet's "forget what I have added" is made of. Turning
  /// suggestions off stops new learning and hides what is known; this deletes
  /// it, which is the answer for somebody who wants both.
  Future<int> forgetSuggestions();

  // The account — twelve words and a name — is declared on [Accounts], which
  // [Invites] implements: sharing is where a device first needs one.

  /// Start syncing every note with the relay at [url], and every note made or
  /// joined after this.
  ///
  /// Returns when the attempt has *started*, not when it has succeeded: there
  /// may be no network, and nothing above this is allowed to wait for one.
  /// [watchSync] is where it says how it went.
  ///
  /// [access] is the relay's access key, for a relay that lets in only the
  /// people its operator gave the key to ([ADR 0028](../../../docs/decisions.md#adr-0028)). Connecting
  /// again with another key is how a changed key takes effect.
  Future<void> connect(String url, {String? access});

  /// Check that the relay at [url] can be reached and will accept this device
  /// with [access], without connecting this library to it or needing a note.
  ///
  /// What first-run setup uses to verify an address before it commits to a
  /// profile: the engine opens no socket until it has a note, so a fresh
  /// device has no [syncStatus] to read. Throws with the relay's or the
  /// network's words when it cannot connect.
  Future<void> verifyRelay(String url, {String? access});

  /// Stop syncing. Edits still work and still queue.
  Future<void> disconnect();

  /// Get ready to move to another relay (ADR 0040): stop syncing, wait for
  /// sync to have stopped, and put everything this device holds back in the
  /// outbox, as if no relay had seen any of it. The next [connect], to the
  /// relay the profile now names, uploads it. Needs no relay, and is harmless
  /// to repeat.
  Future<RelayMoveReport> prepareRelayMove();

  /// What [prepareRelayMove] would take, read without changing anything:
  /// the notes, the shared ones among them, and the attachments this device
  /// would have to fetch first to take them along (ADR 0040 §7).
  Future<RelayMovePreview> movePreview();

  /// Ask the relay for every attachment the notes name and this device does
  /// not hold, so that a move takes them along (ADR 0040 §1). Returns how
  /// many were asked for; [movePreview] says how many are still missing.
  /// Throws when not connected.
  Future<int> fetchMissingAttachments();

  /// The account this library belongs to, as its account document's ID, or
  /// null without one. Two libraries with the same one are the same person's.
  String? get accountId;

  /// How much the relay this library is on has not taken yet: documents with
  /// something of this device's own unacknowledged, and attachments still
  /// staged for upload. Zero once everything is there.
  Future<int> leftToUpload();

  /// Remove everything this library holds from this device, and nothing
  /// anywhere else. Refused while it is on a relay. Close it afterwards.
  Future<void> wipeLocal();

  /// The relay this account moved to, as the device that moved wrote it into
  /// the account (ADR 0040 §5), or null. An address only, never a key. A
  /// device on another relay is being told where its notes went.
  String? get relayMovedTo;

  /// Tell the devices still on this relay that the account is moving to
  /// [url], and wait for the relay to have it. Throws when this device is not
  /// connected or the relay does not answer; the move can go ahead either
  /// way.
  Future<void> markRelayMoved(String url);

  /// Delete the copy of this account on [url], the relay it moved away from,
  /// with [access] as that relay's key (ADR 0040 §6). Only the notes this
  /// person shares with nobody, and the account; attachments the new relay
  /// lacks are copied there first. Deletes nothing while the relay these
  /// notes are on now does not hold everything, and says how much it still
  /// lacks in [OldRelayReport.waiting]. Nothing on this device changes, and
  /// it is safe to try again.
  Future<OldRelayReport> clearOldRelay(String url, {String? access});

  /// This collection as a backup file (ADR 0041): sealed under the
  /// account, so only its twelve words open it, with the attachments this
  /// device holds. Throws without an account.
  ///
  /// All of it is in memory. Where there is a file to write into,
  /// [writeBackupToFile] and [writeBackupToDescriptor] are not.
  Future<BackupFile> writeBackup();

  /// [writeBackup] straight into the file at [path], replacing what is there.
  /// If it throws partway, the unfinished file is gone. Not in a browser.
  Future<BackupSummary> writeBackupToFile(String path);

  /// [writeBackupToFile] into an open file, by its descriptor, which it takes
  /// over and closes. If it throws, the unfinished file is the caller's to
  /// remove. Only where files have descriptors.
  Future<BackupSummary> writeBackupToDescriptor(int fd);

  /// Restore a backup file of this account into this collection (ADR 0041
  /// §3). Adds and never removes; a note deleted since stays deleted. Stops
  /// syncing first and leaves it stopped: connect again afterwards, and the
  /// connection publishes what the file brought. Throws, having changed
  /// nothing, for another account's file or a damaged one.
  Future<BackupRestored> restoreBackup(Uint8List bytes);

  /// [restoreBackup] from the file at [path], read as it goes rather than held
  /// in memory. Not in a browser.
  Future<BackupRestored> restoreBackupFile(String path);

  /// Coordinate network work with app visibility. Hiding flushes local writes
  /// immediately and gives in-flight sync a short grace period to drain.
  Future<void> setForeground(bool foreground);

  /// Flush pending edits and wait for the current sync snapshot to be caught up.
  Future<void> syncNow();

  /// Send every edit that is waiting for the typing to pause, now.
  ///
  /// Typing reaches the relay a burst at a time rather than a keystroke at a
  /// time ([ADR 0016](../../../docs/decisions.md#adr-0016)), so there is
  /// always up to a second of it waiting. Nothing waiting is at risk — it is
  /// stored, and the next connection sends it — but the app calls this when it
  /// is about to be hidden, so that a line typed before the phone went into a
  /// pocket is on the other phone too.
  void sendHeldEdits();

  /// Wait until everything written so far is kept on this device.
  ///
  /// On a device with a disk that is already true when a write returns, and
  /// this returns at once. In a browser it waits for IndexedDB to take the
  /// queued writes. A refusal does not throw: it is reported by
  /// [storageError], which is what a caller checks after awaiting this.
  /// Nothing here waits for the relay.
  Future<void> flush();

  /// Where this device stands with the relay, over all its notes.
  SyncStatus get syncStatus;

  Stream<SyncStatus> watchSync();

  /// When this device last reached a fully synced state: connected, with
  /// nothing of its own still waiting.
  ///
  /// A wall clock, and so the app's question rather than the core's. The core
  /// measures time with an ordinal because it compiles for a browser, where a
  /// clock is not something it can rely on; "when was this" belongs to whoever
  /// has a `DateTime`. It is remembered for the session and not persisted: a
  /// fresh launch has not synced yet, and null says so rather than claiming an
  /// old time this device cannot currently stand behind.
  DateTime? get lastSyncedAt;

  /// [lastSyncedAt] now, and every later value. Emits immediately.
  Stream<DateTime?> watchLastSyncedAt();

  /// Every attachment transfer that has not finished, now and at every
  /// change: uploads of this device's imports, and downloads a screen asked
  /// for by reading an attachment that was not here.
  Stream<List<AttachmentTransfer>> watchTransfers();

  /// Try every failed attachment transfer again now.
  void retryTransfers();

  /// A note's cover thumbnail ([NoteSummary.cover]), or null while it is not
  /// on this device: it is then asked for, and [watchTransfers] moves when it
  /// arrives.
  Future<Uint8List?> readCover(String noteId);

  Future<void> dispose();
}
