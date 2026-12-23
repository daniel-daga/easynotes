/// An in-memory [NoteCore] for widget tests.
///
/// It is *not* a CRDT and does not pretend to be: convergence is tested in Rust,
/// where it belongs. What this has to get right is the contract the screen
/// depends on — edits go in, whole views come out on the stream, and the order
/// keys behave like the real ones.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:easynotes/core/content_interchange.dart';
import 'package:easynotes/core/note_core.dart';
import 'package:easynotes/core/note_view.dart';
import 'package:easynotes/core/sync_status.dart';

class FakeNoteCore implements NoteCore {
  FakeNoteCore({
    String title = '',
    List<String> items = const [],
    NoteKind kind = NoteKind.checklist,
    String body = '',
  }) {
    _title = title;
    _kind = kind;
    _body = body;
    for (final text in items) {
      _items.add(_Item(id: _nextId(), text: text, order: _appendKey()));
    }
    _emit();
  }

  final _controller = StreamController<NoteView>.broadcast();
  final _sync = StreamController<SyncStatus>.broadcast();
  final List<_Item> _items = [];
  String _title = '';
  NoteKind _kind = NoteKind.checklist;
  String _body = '';
  int _counter = 0;

  /// The revision of the newest view. Bumped by every publish, as the real
  /// core's counter is, so a field comparing revisions behaves the same here.
  int _rev = 0;

  /// The revision of the newest view, for a test that has to hand one in.
  int get rev => _rev;

  /// Every edit the screen has asked for, in order. Tests assert on this to show
  /// that a gesture reached the core rather than only changing pixels.
  final List<String> edits = [];

  NoteView _view = const NoteView.empty();
  SyncStatus _status = const SyncStatus.offline();

  @override
  NoteView get current => _view;

  @override
  SyncStatus get syncStatus => _status;

  @override
  Stream<NoteView> watch() async* {
    yield _view;
    yield* _controller.stream;
  }

  final List<TableView> _tables = [];

  /// The tables, each at the next placeholder there is in the body, and at the
  /// end of the note once there is none left for it.
  List<TableView> _placedTables() {
    final chars = _body.runes.toList();
    var from = 0;
    return [
      for (final table in _tables)
        () {
          final at = chars.indexOf(0xFFFC, from);
          if (at >= 0) from = at + 1;
          return TableView(
            id: table.id,
            at: at < 0 ? null : at,
            rows: table.rows,
            columns: table.columns,
            cells: table.cells,
          );
        }(),
    ];
  }

  /// One table at a time and from the top, which is all a test here needs.
  @override
  Future<String> insertTable(int at, List<List<String>> cells) async {
    final id = 'table-${_tableCount++}';
    _tables.add(
      TableView(
        id: id,
        at: at,
        rows: [for (var i = 0; i < cells.length; i++) 'row-$i'],
        columns: [for (var i = 0; i < cells.first.length; i++) 'column-$i'],
        cells: cells,
      ),
    );
    final chars = _body.runes.toList();
    chars.insertAll(at, [
      if (at > 0 && chars[at - 1] != 0x0A) 0x0A,
      0xFFFC,
      if (at < chars.length && chars[at] != 0x0A) 0x0A,
    ]);
    _body = String.fromCharCodes(chars);
    _emit();
    return id;
  }

  int _tableCount = 0;
  int _lineCount = 0;

  /// Held back until it completes, for a test of what happens meanwhile.
  Future<void>? tableEditsWaitFor;

  /// The table called [id] with [change] made to it, as a peer's edit or this
  /// person's.
  void changeTable(String id, TableView Function(TableView table) change) {
    final at = _tables.indexWhere((table) => table.id == id);
    if (at < 0) throw const UnknownTableException();
    final next = change(_tables[at]);
    if (next.rows.isEmpty || next.columns.isEmpty) {
      _tables.removeAt(at);
      _dropAnchor(at);
    } else {
      _tables[at] = next;
    }
    _emit();
  }

  /// Take the placeholder of the [index]th table out, with its line.
  void _dropAnchor(int index, {String? text}) {
    var seen = 0;
    final chars = _body.runes.toList();
    for (var i = 0; i < chars.length; i++) {
      if (chars[i] != 0xFFFC || seen++ < index) continue;
      final end = text == null && i + 1 < chars.length ? i + 2 : i + 1;
      chars.replaceRange(i, end, text?.runes ?? const []);
      break;
    }
    _body = String.fromCharCodes(chars);
  }

