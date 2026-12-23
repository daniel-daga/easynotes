/// A table in a note.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/note_core.dart';
import '../core/note_view.dart';
import 'caret_moves.dart';
import 'live_text.dart';
import 'table_frame.dart';

/// One of a note's tables, to be read and edited.
///
/// Every column is as wide as what is in it, up to a point where the text wraps
/// instead, and a table wider than the screen scrolls sideways by itself. The
/// note does not: its text would go with it.
///
/// A cell is plain text until it is tapped, since a table can have two thousand
/// and a field each would be too many. The one that is being edited has a handle
/// for its row and one for its column: tapped for what can be done with them,
/// dragged to move them.
///
/// It brings the [TableFrame.margin] on either side itself, for the handles, so
/// it goes as wide as the note and not into the padding of its text.
class NoteTable extends StatefulWidget {
  const NoteTable(
    this.table, {
    super.key,
    required this.rev,
    required this.core,
    required this.onSay,
    this.canBecomeText = false,
    this.onLeave,
  });

  final TableView table;

  /// The revision [table] was published at, for telling a cell's own echo from
  /// somebody else's edit.
  final int rev;
  final NoteCore core;

  /// Tell the person something.
  final ValueChanged<String> onSay;

  /// Whether there is a text for it to become part of.
  final bool canBecomeText;

  /// An arrow key went over the table's first or last row.
  final void Function({required bool up})? onLeave;

  @override
  State<NoteTable> createState() => NoteTableState();
}

/// A cell that somebody is typing in, or was until a moment ago: it stays until
/// what was typed has reached the core.
///
/// It sends as a checklist's row does: one change at a time, each saying what
/// the text was before, and nothing that comes back at a revision it already
/// knows is news.
class _Cell {
  _Cell(this.row, this.column, this.written, this.mine)
    : controller = TextEditingController(text: written);

  /// The row's ID, which is a stand-in until the core has made the row.
  String row;
  final String column;
  final TextEditingController controller;
  final FocusNode focus = FocusNode();

  /// Keeps the field, and the keyboard with it, when its row or column moves.
  final GlobalKey key = GlobalKey();

  /// The text the core was last told this cell holds, or last told it.
  String written;

  /// The newest revision this cell has accounted for.
  int mine;
  bool sending = false;
  String? queued;

  void dispose() {
    controller.dispose();
    focus.dispose();
  }
}

/// A row that Tab made and the view does not have yet. It is drawn at once, so
/// that what is typed right after Tab is typed in it.
class _NewRow {
  _NewRow(this.id);

  /// A stand-in until the core has answered with the row's own.
  String id;
  final Completer<void> made = Completer();
}

class NoteTableState extends State<NoteTable> {
  static const _narrowest = 64.0;
  static const _widest = 280.0;
  static const _padding = EdgeInsets.symmetric(horizontal: 8, vertical: 6);

  final _scroll = ScrollController();
  final _frame = GlobalKey();

  final List<_Cell> _cells = [];
  _Cell? _current;

  /// In the order they were made, which is the order they are drawn in.
  final List<_NewRow> _newRows = [];
  int _standIns = 0;

  /// A menu or a question is open over the table. It takes the focus, and the
  /// cell is still the one it is about.
  bool _asking = false;

  /// The row or column of the cell being edited is being dragged: which, and in
  /// front of what it would land.
  ({TableAxis axis, int gap})? _drag;

  /// The table as last drawn. A note is published whole on every keystroke in
  /// it, and handing Flutter the same widget again is what keeps typing beside
  /// a large table from building every cell of it.
  Widget? _grid;

  /// The same for each cell, for typing in a table.
  Map<(String, String), (String, Widget)> _drawn = {};

  String get _id => widget.table.id;

  List<String> get _rows => [
    ...widget.table.rows,
    for (final row in _newRows)
      if (!widget.table.rows.contains(row.id)) row.id,
  ];

  void _redraw(VoidCallback change) => setState(() {
    change();
    _grid = null;
  });

  // -- which cell ----------------------------------------------------------

  /// Start editing the first cell.
  void editFirst() => _edit(_rows.first, widget.table.columns.first);

