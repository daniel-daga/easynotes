/// What the UI is allowed to do to a note.
///
/// Deliberately narrow, and deliberately one-directional: every method sends an
/// *edit* and returns nothing useful. The new state arrives on [watch]. A widget
/// that tries to keep its own copy of the list will find it has nothing to keep.
///
/// Two implementations exist: one over the Rust core through
/// flutter_rust_bridge, and [FakeNoteCore] for widget tests. The screen cannot
/// tell them apart, which is why the tests are fast and the screen is testable
/// without a native build.
///
/// One note. The set of them, and the relay they all sync with, is
/// [NoteLibrary].
library;

import 'dart:typed_data';

import 'note_view.dart';
import 'sync_status.dart';

/// A text write's refusal when the item it names is no longer in the note.
///
/// The UI can meet this without anything being wrong: a write may still be on
/// its way when the row it was typed in is removed, as holding backspace past
/// empty does. A caller that can tell it raced a removal treats this as "the
/// row is already gone" and drops the write.
class UnknownItemException implements Exception {
  const UnknownItemException(this.itemId);

  final String itemId;

  @override
  String toString() => 'unknown item $itemId';
}

/// An edit's refusal when the table, row or column it names is no longer in the
/// note, as [UnknownItemException] is for an item.
class UnknownTableException implements Exception {
  const UnknownTableException();
}

/// A table that a note does not take. [message] is for the person.
class TableRefusedException implements Exception {
  const TableRefusedException(this.message);

  final String message;

  @override
  String toString() => message;
}

abstract class NoteCore {
  /// The current view, then every subsequent one. Emits immediately on listen.
  Stream<NoteView> watch();

  /// The view right now, for the initial frame before the stream fires.
  NoteView get current;

  /// The note's body as text for somewhere outside the app, with its tables
  /// written out as Markdown. Whatever the kind: a checklist has no body to
  /// speak of but can have tables, which are drawn under its items.
  ///
  /// Not [NoteView.body], which holds a placeholder character where a table
  /// stands and must not leave the app
  /// ([ADR 0042](../../../docs/decisions.md#adr-0042)).
  Future<String> bodyText();

  /// Put a table into the body, on a line of its own at the character [at] (in
  /// Unicode scalar values, as [editBodySplice] counts), with a row for each of
  /// [cells], which are all as long. Its ID.
  Future<String> insertTable(int at, List<List<String>> cells);

  /// Whether [text] is a table written as text — in Markdown, or as copied from
  /// a spreadsheet — and nothing else, and one a note takes.
  Future<bool> isTable(String text);

  /// Make a table of [text], which is in the body around the character [near].
  /// Its ID, or null if the text is not there any more.
  Future<String?> textToTable(String text, int near);

  /// Write a table out in the body as Markdown, where it stands, and remove it.
  Future<void> tableToText(String tableId);

  Future<void> removeTable(String tableId);

  /// Add a blank row or column so that it lands at [index]. Its ID.
  ///
  /// This and what follows throw [UnknownTableException] for a table, row or
  /// column that somebody removed, and [TableRefusedException] for one too many.
  Future<String> insertTableLine(String tableId, TableAxis axis, int index);

  /// Move a row or column so that it lands at [toIndex] among the others.
  Future<void> moveTableLine(
    String tableId,
    TableAxis axis,
    String lineId,
    int toIndex,
  );

  /// Remove a row or column with what is in it. The last one takes the table
  /// with it.
  Future<void> removeTableLine(String tableId, TableAxis axis, String lineId);

  /// Change a cell's text as its field did, like [editItemText].
  Future<int> editCell(
    String tableId,
    String rowId,
    String columnId,
    String from,
    String to,
  );

  Future<void> setTitle(String title);

  /// Say that this person changed the body from [from] — what the screen was
  /// showing — to [to]. The core replays that change onto the body as it now
  /// stands, so a peer's edit that arrived after the screen last drew is kept
  /// rather than typed over. Only the change travels.
  ///
  /// Returns the [NoteView.rev] the edit landed at, so the field that made it
  /// can tell its own echo from somebody else's change.
  Future<int> editBody(String from, String to);

  /// Apply one splice made at [baseRev]. Null when that revision is no longer
  /// current; the caller then sends the whole edit through [editBody] so the
  /// core can rebase it onto what arrived meanwhile.
  Future<int?> editBodySplice(
    int at,
    int removed,
    String inserted,
    int baseRev,
  );

  /// Switch between text and checklist, carrying the content across: each line
  /// with something on it becomes an item, or each item becomes a line. Ticks
  /// do not survive the trip to text. Nothing happens if it is [kind] already.
  Future<void> setKind(NoteKind kind);

  /// Append an item. Returns its ID.
  Future<String> addItem(String text);

  /// A new item right after [afterId], placed in the same edit that adds it,
  /// so it is never drawn at the end of the list on its way there. Returns its
  /// ID.
  Future<String> insertItemAfter(String afterId, String text);

  /// Append a section heading: a row with no checkbox that owns the rows under
  /// it until the next one. Returns its ID.
  ///
  /// An older build draws it as an ordinary item with the same words, so
  /// nothing is lost in either direction.
  Future<String> addHeading(String text);