  static TableView _with(
    TableView table, {
    List<String>? rows,
    List<String>? columns,
    required List<List<String>> cells,
  }) => TableView(
    id: table.id,
    at: table.at,
    rows: rows ?? table.rows,
    columns: columns ?? table.columns,
    cells: cells,
  );

  @override
  Future<bool> isTable(String text) async =>
      text.contains('\t') && text.trim().contains('\n');

  /// Only tab-separated text, and only a place in it that has not moved.
  @override
  Future<String?> textToTable(String text, int near) async {
    edits.add('textToTable($near)');
    final at = _body.indexOf(text);
    if (at < 0) return null;
    _body = _body.replaceRange(at, at + text.length, '');
    return insertTable(_body.substring(0, at).runes.length, [
      for (final line in text.trimRight().split('\n')) line.split('\t'),
    ]);
  }

  @override
  Future<void> tableToText(String tableId) async {
    edits.add('tableToText($tableId)');
    final at = _tables.indexWhere((table) => table.id == tableId);
    if (at < 0) throw const UnknownTableException();
    final table = _tables.removeAt(at);
    _dropAnchor(
      at,
      text: [for (final r in table.cells) r.join('|')].join('\n'),
    );
    _emit();
  }

  @override
  Future<void> removeTable(String tableId) async {
    edits.add('removeTable($tableId)');
    changeTable(tableId, (table) => _with(table, rows: [], cells: []));
  }

  @override
  Future<String> insertTableLine(
    String tableId,
    TableAxis axis,
    int index,
  ) async {
    await tableEditsWaitFor;
    edits.add('insertTableLine($tableId, ${axis.name}, $index)');
    final id = 'new-${axis.name}-${_lineCount++}';
    changeTable(
      tableId,
      (table) => switch (axis) {
        TableAxis.row => _with(
          table,
          rows: [...table.rows]..insert(index, id),
          cells: [...table.cells]
            ..insert(index, List.filled(table.columns.length, '')),
        ),
        TableAxis.column => _with(
          table,
          columns: [...table.columns]..insert(index, id),
          cells: [
            for (final row in table.cells) [...row]..insert(index, ''),
          ],
        ),
      },
    );
    return id;
  }

  @override
  Future<void> moveTableLine(
    String tableId,
    TableAxis axis,
    String lineId,
    int toIndex,
  ) async {
    edits.add('moveTableLine($tableId, ${axis.name}, $lineId, $toIndex)');
    List<T> moved<T>(List<T> list, int from) => [...list]
      ..removeAt(from)
      ..insert(toIndex, list[from]);
    changeTable(tableId, (table) {
      final from = table.lines(axis).indexOf(lineId);
      if (from < 0) throw const UnknownTableException();
      return switch (axis) {
        TableAxis.row => _with(
          table,
          rows: moved(table.rows, from),
          cells: moved(table.cells, from),
        ),
        TableAxis.column => _with(
          table,
          columns: moved(table.columns, from),
          cells: [for (final row in table.cells) moved(row, from)],
        ),
      };
    });
  }

  @override
  Future<void> removeTableLine(
    String tableId,
    TableAxis axis,
    String lineId,
  ) async {
    edits.add('removeTableLine($tableId, ${axis.name}, $lineId)');
    changeTable(tableId, (table) {
      final at = table.lines(axis).indexOf(lineId);
      if (at < 0) throw const UnknownTableException();
      return switch (axis) {
        TableAxis.row => _with(
          table,
          rows: [...table.rows]..removeAt(at),
          cells: [...table.cells]..removeAt(at),
        ),
        TableAxis.column => _with(
          table,
          columns: [...table.columns]..removeAt(at),
          cells: [
            for (final row in table.cells) [...row]..removeAt(at),
          ],
        ),
      };
    });
  }

  @override
  Future<int> editCell(
    String tableId,
    String rowId,
    String columnId,
    String from,
    String to,
  ) async {
    await tableEditsWaitFor;
    edits.add('editCell($rowId, $columnId, $from -> $to)');
    changeTable(tableId, (table) {
      final (r, c) = (
        table.rows.indexOf(rowId),
        table.columns.indexOf(columnId),
      );
      if (r < 0 || c < 0) throw const UnknownTableException();
      final cells = [
        for (final row in table.cells) [...row],
      ];
      cells[r][c] = _replay(from, to, cells[r][c]);
      return _with(table, cells: cells);
    });
    return _rev;
  }