  /// Come in from the text above, or from the one below, at [global] on the
  /// screen.
  void enter({required bool fromAbove, required Offset global}) {
    final column = _render.columnNear(_render.globalToLocal(global).dx);
    _edit(
      fromAbove ? _rows.first : _rows.last,
      widget.table.columns[column],
      atStart: fromAbove,
    );
  }

  RenderTableFrame get _render =>
      _frame.currentContext!.findRenderObject()! as RenderTableFrame;

  /// Edit the cell at [row] and [column], with the caret at its end, or where
  /// somebody tapped.
  void _edit(
    String row,
    String column, {
    bool atStart = false,
    Offset? tappedAt,
  }) {
    final current = _current;
    if (current != null && current.row == row && current.column == column) {
      current.focus.requestFocus();
      return;
    }
    var cell = _cells
        .where((cell) => cell.row == row && cell.column == column)
        .firstOrNull;
    if (cell == null) {
      cell = _Cell(row, column, _textAt(row, column), widget.rev);
      cell.focus.addListener(_onFocus);
      _cells.add(cell);
    }
    final next = cell;
    next.controller.selection = TextSelection.collapsed(
      offset: atStart ? 0 : next.controller.text.length,
    );
    _redraw(() => _current = next);
    _letGo(current);
    next.focus.requestFocus();
    if (tappedAt == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _current == next) {
        putCaretAt(next.focus, next.controller, tappedAt);
      }
    });
  }

  String _textAt(String row, String column) {
    final r = widget.table.rows.indexOf(row);
    final c = widget.table.columns.indexOf(column);
    return r < 0 || c < 0 ? '' : widget.table.cells[r][c];
  }

  void _onFocus() {
    final current = _current;
    if (current == null || current.focus.hasFocus || _asking) return;
    // Between two cells neither has the focus, for a moment.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _asking || current != _current) return;
      if (!current.focus.hasFocus) _stop();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _stop() {
    final current = _current;
    _redraw(() {
      _current = null;
      _drag = null;
    });
    _letGo(current);
  }

  /// [cell] is not being edited any more. It goes once it has nothing left to
  /// send and the view says what it sent.
  void _letGo(_Cell? cell) {
    if (cell == null || cell == _current || cell.sending) return;
    if (widget.rev < cell.mine) return;
    _cells.remove(cell);
    // Its field is on the screen until the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) => cell.dispose());
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  // -- what is typed -------------------------------------------------------

  Future<void> _send(_Cell cell, String text) async {
    if (cell.sending) {
      cell.queued = text;
      return;
    }
    cell.sending = true;
    try {
      String? next = text;
      while (next != null) {
        cell.queued = null;
        // Typed in a row that is still being made.
        final row = _newRows.where((row) => row.id == cell.row).firstOrNull;
        if (row != null && !row.made.isCompleted) {
          await row.made.future;
          next = cell.queued ?? next;
          cell.queued = null;
        }
        // It never was.
        if (cell.row.isEmpty) return;
        final from = cell.written;
        cell.written = next;
        final rev = await widget.core.editCell(
          _id,
          cell.row,
          cell.column,
          from,
          next,
        );
        if (rev > cell.mine) cell.mine = rev;
        next = cell.queued;
      }
    } on UnknownTableException {
      // Somebody removed what this was typed in. There is nothing left to type
      // into.
      cell.queued = null;
      _newRows.removeWhere((row) => row.id == cell.row);
    } finally {
      cell.sending = false;
    }
    if (!mounted) return;
    // A view that came in meanwhile was passed over.
    _consider(cell);
    if (cell != _current) _redraw(() => _letGo(cell));
  }

  /// The view may have something else in [cell] than what was typed here.
  void _consider(_Cell cell) {
    if (cell.sending || !widget.table.rows.contains(cell.row)) return;
    final text = _textAt(cell.row, cell.column);
    if (isOwnEcho(
      rev: widget.rev,
      mine: cell.mine,
      text: text,
      shown: cell.written,
    )) {
      return;
    }
    cell.mine = widget.rev;
    cell.written = text;
    adoptText(cell.controller, text);
  }

  @override
  void didUpdateWidget(NoteTable oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.table.sameContent(oldWidget.table)) _grid = null;
    _newRows.removeWhere((row) => widget.table.rows.contains(row.id));
    for (final cell in _cells.toList()) {
      _consider(cell);
      _letGo(cell);
    }
    // Somebody took the row or the column away under the caret.
    if (_current case final current?
        when !_rows.contains(current.row) ||
            !widget.table.columns.contains(current.column)) {
      _current = null;
      _drag = null;
      _grid = null;
      _letGo(current);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _grid = null;
    _drawn = {};
  }

  @override
  void dispose() {
    for (final cell in _cells) {
      cell.focus.removeListener(_onFocus);
      cell.dispose();
    }
    _scroll.dispose();
    super.dispose();
  }

  // -- keys ----------------------------------------------------------------

  KeyEventResult _onKey(_Cell cell, KeyEvent event) {
    if (event is KeyUpEvent || _asking || isComposing(cell.controller)) {
      return KeyEventResult.ignored;
    }
    final shift = HardwareKeyboard.instance.isShiftPressed;
    final repeated = event is KeyRepeatEvent;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.tab:
        shift ? _previous(cell) : _next(cell, addRow: !repeated);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter:
        shift ? _breakLine(cell) : _next(cell, addRow: !repeated);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.escape:
        cell.focus.unfocus();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.contextMenu:
      case LogicalKeyboardKey.f10 when shift:
        unawaited(_menu(TableAxis.values, byKey: true));
        return KeyEventResult.handled;
    }
    if (isModified()) return KeyEventResult.ignored;
    final selection = cell.controller.selection;
    final caret = selection.isCollapsed ? selection.baseOffset : -1;
    final moved = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp when caretIsOnEdge(cell.focus, first: true) =>
        _vertically(cell, up: true),
      LogicalKeyboardKey.arrowDown
          when caretIsOnEdge(cell.focus, first: false) =>
        _vertically(cell, up: false),
      LogicalKeyboardKey.arrowLeft when caret == 0 => _previous(cell),
      LogicalKeyboardKey.arrowRight when caret == cell.controller.text.length =>
        _next(cell, addRow: false, atStart: true),
      _ => false,
    };
    return moved ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  void _breakLine(_Cell cell) {
    final value = cell.controller.value;
    if (!value.selection.isValid) return;
    cell.controller.value = value.replaced(value.selection, '\n');
    unawaited(_send(cell, cell.controller.text));
  }

  bool _vertically(_Cell cell, {required bool up}) {
    final rows = _rows;
    final to = rows.indexOf(cell.row) + (up ? -1 : 1);
    if (to >= 0 && to < rows.length) {
      _edit(rows[to], cell.column, atStart: !up);
      return true;
    }
    return _leave(up: up);
  }

  bool _leave({required bool up}) {
    final leave = widget.onLeave;
    if (leave == null) return false;
    leave(up: up);
    return true;
  }

  bool _previous(_Cell cell) {
    final rows = _rows;
    final columns = widget.table.columns;
    final at =
        rows.indexOf(cell.row) * columns.length +
        columns.indexOf(cell.column) -
        1;
    if (at < 0) return _leave(up: true);
    _edit(rows[at ~/ columns.length], columns[at % columns.length]);
    return true;
  }

  /// On to the next cell. After the last, one in a new row if [addRow], or else
  /// the text below.
  bool _next(_Cell cell, {required bool addRow, bool atStart = false}) {
    final rows = _rows;
    final columns = widget.table.columns;
    final at =
        rows.indexOf(cell.row) * columns.length +
        columns.indexOf(cell.column) +
        1;
    if (at < rows.length * columns.length) {
      _edit(
        rows[at ~/ columns.length],
        columns[at % columns.length],
        atStart: atStart,
      );
      return true;
    }
    if (!addRow) return atStart && _leave(up: false);
    unawaited(_appendRow());
    return true;
  }

  Future<void> _appendRow() async {
    if (_rows.length >= TableView.maxRows) {
      widget.onSay('A table can have up to ${TableView.maxRows} rows.');
      return;
    }
    final before = _newRows.lastOrNull;
    final row = _NewRow('new-row-${_standIns++}');
    _newRows.add(row);
    _edit(row.id, widget.table.columns.first);
    // One after the other, or they could end up the other way round.
    await before?.made.future;
    String? id;
    try {
      id = await widget.core.insertTableLine(
        _id,
        TableAxis.row,
        _rows.indexOf(row.id),
      );
    } on UnknownTableException {
      // The table went.
    } on TableRefusedException catch (refused) {
      if (mounted) widget.onSay(refused.message);
    } finally {
      for (final cell in _cells) {
        // A row that is not there is refused like one that has been removed.
        if (cell.row == row.id) cell.row = id ?? '';
      }
      row.id = id ?? '';
      if (id == null || widget.table.rows.contains(id)) _newRows.remove(row);
      row.made.complete();
      if (mounted) {
        _redraw(() {
          if (_current?.row == '') _current = null;
        });
      }
    }
  }

  // -- rows and columns ----------------------------------------------------

  /// Do [edit], unless somebody removed what it is about.
  Future<void> _try(Future<void> Function() edit) async {
    try {
      await edit();
    } on UnknownTableException {
      // Then it is as gone as the person can see it is.
    } on TableRefusedException catch (refused) {
      if (mounted) widget.onSay(refused.message);
    }
  }

  Future<void> _move(TableAxis axis, String line, int to) =>
      _try(() => widget.core.moveTableLine(_id, axis, line, to));

  Future<void> _insert(TableAxis axis, int index) => _try(() async {
    await widget.core.insertTableLine(_id, axis, index);
  });

  Future<void> _removeLine(TableAxis axis, String line) async {
    final at = widget.table.lines(axis).indexOf(line);
    if (at < 0) return;
    final cells = axis == TableAxis.row
        ? widget.table.cells[at]
        : [for (final row in widget.table.cells) row[at]];
    final what = axis.name;
    if (cells.any((cell) => cell.trim().isNotEmpty) &&
        !await _confirm('Delete $what?', 'Delete this $what for everyone')) {
      return;
    }
    await _try(() => widget.core.removeTableLine(_id, axis, line));
  }

  Future<void> _removeTable() async {
    final blank = widget.table.cells.every(
      (row) => row.every((cell) => cell.trim().isEmpty),
    );
    if (!blank &&
        !await _confirm('Delete table?', 'Delete this table for everyone')) {
      return;
    }
    await _try(() => widget.core.removeTable(_id));
  }

  Future<bool> _confirm(String title, String what) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text('$what on this note? This cannot be undone.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              key: const Key('confirm-delete-in-table'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Delete'),
            ),
          ],
        ),
      ) ??
      false;

  /// What can be done with the row or column of the cell being edited, or with
  /// both, and with the table.
  Future<void> _menu(List<TableAxis> axes, {bool byKey = false}) async {
    final cell = _current;
    if (cell == null || _asking) return;
    PopupMenuItem<Future<void> Function()> item(
      String text,
      Future<void> Function()? action,
    ) => PopupMenuItem(
      value: action,
      enabled: action != null,
      child: Text(text),
    );
    final items = <PopupMenuEntry<Future<void> Function()>>[];
    for (final axis in axes) {
      final lines = widget.table.lines(axis);
      final line = axis == TableAxis.row ? cell.row : cell.column;
      final at = lines.indexOf(line);
      // Still being made.
      if (at < 0) continue;
      final (before, after, back, on, most) = switch (axis) {
        TableAxis.row => ('above', 'below', 'up', 'down', TableView.maxRows),
        TableAxis.column => (
          'left',
          'right',
          'left',
          'right',
          TableView.maxColumns,
        ),
      };
      final room = lines.length < most;
      final what = axis.name;
      items.addAll([
        item('Insert $what $before', room ? () => _insert(axis, at) : null),
        item('Insert $what $after', room ? () => _insert(axis, at + 1) : null),
        item(
          'Move $what $back',
          at > 0 ? () => _move(axis, line, at - 1) : null,
        ),
        item(
          'Move $what $on',
          at + 1 < lines.length ? () => _move(axis, line, at + 1) : null,
        ),
        item('Delete $what', () => _removeLine(axis, line)),
        const PopupMenuDivider(),
      ]);
    }
    if (widget.canBecomeText) {
      items.add(
        item(
          'Turn table into text',
          () => _try(() => widget.core.tableToText(_id)),
        ),
      );
    }
    items.add(item('Delete table', _removeTable));

    final overlay = Navigator.of(context).overlay!.context.findRenderObject()!;
    final field = cell.key.currentContext!.findRenderObject()! as RenderBox;
    final at = field.localToGlobal(Offset.zero, ancestor: overlay) & field.size;
    _asking = true;
    try {
      final action = await showMenu(
        context: context,
        position: RelativeRect.fromRect(
          at.shift(Offset(0, at.height)),
          Offset.zero & (overlay as RenderBox).size,
        ),
        items: items,
        // Under a menu that a tap opened, a keyboard on the screen stays up.
        // Without one the menu takes the keys, Escape above all.
        requestFocus: byKey || View.of(context).viewInsets.bottom == 0,
      );
      await action?.call();
    } finally {
      _asking = false;
      // Where it was before, if it is still there.
      if (mounted && _current == cell) cell.focus.requestFocus();
    }
  }

  // -- drawing -------------------------------------------------------------

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    // A tap on another cell or on a handle is not one beside the field.
    child: TextFieldTapRegion(
      child: Scrollbar(
        controller: _scroll,
        child: SingleChildScrollView(
          controller: _scroll,
          scrollDirection: Axis.horizontal,
          child: _grid ??= _draw(context),
        ),
      ),
    ),
  );

  Widget _draw(BuildContext context) {
    final theme = Theme.of(context);
    // Columns grow with the text, or larger text would only wrap more often.
    final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
    final rows = _rows;
    final columns = widget.table.columns;
    final current = _current;
    final live = {for (final cell in _cells) (cell.row, cell.column): cell};
    final drawn = <(String, String), (String, Widget)>{};

    Widget draw(int r, int c) {
      final at = (rows[r], columns[c]);
      final cell = live[at];
      if (cell != null && cell == current) return _field(theme, cell);
      final text =
          cell?.controller.text ??
          (r < widget.table.cells.length ? widget.table.cells[r][c] : '');
      final last = _drawn[at];
      final now = last != null && last.$1 == text
          ? last
          : (text, _text(theme, at, text));
      drawn[at] = now;
      return now.$2;
    }

    final table = Table(
      border: TableBorder.all(
        color: theme.colorScheme.outlineVariant,
        borderRadius: BorderRadius.circular(4),
      ),
      defaultColumnWidth: MinColumnWidth(
        FixedColumnWidth(_widest * scale),
        MaxColumnWidth(
          FixedColumnWidth(_narrowest * scale),
          const IntrinsicColumnWidth(),
        ),
      ),
      children: [
        for (var r = 0; r < rows.length; r++)
          TableRow(
            key: ValueKey(rows[r]),
            children: [for (var c = 0; c < columns.length; c++) draw(r, c)],
          ),
      ],
    );
    _drawn = drawn;

    return RepaintBoundary(
      child: MouseRegion(
        cursor: SystemMouseCursors.text,
        // One for the whole table and not one for each cell.
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTapUp: (tap) {
            final at = _render.cellAt(tap.localPosition);
            if (at == null) return;
            _edit(
              _rows[at.row],
              widget.table.columns[at.column],
              tappedAt: tap.globalPosition,
            );
          },
          child: TableFrame(
            key: _frame,
            table: table,
            scroll: _scroll,
            colour: theme.colorScheme.primary,
            active: current == null
                ? null
                : (
                    row: rows.indexOf(current.row),
                    column: columns.indexOf(current.column),
                  ),
            drag: switch ((_drag, current)) {
              (final drag?, final current?) => (
                axis: drag.axis,
                line: drag.axis == TableAxis.row
                    ? rows.indexOf(current.row)
                    : columns.indexOf(current.column),
                gap: drag.gap,
              ),
              _ => null,
            },
            rowHandle: current == null ? null : _handle(TableAxis.row),
            columnHandle: current == null ? null : _handle(TableAxis.column),
          ),
        ),
      ),
    );
  }

  Widget _text(ThemeData theme, (String, String) at, String text) => Semantics(
    key: ValueKey(at),
    container: true,
    label: text.isEmpty ? 'Blank cell' : null,
    onTapHint: 'edit',
    onTap: () => _edit(at.$1, at.$2),
    child: Padding(
      padding: _padding,
      child: Text(text, style: theme.textTheme.bodyMedium),
    ),
  );

  Widget _field(ThemeData theme, _Cell cell) => KeyedSubtree(
    key: ValueKey((cell.row, cell.column)),
    child: KeyedSubtree(
      key: cell.key,
      child: Padding(
        // The field keeps room for the caret at the end of a line. Out of the
        // padding, so that the column is as wide as before.
        padding: _padding.copyWith(right: _padding.right - 3),
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) => _onKey(cell, event),
          child: TextField(
            key: const Key('cell-text'),
            controller: cell.controller,
            focusNode: cell.focus,
            style: theme.textTheme.bodyMedium,
            strutStyle: StrutStyle.disabled,
            decoration: const InputDecoration.collapsed(hintText: null),
            // It wraps, and still the keyboard's key goes to the next cell. In
            // a browser a field that is not for several lines would drop the
            // line breaks that are already there.
            maxLines: null,
            keyboardType: kIsWeb ? TextInputType.multiline : TextInputType.text,
            textInputAction: TextInputAction.next,
            textCapitalization: TextCapitalization.sentences,
            onChanged: (text) => unawaited(_send(cell, text)),
            onSubmitted: (_) => _next(cell, addRow: true),
            // Not to whatever field comes next on the screen.
            onEditingComplete: () {},
          ),
        ),
      ),
    ),
  );

  Widget _handle(TableAxis axis) {
    final theme = Theme.of(context);
    final isRow = axis == TableAxis.row;
    // By its cell and not by its number, which somebody else can change while
    // it is on its way.
    int from() => switch (_current) {
      null => -1,
      final cell =>
        widget.table.lines(axis).indexOf(isRow ? cell.row : cell.column),
    };
    void start(DragStartDetails details) {
      final line = from();
      if (line >= 0) _redraw(() => _drag = (axis: axis, gap: line));
    }

    void update(DragUpdateDetails details) {
      if (_drag == null) return;
      final gap = _render.gapAt(
        axis,
        _render.globalToLocal(details.globalPosition),
      );
      if (gap != _drag?.gap) _redraw(() => _drag = (axis: axis, gap: gap));
    }

    void end(DragEndDetails details) {
      final gap = _drag?.gap;
      if (gap == null) return;
      _redraw(() => _drag = null);
      final line = from();
      final to = gap > line ? gap - 1 : gap;
      if (line < 0 || to == line) return;
      unawaited(_move(axis, widget.table.lines(axis)[line], to));
    }

    void cancel() {
      if (mounted && _drag != null) _redraw(() => _drag = null);
    }

    final name = isRow ? 'Row actions' : 'Column actions';
    return Tooltip(
      message: name,
      excludeFromSemantics: true,
      child: Semantics(
        button: true,
        label: name,
        child: MouseRegion(
          cursor: SystemMouseCursors.grab,
          child: GestureDetector(
            key: Key('${axis.name}-handle'),
            behavior: HitTestBehavior.opaque,
            onTap: () => unawaited(_menu([axis])),
            onVerticalDragStart: isRow ? start : null,
            onVerticalDragUpdate: isRow ? update : null,
            onVerticalDragEnd: isRow ? end : null,
            onVerticalDragCancel: isRow ? cancel : null,
            onHorizontalDragStart: isRow ? null : start,
            onHorizontalDragUpdate: isRow ? null : update,
            onHorizontalDragEnd: isRow ? null : end,
            onHorizontalDragCancel: isRow ? null : cancel,
            child: Align(
              alignment: isRow ? Alignment.centerLeft : Alignment.topCenter,
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: theme.colorScheme.secondaryContainer,
                  shape: const StadiumBorder(),
                ),
                child: SizedBox(
                  width: isRow ? 14 : 28,
                  height: isRow ? 28 : 14,
                  child: Icon(
                    isRow ? Icons.more_vert : Icons.more_horiz,
                    size: 14,
                    color: theme.colorScheme.onSecondaryContainer,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