  /// Whether a row is a heading. Returns false when it already was one, which
  /// is how a heading is turned back into an item: the row keeps its ID, its
  /// text and its place, and the rows under it simply join the section above.
  Future<bool> setHeading(String itemId, bool heading);

  /// Set an item's text. Returns the [NoteView.rev] the edit landed at, so the
  /// field that made it can tell its own echo from somebody else's change.
  Future<int> setItemText(String itemId, String text);

  /// Set an item's text as the field's own edit: the text it was showing and
  /// the text it shows now. Replayed onto whatever the item says by the time it
  /// arrives, so typing in the same item as somebody else keeps both people's
  /// words. Returns the revision it landed at, like [setItemText].
  Future<int> editItemText(String itemId, String from, String to);

  /// Enter in the middle of an item: it keeps [head], as the field's own edit
  /// from [from] like [editItemText], and a new unchecked item with [tail] goes
  /// in right after it. Returns the new item's ID and the revision the split
  /// landed at.
  ///
  /// The new item is placed in the edit that adds it, and it goes out before
  /// the line is shortened, so a peer may see the tail twice for a moment but
  /// never loses it.
  Future<({String id, int rev})> splitItem(
    String itemId,
    String from,
    String head,
    String tail,
  );

  Future<void> setChecked(String itemId, bool checked);

  /// Move an item so it lands at [toIndex] in the current display order.
  Future<void> moveItem(String itemId, int toIndex);

  Future<void> removeItem(String itemId);

  /// Tidy away a blank item this screen made. The core hides it rather than
  /// deleting it, so text a peer typed into it meanwhile is kept and brings the
  /// row back.
  Future<void> dropIfBlank(String itemId);

  // -- what this person adds over and over ----------------------------------

  /// Remember one line this person committed into a row of this note.
  ///
  /// Called when a row settles rather than on every keystroke: the core cannot
  /// tell a finished line from a half-typed one. It is this device's own
  /// memory — no envelope, nothing for a collaborator or the relay to see —
  /// and it is per note, so one list's history is not a profile of a person.
  ///
  /// [replacing] is what the row said when it was last left. Its use moves to
  /// [text], so a corrected typo is not remembered beside the correction.
  Future<void> rememberItem(String text, {String? replacing});

  /// The lines to offer back for this note, best first, at most [limit].
  ///
  /// [prefix] is what has been typed so far: empty for a blank row, otherwise
  /// the half-typed line being completed. A blank row is offered only what was
  /// added more than once or is crossed off. Items still open are left out, and
  /// crossed-off ones are offered whoever wrote them. Empty when this person
  /// has turned suggestions off, which the library setting holds.
  Future<List<String>> suggestions(String prefix, {int limit = 5});

  /// Forget what this person has added to this note.
  Future<void> forgetHistory();

  /// The headings this device has folded away on this note.
  ///
  /// Folding is local: it is this device's reading of the list, not a fact
  /// about the note, so a partner's phone draws the section open.
  Future<Set<String>> collapsed();

  /// Fold or unfold one section, on this device only.
  Future<void> setCollapsed(String itemId, bool collapsed);

  // -- attachments ----------------------------------------------------------

  /// Attach a file handed over whole: a tab's picked file, or a photo in
  /// memory. [thumbnail] is a preview of at most 512 pixels a side that the
  /// app made; [durationMs] is a sound file's length, if the platform knows
  /// it. The file is saved on this device when this returns, and is one of
  /// [pendingAttachments] until it is in the note.
  Future<AttachmentView> importAttachment(
    String name,
    Uint8List bytes, {
    Uint8List? thumbnail,
    int? durationMs,
  });

  /// The same for a file on this device's disk, read a chunk at a time. Not
  /// on the web, which has no paths.
  Future<AttachmentView> importAttachmentFile(
    String path,
    String name, {
    Uint8List? thumbnail,
    int? durationMs,
  });

  /// Attach a PDF, with a picture of its first page and its page count.
  ///
  /// No screen calls this yet, and [importAttachment] refuses a PDF: the
  /// release that first draws them must not add any
  /// ([ADR 0027](../../../docs/decisions.md#adr-0027)).
  Future<AttachmentView> importDocument(
    String name,
    Uint8List bytes, {
    Uint8List? thumbnail,
    int? pages,
  });

  /// This device's imports into this note that are not in it yet.
  Future<List<AttachmentView>> pendingAttachments();

  /// An attachment's bytes — its thumbnail, or the whole file — or null while
  /// they are not on this device, in which case they are asked for and
  /// [NoteLibrary.watchTransfers] follows them.
  Future<Uint8List?> readAttachment(String id, {bool thumbnail = false});

  /// Remove an attachment for everyone on the note, or give up on an import
  /// that is not in it yet.
  Future<void> removeAttachment(String id);

  /// Move an attachment so it lands at [toIndex] among the note's.
  Future<void> moveAttachment(String id, int toIndex);

  Future<void> describeAttachment(String id, String description);

  /// The sync status of this note now, and every change to it.
  ///
  /// Connecting is not here: what to sync with is a decision for the device,
  /// not for one note, so it lives on [NoteLibrary]. This is only where a note
  /// says how its own share of that is going.
  Stream<SyncStatus> watchSync();

  /// The status right now, for the first frame.
  SyncStatus get syncStatus;

  /// Stop watching and release whatever the implementation holds.
  Future<void> dispose();
}