  /// What [bodyText] says when it is not simply the body: a note with tables,
  /// which this fake does not have. Writing one out is the real core's job, and
  /// is tested there.
  String? bodyTextWithTables;

  @override
  Future<String> bodyText() async => bodyTextWithTables ?? _body;

  @override
  Future<void> setTitle(String title) async {
    edits.add('setTitle($title)');
    _title = title;
    _emit();
  }

  /// Takes [to] as it is: rebasing onto a body that moved is the real core's
  /// job, and is tested there.
  @override
  Future<int> editBody(String from, String to) async {
    if (to == _body) return _rev;
    edits.add('editBody($from -> $to)');
    _body = to;
    return _emit().rev;
  }

  @override
  Future<int?> editBodySplice(
    int at,
    int removed,
    String inserted,
    int baseRev,
  ) async {
    if (baseRev != _rev) return null;
    final chars = _body.runes.toList();
    chars.replaceRange(
      at.clamp(0, chars.length),
      (at + removed).clamp(0, chars.length),
      inserted.runes,
    );
    final text = String.fromCharCodes(chars);
    if (text == _body) return _rev;
    edits.add('editBodySplice($at, $removed, $inserted)');
    _body = text;
    return _emit().rev;
  }

  /// The same carrying-across the real core does, so a screen test sees what a
  /// person would: task markers preserve ticks and headings across conversion,
  /// and items become Markdown lines after any body.
  @override
  Future<void> setKind(NoteKind kind) async {
    if (kind == _kind) return;
    edits.add('setKind(${kind.name})');
    switch (kind) {
      case NoteKind.checklist:
        for (final line in _body.split('\n')) {
          if (line.trim().isEmpty) continue;
          final task = _parseTaskLine(line);
          final item = _Item(id: _nextId(), text: task.$1, order: _appendKey())
            ..checked = task.$2
            ..heading = task.$3;
          _items.add(item);
        }
        _body = '';
      case NoteKind.text:
        final kept = _body.replaceFirst(RegExp(r'\n+$'), '');
        _body = [
          if (kept.isNotEmpty) kept,
          if (_items.isNotEmpty) itemsAsMarkdown(current.items),
        ].join('\n');
        _items.clear();
    }
    _kind = kind;
    _emit();
  }

  @override
  Future<String> addItem(String text) async {
    edits.add('addItem($text)');
    final item = _Item(id: _nextId(), text: text, order: _appendKey());
    _items.add(item);
    _emit();
    return item.id;
  }

  @override
  Future<String> insertItemAfter(String afterId, String text) async {
    edits.add('insertItemAfter($afterId, $text)');
    final item = _Item(id: _nextId(), text: text, order: '');
    _items.insert(_items.indexOf(_find(afterId)) + 1, item);
    for (var i = 0; i < _items.length; i++) {
      _items[i].order = _key(i);
    }
    _emit();
    return item.id;
  }

  @override
  Future<String> addHeading(String text) async {
    edits.add('addHeading($text)');
    final item = _Item(id: _nextId(), text: text, order: _appendKey())
      ..heading = true;
    _items.add(item);
    _emit();
    return item.id;
  }

  @override
  Future<bool> setHeading(String itemId, bool heading) async {
    final item = _find(itemId);
    if (item.heading == heading) return false;
    edits.add('setHeading($itemId, $heading)');
    item.heading = heading;
    _emit();
    return true;
  }

  // -- what this person adds over and over ----------------------------------
  //
  // A miniature of the core's history: the count, what a correction
  // replaces, and what is open or crossed off on the list. Ranking beyond "most
  // added first" is the core's, tested there.

  final Map<String, int> _history = {};

  /// What this fake has learned, for a test that has to tell a commit that was
  /// remembered from one that was not.
  Map<String, int> get history => Map.unmodifiable(_history);
  final Map<String, int> _historyOrder = {};

  /// Every line a row was left with, and what it is said to replace.
  final List<(String, String?)> remembered = [];
  final Set<String> _collapsed = {};
  int _historyTicks = 0;

  @override
  Future<void> rememberItem(String text, {String? replacing}) async {
    remembered.add((text, replacing));
    final line = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (line.isEmpty) return;
    final uses = _history[replacing];
    if (replacing != null && uses != null) {
      uses > 1 ? _history[replacing] = uses - 1 : _history.remove(replacing);
    }
    _history[line] = (_history[line] ?? 0) + 1;
    _historyOrder[line] = _historyTicks++;
  }

