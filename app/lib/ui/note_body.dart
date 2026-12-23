/// The body of a note: its text, with its tables standing in it.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/note_core.dart';
import '../core/note_view.dart';
import 'caret_moves.dart';
import 'live_text.dart';
import 'note_table.dart';

/// The character a table's place in the body is marked with.
const tableAnchor = 0xFFFC;

/// A stretch of the body between two tables.
///
/// [table] is the one above it, or null for the first. [gap] is what is in the
/// body between the text above and [text] and is not drawn as text: the table's
/// anchor, and the line breaks that give it a line of its own.
typedef BodyPart = ({String? table, String gap, String text});

/// Take [body] apart at the [tables] that stand in it. Every `gap` and `text` in
/// a row is [body] again.
List<BodyPart> splitBody(String body, List<TableView> tables) {
  final parts = <BodyPart>[];
  String? above;
  var gap = '';
  // Where the part being read starts, in UTF-16 units, and how far the anchors
  // have been followed, in both that and the core's characters.
  var start = 0;
  var unit = 0;
  var rune = 0;
  for (final table in tables) {
    final at = table.at;
    if (at == null) continue;
    while (rune < at && unit < body.length) {
      unit += _isLead(body.codeUnitAt(unit)) ? 2 : 1;
      rune++;
    }
    if (unit < start ||
        unit >= body.length ||
        body.codeUnitAt(unit) != tableAnchor) {
      // Not something the core says. Left as the character it is.
      continue;
    }
    final end = unit > start && body[unit - 1] == '\n' ? unit - 1 : unit;
    parts.add((table: above, gap: gap, text: body.substring(start, end)));
    start = unit + 1;
    if (start < body.length && body[start] == '\n') start++;
    above = table.id;
    gap = body.substring(end, start);
  }
  parts.add((table: above, gap: gap, text: body.substring(start)));
  return parts;
}