  @override
  Future<List<String>> suggestions(String prefix, {int limit = 5}) async {
    final wanted = prefix.trim().toLowerCase();
    final open = {
      for (final item in _items)
        if (!item.checked && !item.heading) item.text.toLowerCase(),
    };
    final crossed = {
      for (final item in _items)
        if (item.checked && !item.heading) item.text.toLowerCase(): item.text,
    };
    int score(String line) =>
        (_history[line] ?? 0) +
        (crossed.containsKey(line.toLowerCase()) ? 1 : 0);
    final known = {for (final line in _history.keys) line.toLowerCase()};
    final ranked =
        [
            ..._history.keys,
            for (final MapEntry(:key, :value) in crossed.entries)
              if (!known.contains(key)) value,
          ].where((line) {
            final folded = line.toLowerCase();
            if (open.contains(folded)) return false;
            if (wanted.isEmpty) {
              return crossed.containsKey(folded) || score(line) > 1;
            }
            return folded.startsWith(wanted) && folded != wanted;
          }).toList()
          ..sort((a, b) {
            final byScore = score(b).compareTo(score(a));
            return byScore != 0
                ? byScore
                : (_historyOrder[b] ?? 0).compareTo(_historyOrder[a] ?? 0);
          });
    return ranked.take(limit).toList();
  }

  @override
  Future<void> forgetHistory() async {
    _history.clear();
    _historyOrder.clear();
  }

  @override
  Future<Set<String>> collapsed() async => Set.of(_collapsed);

  @override
  Future<void> setCollapsed(String itemId, bool collapsed) async {
    if (collapsed) {
      _collapsed.add(itemId);
    } else {
      _collapsed.remove(itemId);
    }
  }

  @override
  Future<int> setItemText(String itemId, String text) async {
    edits.add('setItemText($itemId, $text)');
    _find(itemId).text = text;
    return _emit().rev;
  }

  @override
  Future<int> editItemText(String itemId, String from, String to) async {
    // What the real core does, in miniature: the field's splice is replayed
    // onto what the line says now, so an edit made while somebody else wrote
    // the same line keeps both. Recorded like [setItemText] because that is
    // what a test means by it.
    edits.add('setItemText($itemId, $to)');
    final item = _find(itemId);
    item.text = _replay(from, to, item.text);
    return _emit().rev;
  }

  @override
  Future<({String id, int rev})> splitItem(
    String itemId,
    String from,
    String head,
    String tail,
  ) async {
    edits.add('splitItem($itemId, $head | $tail)');
    final item = _find(itemId);
    final split = _Item(id: _nextId(), text: tail, order: '');
    _items.insert(_items.indexOf(item) + 1, split);
    item.text = _replay(from, head, item.text);
    for (var i = 0; i < _items.length; i++) {
      _items[i].order = _key(i);
    }
    return (id: split.id, rev: _emit().rev);
  }

  /// Somebody else's edit to an item, landing in the core the way one from the
  /// relay does: the line says [text] now, and a view follows. Not recorded in
  /// [edits], because this device did not make it.
  Future<void> remoteItemText(String itemId, String text) async {
    _find(itemId).text = text;
    _emit();
  }

  @override
  Future<void> setChecked(String itemId, bool checked) async {
    edits.add('setChecked($itemId, $checked)');
    _find(itemId).checked = checked;
    _emit();
  }

  @override
  Future<void> moveItem(String itemId, int toIndex) async {
    edits.add('moveItem($itemId, $toIndex)');
    final item = _find(itemId);
    _items.remove(item);
    _items.insert(toIndex.clamp(0, _items.length), item);
    // Re-key so the emitted order keys stay consistent with the sequence, the
    // way the real core's fractional indices do.
    for (var i = 0; i < _items.length; i++) {
      _items[i].order = _key(i);
    }
    _emit();
  }

  @override
  Future<void> removeItem(String itemId) async {
    edits.add('removeItem($itemId)');
    _items.removeWhere((i) => i.id == itemId);
    _emit();
  }

  @override
  Future<void> dropIfBlank(String itemId) async {
    // What the real core does, in miniature: hidden while blank, so a peer's
    // text arriving later brings it back.
    edits.add('dropIfBlank($itemId)');
    if (_find(itemId).text.trim().isEmpty) {
      _items.removeWhere((i) => i.id == itemId);
    }
    _emit();
  }

  // -- attachments: live at once, as in a note that does not sync ----------

  final List<AttachmentView> _attachments = [];
  final Map<String, Uint8List> _bytes = {};
  final Map<String, Uint8List> _thumbnails = {};

  /// Imports that stay pending, for a test of what a screen shows while an
  /// upload waits. Pending imports are not published until [publishPending].
  bool holdImports = false;
  final List<AttachmentView> _pending = [];

  /// What an import throws, for a test of a save the core refuses — a sound
  /// file over its 50 MB, say. Null imports as this fake otherwise does.
  Object? refuseAttachment;

  @override
  Future<AttachmentView> importAttachment(
    String name,
    Uint8List bytes, {
    Uint8List? thumbnail,
    int? durationMs,
  }) async {
    if (refuseAttachment case final refusal?) throw refusal;
    edits.add('importAttachment($name)');
    final image =
        bytes.length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 ||
        bytes.length >= 4 && bytes[0] == 0x89 && bytes[1] == 0x50;
    final view = AttachmentView(
      id: 'attachment-${_counter++}',
      kind: image ? AttachmentKind.image : AttachmentKind.audio,
      name: name,
      mime: image ? 'image/png' : 'audio/mpeg',
      size: bytes.length,
      durationMs: durationMs,
      thumbnailWidth: thumbnail == null ? null : 64,
      thumbnailHeight: thumbnail == null ? null : 64,
      pending: holdImports,
    );
    _bytes[view.id] = bytes;
    if (thumbnail != null) _thumbnails[view.id] = thumbnail;
    if (holdImports) {
      _pending.add(view);
    } else {
      _attachments.add(view);
      _emit();
    }
    return view;
  }

  @override
  Future<AttachmentView> importDocument(
    String name,
    Uint8List bytes, {
    Uint8List? thumbnail,
    int? pages,
  }) async {
    final view = AttachmentView(
      id: 'attachment-${_counter++}',
      kind: AttachmentKind.document,
      name: name,
      mime: 'application/pdf',
      size: bytes.length,
      pages: pages,
      thumbnailWidth: thumbnail == null ? null : 64,
      thumbnailHeight: thumbnail == null ? null : 64,
    );
    _bytes[view.id] = bytes;
    if (thumbnail != null) _thumbnails[view.id] = thumbnail;
    _attachments.add(view);
    _emit();
    return view;
  }

  /// Publish every held import, as the queue does once they are uploaded.
  void publishPending() {
    for (final view in _pending) {
      _attachments.add(_copy(view, pending: false));
    }
    _pending.clear();
    _emit();
  }

  /// A file lands as an empty attachment: the fake has no disk to read one
  /// from, but a save that succeeds is still a save a screen can finish.
  @override
  Future<AttachmentView> importAttachmentFile(
    String path,
    String name, {
    Uint8List? thumbnail,
    int? durationMs,
  }) => importAttachment(
    name,
    Uint8List(0),
    thumbnail: thumbnail,
    durationMs: durationMs,
  );

  @override
  Future<List<AttachmentView>> pendingAttachments() async =>
      List.unmodifiable(_pending);

  @override
  Future<Uint8List?> readAttachment(
    String id, {
    bool thumbnail = false,
  }) async => thumbnail ? _thumbnails[id] : _bytes[id];

  @override
  Future<void> removeAttachment(String id) async {
    edits.add('removeAttachment($id)');
    _attachments.removeWhere((a) => a.id == id);
    _pending.removeWhere((a) => a.id == id);
    _bytes.remove(id);
    _thumbnails.remove(id);
    _emit();
  }

  @override
  Future<void> moveAttachment(String id, int toIndex) async {
    edits.add('moveAttachment($id, $toIndex)');
    final index = _attachments.indexWhere((a) => a.id == id);
    if (index < 0) return;
    final moved = _attachments.removeAt(index);
    _attachments.insert(toIndex.clamp(0, _attachments.length), moved);
    _emit();
  }

  @override
  Future<void> describeAttachment(String id, String description) async {
    edits.add('describeAttachment($id, $description)');
    final index = _attachments.indexWhere((a) => a.id == id);
    if (index < 0) return;
    _attachments[index] = _copy(_attachments[index], description: description);
    _emit();
  }

  static AttachmentView _copy(
    AttachmentView a, {
    bool? pending,
    String? description,
  }) => AttachmentView(
    id: a.id,
    kind: a.kind,
    name: a.name,
    mime: a.mime,
    size: a.size,
    width: a.width,
    height: a.height,
    durationMs: a.durationMs,
    pages: a.pages,
    description: description ?? a.description,
    thumbnailWidth: a.thumbnailWidth,
    thumbnailHeight: a.thumbnailHeight,
    pending: pending ?? a.pending,
  );