bool _isLead(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

/// A note's body, sent as it is typed rather than on losing focus as the title
/// is.
///
/// Per change because the body is where two people type into one note at once,
/// and a body held back until someone taps away would merge as one large edit
/// instead of as the keystrokes it was — which is the difference between the
/// backend's text type interleaving two people's words and it stacking two
/// paragraphs. Each send carries the whole text, and the core turns it into the
/// splice that was typed.
///
/// Each send says what the text was *before* as well as after, because the core
/// may have moved on since this field last drew — a peer's words arriving
/// between two keystrokes — and a send of the new text alone would type over
/// them. With both, the core replays this person's change onto whatever the
/// body now says ([NoteCore.editBody]).
///
/// Four more things make it safe, and they live here because only this widget
/// knows when the person is mid-word:
///
/// * **Sends go one at a time.** The bridge runs calls on a pool, so two sends in
///   flight could land in either order. While one is in flight the latest text
///   waits, and whatever it says when the first returns is what goes next.
/// * **This device's own text coming back is not news.** Views arrive late, and
///   one carrying text this field sent a moment ago would, if adopted, wind the
///   field back to it. Every view carries the revision the core published it at,
///   and every send returns the revision it landed at, so a view at or below
///   that revision is this field's own echo and is passed over; while a send is
///   pending, every view is. See [isOwnEcho].
/// * **A remote change keeps the caret.** Replacing the controller's text would
///   put the cursor at the end, mid-sentence, every time the other person typed.
///   The change is found as the one splice between the old text and the new,
///   and the selection is carried across it.
/// * **A remote change waits for a pause.** The relay sends whole batches now,
///   and a batch can still land between two keystrokes. Moving the text then
///   moves it under the caret mid-word, so the newest view is kept and shown
///   once this person has been quiet for [typingGrace]. Nothing is lost in the
///   meantime: this field's sends say what they changed, and the core replays
///   them onto the peer's text.
///
/// ## With tables in it
///
/// A table is a character in the body ([ADR 0042](../../../docs/decisions.md#adr-0042)),
/// and a text field cannot have a widget in it that people type in. So there is
/// one field for each stretch of text between two tables ([splitBody]), and
/// still one body: a change in any of them is sent as a change to the whole
/// text, and everything above holds for all of them together. Were each field
/// to send for itself, two would race for one revision.
///
/// What that costs is that a selection ends at a table. The arrow keys do go
/// from a text into a table and out on the other side.
class NoteBody extends StatefulWidget {
  const NoteBody({
    super.key,
    required this.body,
    this.tables = const [],
    required this.rev,
    required this.hint,
    this.expands = false,
    this.autofocus = false,
    this.padding = EdgeInsets.zero,
    required this.onEdit,
    required this.onSplice,
    required this.tableBuilder,
    this.onTablePasted,
  });

  final String body;

  /// The note's tables. The ones without a place in [body] are the screen's to
  /// draw.
  final List<TableView> tables;

  /// The revision [body] was published at, for telling this field's own echo
  /// from somebody else's edit.
  final int rev;
  final String hint;

  /// Fill the height there is, and scroll inside it.
  final bool expands;
  final bool autofocus;
  final Future<int> Function(String from, String to) onEdit;
  final Future<int?> Function(int at, int removed, String inserted, int baseRev)
  onSplice;

  /// Around each text, and not around the tables, which bring their own.
  final EdgeInsets padding;

  /// Draws a table that stands in the body.
  final NoteTable Function(
    TableView table, {
    Key? key,
    void Function({required bool up})? onLeave,
  })
  tableBuilder;

  /// Somebody pasted text that may be a table: what it was, and where in the
  /// body it is, in the core's characters.
  final void Function(String text, int near)? onTablePasted;

  @override
  State<NoteBody> createState() => NoteBodyState();
}

/// A [BodyPart] on the screen.
class _Field {
  _Field(BodyPart part)
    : table = part.table,
      gap = part.gap,
      controller = TextEditingController(text: part.text);

  final String? table;
  String gap;
  final TextEditingController controller;
  final FocusNode focus = FocusNode();

  /// Keeps the field, and with it the keyboard, through a change of what is
  /// around it.
  final GlobalKey key = GlobalKey();

  String get text => controller.text;

  void dispose() {
    controller.dispose();
    focus.dispose();
  }
}

class NoteBodyState extends State<NoteBody> {
  late List<_Field> _fields = [
    for (final part in splitBody(widget.body, widget.tables)) _Field(part),
  ];

  /// The text the core was last told this field holds, or last told this field
  /// it holds: what the next send changes *from*.
  late String _base = widget.body;

  /// The newest revision this field has accounted for: the revision its own
  /// last send landed at, or the revision of the newest view it has taken.
  /// Every view at or below it is already reflected here.
  late int _mine = widget.rev;
  bool _sending = false;
  String? _queued;

  /// Completed when the sends that are on their way have landed.
  Completer<void>? _sent;

  /// The field the caret was in last. It stays there when a button is pressed.
  _Field? _last;

  /// The change being made in a field, until it has been looked at.
  (TextEditingValue, TextEditingValue)? _pasted;

  /// A table this person just made and has not been taken to yet.
  String? _made;
  final Map<String, GlobalKey<NoteTableState>> _tableKeys = {};

  /// Restarted by every keystroke; while it runs, a remote change is held in
  /// [_pending] rather than moved under the caret.
  Timer? _idle;

  /// A view that arrived mid-word, waiting for this person to pause.
  ({String body, List<TableView> tables, int rev})? _pending;

  /// The whole body as the fields have it.
  String get _whole => [
    for (final field in _fields) ...[field.gap, field.text],
  ].join();

  /// Put the caret at the end of the text, as a tap below it does.
  void focusEnd() {
    final last = _fields.last;
    last.controller.selection = TextSelection.collapsed(
      offset: last.text.length,
    );
    last.focus.requestFocus();
  }

  /// Everything typed so far is in the core, and everything it has said is on
  /// the screen.
  Future<void> flush() async {
    while (_sending) {
      await (_sent ??= Completer<void>()).future;
    }
    if (!mounted) return;
    _idle?.cancel();
    _settle();
  }

  /// Have [insert] put a table where the caret is, and take the person there.
  ///
  /// After the line the caret is in, or in its place if there is nothing in it.
  /// Without a caret yet, at the end.
  Future<void> addTable(Future<String> Function(int at) insert) async {
    await flush();
    if (!mounted) return;
    final into = _fields.contains(_last) ? _last! : _fields.last;
    var at = 0;
    for (final field in _fields) {
      at += field.gap.length;
      if (field == into) break;
      at += field.text.length;
    }
    final selection = into.controller.selection;
    final caret = into == _last && selection.isValid
        ? selection.extentOffset
        : into.text.length;
    final end = into.text.indexOf('\n', caret);
    at += end < 0 ? into.text.length : end;
    final id = await insert(_whole.substring(0, at).runes.length);
    if (!mounted) return;
    setState(() => _made = id);
  }

  /// Once the table this person made is on the screen, start in its first cell.
  void _goToMade() {
    final table = _tableKeys[_made]?.currentState;
    if (table == null) return;
    _made = null;
    table.editFirst();
  }

  /// Leave the table above the text at [index], for the text on that side.
  void _leaveTable(int index, {required bool up}) {
    final field = _fields[up ? index - 1 : index];
    field.controller.selection = TextSelection.collapsed(
      offset: up ? field.text.length : 0,
    );
    field.focus.requestFocus();
  }

  KeyEventResult _onKey(int index, KeyEvent event) {
    final up = event.logicalKey == LogicalKeyboardKey.arrowUp;
    if (event is KeyUpEvent ||
        !up && event.logicalKey != LogicalKeyboardKey.arrowDown ||
        isModified()) {
      return KeyEventResult.ignored;
    }
    final field = _fields[index];
    final beyond = up ? index : index + 1;
    if (beyond == 0 ||
        beyond == _fields.length ||
        isComposing(field.controller) ||
        !caretIsOnEdge(field.focus, first: up)) {
      return KeyEventResult.ignored;
    }
    final table = _tableKeys[_fields[beyond].table]?.currentState;
    if (table == null) {
      // On its way out, or not there yet.
      _leaveTable(beyond, up: up);
    } else {
      table.enter(
        fromAbove: !up,
        global: caretPosition(field.focus) ?? Offset.zero,
      );
    }
    return KeyEventResult.handled;
  }

  /// What was put in at once, as a paste is, if it may be a table. Only a paste
  /// has a line break with something else around it.
  void _looksPasted(int index, TextEditingValue old, TextEditingValue now) {
    final start = old.selection.start;
    final end = now.selection.end;
    if (start < 0 || end <= start) return;
    final tail = old.text.substring(old.selection.end);
    if (now.text.length != end + tail.length ||
        !now.text.endsWith(tail) ||
        !now.text.startsWith(old.text.substring(0, start))) {
      return;
    }
    final text = now.text.substring(start, end);
    if (!text.contains('\n') || !text.contains(RegExp('[|\t]'))) return;
    final before = [
      for (final field in _fields.take(index)) ...[field.gap, field.text],
      _fields[index].gap,
      now.text.substring(0, start),
    ].join();
    widget.onTablePasted?.call(text, before.runes.length);
  }

  void _typed(int index) {
    // Words beside a table go on a line of their own. The line break is not
    // drawn, and an older build, which shows the anchor as a character, would
    // otherwise show it in the middle of them.
    if (_fields[index].text.isNotEmpty) {
      final above = _fields[index];
      if (index > 0 && !above.gap.endsWith('\n')) above.gap += '\n';
      if (index + 1 < _fields.length) {
        final below = _fields[index + 1];
        if (!below.gap.startsWith('\n')) below.gap = '\n${below.gap}';
      }
    }
    _send(_whole);
  }

  Future<void> _send(String text) async {
    _idle?.cancel();
    _idle = Timer(typingGrace, _settle);
    if (_sending) {
      _queued = text;
      return;
    }
    _sending = true;
    try {
      String? next = text;
      while (next != null) {
        _queued = null;
        final from = _base;
        _base = next;
        final splice = bodySplice(from, next);
        final rev =
            await widget.onSplice(
              splice.at,
              splice.removed,
              splice.inserted,
              _mine,
            ) ??
            await widget.onEdit(from, next);
        if (rev > _mine) _mine = rev;
        next = _queued;
      }
    } finally {
      _sending = false;
      _sent?.complete();
      _sent = null;
    }
    // A view that came in while the queue was busy was passed over; look at
    // the latest now, in case it was someone else's.
    if (mounted) _consider(widget.body, widget.tables, widget.rev);
  }

  @override
  void didUpdateWidget(NoteBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    _consider(widget.body, widget.tables, widget.rev);
  }

  /// A body arrived at [rev]. Take it unless it is this field's own text
  /// coming back, or older than what the field already has.
  void _consider(String body, List<TableView> tables, int rev) {
    if (_sending) return;
    if (isOwnEcho(rev: rev, mine: _mine, text: body, shown: _base)) return;
    if (_idle != null) {
      // Mid-word. Keep the newest view and show it when this person pauses,
      // rather than shifting the line under their fingers.
      _pending = (body: body, tables: tables, rev: rev);
      return;
    }
    _take(body, tables, rev);
  }

  /// This person stopped typing long enough for a held change to be read.
  void _settle() {
    _idle = null;
    final pending = _pending;
    if (pending == null) return;
    // A send in flight looks at the latest view when it returns.
    if (_sending) return;
    _pending = null;
    _take(pending.body, pending.tables, pending.rev);
  }

  /// Show [body] as what the core now holds, at [rev].
  void _take(String body, List<TableView> tables, int rev) {
    _pending = null;
    // Older than what the field already shows.
    if (rev < _mine) return;
    _mine = rev;
    // Someone else's change, or theirs merged with this field's: either way
    // it is what the core now holds, and what the next send changes from.
    _base = body;
    final parts = splitBody(body, tables);
    if (listEquals(
      [for (final part in parts) part.table],
      [for (final field in _fields) field.table],
    )) {
      for (final (i, part) in parts.indexed) {
        _fields[i].gap = part.gap;
        // Keeps the selection where it was relative to the text around it.
        adoptText(_fields[i].controller, part.text);
      }
    } else {
      _rearrange(body, parts);
    }
  }

  /// A table came or went: other fields than before. The caret stays at the
  /// words it was at, whichever field has them now.
  void _rearrange(String body, List<BodyPart> parts) {
    final alone = _fields.length == 1;
    final carry = carryAcross(_whole, body);
    ({int base, int extent})? caret;
    var offset = 0;
    for (final field in _fields) {
      offset += field.gap.length;
      final selection = field.controller.selection;
      if (field.focus.hasFocus && selection.isValid) {
        caret = (
          base: carry(offset + selection.baseOffset),
          extent: carry(offset + selection.extentOffset),
        );
      }
      offset += field.text.length;
    }

    final old = {for (final field in _fields) field.table: field};
    setState(() {
      _fields = [
        for (final part in parts)
          switch (old.remove(part.table)) {
            null => _Field(part),
            final field => _shown(field, part),
          },
      ];
    });
    // They are on the screen until the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final field in old.values) {
        field.dispose();
      }
    });

    if (caret == null) return;
    offset = 0;
    for (final field in _fields) {
      offset += field.gap.length;
      final end = offset + field.text.length;
      if (caret.extent <= end || field == _fields.last) {
        int within(int at) => at.clamp(offset, end) - offset;
        field.controller.selection = TextSelection(
          baseOffset: within(caret.base),
          extentOffset: within(caret.extent),
        );
        field.focus.requestFocus();
        if (alone) {
          // It scrolled inside itself, and now the page does, from the top.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && field.focus.hasFocus) showCaret(field.focus);
          });
        }
        return;
      }
      offset = end;
    }
  }

  static _Field _shown(_Field field, BodyPart part) {
    field.gap = part.gap;
    adoptText(field.controller, part.text);
    return field;
  }

  @override
  void dispose() {
    _idle?.cancel();
    for (final field in _fields) {
      field.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Alone, the one field scrolls inside itself, so a tap anywhere below the
    // words is a tap on it.
    final alone = _fields.length == 1;
    if (_made != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _goToMade();
      });
    }
    if (alone && widget.expands) return _field(0, expands: true);
    // What is in the tables is drawn as it comes. Only where they stand waits
    // for a pause with the text, so one can be gone and still have its place.
    final tables = {for (final table in widget.tables) table.id: table};
    _tableKeys.removeWhere((id, _) => !tables.containsKey(id));
    final parts = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, field) in _fields.indexed) ...[
          if (tables[field.table] case final table?)
            widget.tableBuilder(
              table,
              key: _tableKeys.putIfAbsent(table.id, GlobalKey.new),
              onLeave: ({required up}) => _leaveTable(i, up: up),
            ),
          _field(i),
        ],
      ],
    );
    return widget.expands ? SingleChildScrollView(child: parts) : parts;
  }

  Widget _field(int index, {bool expands = false}) {
    final field = _fields[index];
    return KeyedSubtree(
      key: field.key,
      child: Padding(
        padding: widget.padding,
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) => _onKey(index, event),
          onFocusChange: (focused) {
            if (focused) _last = field;
          },
          child: TextField(
            key: Key(index == 0 ? 'body-text' : 'body-text:${field.table}'),
            controller: field.controller,
            focusNode: field.focus,
            keyboardType: TextInputType.multiline,
            expands: expands,
            autofocus: widget.autofocus && index == 0,
            minLines: expands ? null : 1,
            maxLines: null,
            decoration: InputDecoration(
              hintText: _fields.length == 1 ? widget.hint : null,
              border: InputBorder.none,
            ),
            inputFormatters: [
              if (widget.onTablePasted != null)
                TextInputFormatter.withFunction((old, now) {
                  _pasted = (old, now);
                  return now;
                }),
            ],
            onChanged: (_) {
              final pasted = _pasted;
              _pasted = null;
              _typed(index);
              if (pasted != null) _looksPasted(index, pasted.$1, pasted.$2);
            },
          ),
        ),
      ),
    );
  }
}