  @override
  Stream<SyncStatus> watchSync() async* {
    yield _status;
    yield* _sync.stream;
  }

  /// Say what the engine would say. Tests use it to put the screen in a state
  /// the real core would take a network outage to reach.
  void pushStatus(SyncStatus status) {
    _status = status;
    _sync.add(status);
  }

  /// How many times the screen has let go of this note. Every open hands out a
  /// handle, and a handle never let go of leaves a Rust task per visit.
  int disposals = 0;

  @override
  Future<void> dispose() async {
    // A handle shares this note with every later open, so the library closes
    // the streams, not whichever handle happens to be let go of.
    disposals++;
  }

  /// Closes what [FakeNoteLibrary] shares with every handle to this note.
  Future<void> closeStreams() async {
    await _controller.close();
    await _sync.close();
  }

  /// Push a view the screen did not ask for, as a remote edit from the relay
  /// would. Tests use it to prove the screen really does render from the stream.
  ///
  /// The revision is bumped unless the test names one, because a view at an old
  /// revision is an echo the screen ignores — and a test that wants to prove
  /// that passes [rev] explicitly.
  void pushRemote(NoteView view, {int? rev}) {
    _rev = rev ?? _rev + 1;
    _view = _at(view, _rev);
    _controller.add(_view);
  }

  /// The view published, with the revision it is at.
  NoteView _emit() {
    _rev++;
    _view = NoteView(
      rev: _rev,
      kind: _kind,
      title: _title,
      body: _body,
      items: [
        for (final i in _items)
          ItemView(
            id: i.id,
            text: i.text,
            checked: i.checked,
            order: i.order,
            heading: i.heading,
          ),
      ],
      tables: _placedTables(),
      attachments: List.unmodifiable(_attachments),
    );
    _controller.add(_view);
    return _view;
  }

  static NoteView _at(NoteView v, int rev) => NoteView(
    rev: rev,
    kind: v.kind,
    title: v.title,
    body: v.body,
    colour: v.colour,
    colourSet: v.colourSet,
    items: v.items,
    tables: v.tables,
    attachments: v.attachments,
  );

  _Item _find(String id) => _items.firstWhere(
    (i) => i.id == id,
    orElse: () => throw UnknownItemException(id),
  );

  String _nextId() => 'item-${_counter++}';

  String _appendKey() => _key(_items.length);

  /// Zero-padded so string comparison matches numeric order, as the real
  /// fractional index keys do.
  String _key(int i) => i.toString().padLeft(4, '0');
}

/// [text]'s one splice from [base], replayed at the same place in [current].
///
/// A miniature of the core's `text::rebase`, enough for the short lines a
/// widget test types: where the splice starts in the base is where it starts
/// in the current text, provided the change before it is an append.
String _replay(String base, String text, String current) {
  if (base == current) return text;
  final at = _commonPrefix(base, text);
  final tail = _commonSuffix(base, text, at);
  final inserted = text.substring(at, text.length - tail);
  final ahead = _commonPrefix(base, current);
  final start = ahead >= at ? at : ahead;
  return current.substring(0, start) + inserted + current.substring(start);
}

int _commonPrefix(String a, String b) {
  var i = 0;
  while (i < a.length && i < b.length && a.codeUnitAt(i) == b.codeUnitAt(i)) {
    i++;
  }
  return i;
}

int _commonSuffix(String a, String b, int prefix) {
  var i = 0;
  while (i < a.length - prefix &&
      i < b.length - prefix &&
      a.codeUnitAt(a.length - 1 - i) == b.codeUnitAt(b.length - 1 - i)) {
    i++;
  }
  return i;
}

/// A task line or a section heading, as the core reads them on the way into a
/// checklist: `(text, checked, heading)`.
(String, bool, bool) _parseTaskLine(String line) {
  final heading = RegExp(r'^\s*#+\s+(.*)$').firstMatch(line);
  if (heading != null) return (heading.group(1)!.trim(), false, true);
  final match = RegExp(
    r'^\s*(?:[-*+]\s+)?\[([ xX])\](?:\s(.*))?$',
  ).firstMatch(line);
  if (match == null) return (line, false, false);
  return (
    (match.group(2) ?? '').trim(),
    match.group(1)!.toLowerCase() == 'x',
    false,
  );
}

class _Item {
  _Item({required this.id, required this.text, required this.order});

  final String id;
  String text;
  bool checked = false;
  String order;
  bool heading = false;
}
