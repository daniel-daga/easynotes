/// Tables in a note, as the screen draws them and the text around them is
/// typed ([ADR 0042](../../docs/decisions.md#adr-0042)).
library;

import 'package:easynotes/core/note_view.dart';
import 'package:easynotes/ui/live_text.dart';
import 'package:easynotes/ui/note_body.dart';
import 'package:easynotes/ui/note_screen.dart';
import 'package:easynotes/ui/note_table.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_note_core.dart';
import 'support/fake_note_library.dart';

const _at = '\uFFFC';

TableView _table(String id, int? at, [List<List<String>>? cells]) => TableView(
  id: id,
  at: at,
  rows: const ['r'],
  columns: const ['c'],
  cells:
      cells ??
      [
        ['cell of $id'],
      ],
);

/// Views as another device's edits make them: [body] with a table at each
/// placeholder in it, called [ids] in order, and [loose] at the end.
NoteView _view(
  String body, {
  List<String> ids = const ['a'],
  List<String> loose = const [],
  NoteKind kind = NoteKind.text,
  List<ItemView> items = const [],
}) {
  final chars = body.runes.toList();
  final places = [
    for (final (i, char) in chars.indexed)
      if (char == tableAnchor) i,
  ];
  return NoteView(
    title: '',
    kind: kind,
    body: body,
    items: items,
    tables: [
      for (final (i, id) in ids.indexed) _table(id, places[i]),
      for (final id in loose) _table(id, null),
    ],
  );
}

Future<void> _pump(WidgetTester tester, FakeNoteCore core) async {
  await tester.pumpWidget(
    MaterialApp(
      home: NoteScreen(
        core: core,
        storage: FakeStorageHealth(),
        noteId: 'note',
        invites: FakeNoteLibrary()..setUpSharing(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _field(String? above) =>
    find.byKey(Key(above == null ? 'body-text' : 'body-text:$above'));

TextEditingController _text(WidgetTester tester, [String? above]) =>
    tester.widget<TextField>(_field(above)).controller!;

bool _focused(WidgetTester tester, [String? above]) =>
    tester.widget<TextField>(_field(above)).focusNode!.hasFocus;

void main() {
  group('taking a body apart', () {
    test('every part is there and they make the body again', () {
      for (final (body, texts) in [
        ('', ['']),
        ('no table', ['no table']),
        (_at, ['', '']),
        ('one\n$_at\ntwo', ['one', 'two']),
        ('one\n\n$_at\n\ntwo\n', ['one\n', '\ntwo\n']),
        ('one${_at}two', ['one', 'two']),
        ('$_at\n$_at', ['', '', '']),
        ('$_at$_at\n', ['', '', '']),
        ('\n$_at\n\n$_at\n', ['', '', '']),
        ('🎉\n$_at\n🎉🎉\n$_at\n🎉', ['🎉', '🎉🎉', '🎉']),
      ]) {
        final count = _at.allMatches(body).length;
        final ids = [for (var i = 0; i < count; i++) 'table-$i'];
        final parts = splitBody(body, _view(body, ids: ids).tables);
        expect([for (final part in parts) part.text], texts, reason: body);
        expect([for (final part in parts) part.table], [null, ...ids]);
        expect(
          [for (final part in parts) '${part.gap}${part.text}'].join(),
          body,
        );
      }
    });

    test('a placeholder that is nobody\'s table is a character', () {
      expect(splitBody('a$_at\n$_at', [_table('t', 3)]), [
        (table: null, gap: '', text: 'a$_at'),
        (table: 't', gap: '\n$_at', text: ''),
      ]);
      // Nor is one drawn where the core did not put it.
      expect(splitBody('abc', [_table('t', 1), _table('u', 9)]), [
        (table: null, gap: '', text: 'abc'),
      ]);
    });
  });

  testWidgets('a table stands between the text above and below it', (
    tester,
  ) async {
    final core = FakeNoteCore(kind: NoteKind.text, body: 'above\nbelow');
    await core.insertTable(6, [
      ['milk', '2'],
      ['bread', ''],
    ]);
    await _pump(tester, core);

    expect(_text(tester).text, 'above');
    expect(_text(tester, 'table-0').text, 'below');
    final table = tester.getRect(find.byType(NoteTable));
    expect(tester.getRect(_field(null)).bottom, lessThanOrEqualTo(table.top));
    expect(
      tester.getRect(_field('table-0')).top,
      greaterThanOrEqualTo(table.bottom),
    );
    expect(
      tester.getCenter(find.text('milk')).dy,
      tester.getCenter(find.text('2')).dy,
    );
    expect(find.textContaining(_at), findsNothing);
    expect(core.edits, isEmpty, reason: 'looking is not editing');
  });

  testWidgets('typing on either side is one splice in the whole body', (
    tester,
  ) async {
    final core = FakeNoteCore(kind: NoteKind.text, body: '🎉\nbelow');
    await core.insertTable(2, [
      ['x'],
    ]);
    await _pump(tester, core);

    await tester.enterText(_field('table-0'), 'below it');
    await tester.pumpAndSettle();
    await tester.enterText(_field(null), '🎉🎉');
    await tester.pumpAndSettle();

    expect(core.edits, [
      'editBodySplice(9, 0,  it)',
      'editBodySplice(1, 0, 🎉)',
    ]);
    expect(core.current.body, '🎉🎉\n$_at\nbelow it');
  });

  testWidgets('words typed beside a table get a line of their own', (
    tester,
  ) async {
    final core = FakeNoteCore(kind: NoteKind.text);
    await core.insertTable(0, [
      ['x'],
    ]);
    await _pump(tester, core);
    expect(core.current.body, _at);

    await tester.enterText(_field(null), 'a');
    await tester.pumpAndSettle();
    await tester.enterText(_field('table-0'), 'b');
    await tester.pumpAndSettle();
    expect(core.current.body, 'a\n$_at\nb');
    expect(_text(tester).text, 'a');
    expect(_text(tester, 'table-0').text, 'b');

    // The breaks stay when the words go, and are still not drawn.
    await tester.enterText(_field(null), '');
    await tester.pumpAndSettle();
    expect(core.current.body, '\n$_at\nb');
    expect(_text(tester).text, '');
  });

  testWidgets('a remote edit moves only the text it is in', (tester) async {
    final core = FakeNoteCore(kind: NoteKind.text);
    core.pushRemote(_view('above\n$_at\nbelow'));
    await _pump(tester, core);
    await tester.tap(_field('a'));
    await tester.pumpAndSettle();
    _text(tester, 'a').selection = const TextSelection.collapsed(offset: 3);

    core.pushRemote(_view('well above\n$_at\nright below'));
    await tester.pumpAndSettle();

    expect(_text(tester).text, 'well above');
    expect(_text(tester, 'a').text, 'right below');
    expect(_text(tester, 'a').selection.extentOffset, 9);
    expect(_focused(tester, 'a'), isTrue);
    expect(core.edits, isEmpty);
  });

  testWidgets('line breaks somebody else put around a table are kept', (
    tester,
  ) async {
    final core = FakeNoteCore(kind: NoteKind.text);
    core.pushRemote(_view('one${_at}two'));
    await _pump(tester, core);

    // Nothing on the screen changes, and what is sent next still has to be
    // the whole body.
    await core.editBody('', 'one\n$_at\ntwo');
    core.pushRemote(_view('one\n$_at\ntwo'));
    await tester.pumpAndSettle();
    core.edits.clear();
    await tester.enterText(_field('a'), 'two!');
    await tester.pumpAndSettle();
    expect(core.edits, ['editBodySplice(9, 0, !)']);
  });

  testWidgets('a remote edit waits for a pause, in whichever text it is', (
    tester,
  ) async {
    final core = FakeNoteCore(kind: NoteKind.text);
    core.pushRemote(_view('above\n$_at\nbelow'));
    await _pump(tester, core);
    // What the fake core itself has, so that a send lands on it.
    await core.editBody('', 'above\n$_at\nbelow');
    core.pushRemote(_view('above\n$_at\nbelow'));
    await tester.pumpAndSettle();

    await tester.enterText(_field(null), 'above!');
    core.pushRemote(_view('above!\n$_at\nbelow?'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(_text(tester, 'a').text, 'below');

    await tester.pump(typingGrace);
    await tester.pumpAndSettle();
    expect(_text(tester, 'a').text, 'below?');
    expect(_text(tester).text, 'above!');
  });

  group('when a table comes or goes, the caret stays with its words', () {
    testWidgets('one is put into the text being read', (tester) async {
      final core = FakeNoteCore(kind: NoteKind.text);
      core.pushRemote(_view('one\ntwo', ids: []));
      await _pump(tester, core);
      await tester.tap(_field(null));
      await tester.pumpAndSettle();
      _text(tester).selection = const TextSelection.collapsed(offset: 6);

      core.pushRemote(_view('one\n$_at\ntwo'));
      await tester.pumpAndSettle();

      expect(_text(tester).text, 'one');
      expect(_text(tester, 'a').text, 'two');
      expect(_focused(tester), isFalse);
      expect(_focused(tester, 'a'), isTrue);
      expect(
        _text(tester, 'a').selection,
        const TextSelection.collapsed(offset: 2),
      );
      expect(tester.testTextInput.isVisible, isTrue);
    });

    testWidgets('the one above it is taken out', (tester) async {
      final core = FakeNoteCore(kind: NoteKind.text);
      core.pushRemote(_view('one\n$_at\ntwo'));
      await _pump(tester, core);
      await tester.tap(_field('a'));
      await tester.pumpAndSettle();
      _text(tester, 'a').selection = const TextSelection.collapsed(offset: 2);

      core.pushRemote(_view('one\ntwo', ids: []));
      await tester.pumpAndSettle();

      expect(find.byType(NoteTable), findsNothing);
      expect(_text(tester).text, 'one\ntwo');
      expect(_focused(tester), isTrue);
      expect(_text(tester).selection, const TextSelection.collapsed(offset: 6));
      expect(tester.testTextInput.isVisible, isTrue);
    });

    testWidgets('a place in the text waits for a pause, cells do not', (
      tester,
    ) async {
      final core = FakeNoteCore(kind: NoteKind.text, body: 'one\ntwo');
      await core.insertTable(4, [
        ['old'],
      ]);
      await _pump(tester, core);
      await tester.enterText(_field('table-0'), 'two!');
      await tester.pump();

      final body = 'one\n$_at\n$_at\ntwo!';
      core.pushRemote(
        NoteView(
          title: '',
          kind: NoteKind.text,
          items: const [],
          body: body,
          tables: [
            _table('table-0', 4, [
              ['new'],
            ]),
            _table('b', 6),
          ],
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('new'), findsOneWidget);
      expect(find.text('cell of b'), findsNothing);
      expect(_text(tester, 'table-0').text, 'two!');

      await tester.pump(typingGrace);
      await tester.pumpAndSettle();
      expect(find.text('cell of b'), findsOneWidget);
      expect(_text(tester, 'table-0').text, '');
      expect(_text(tester, 'b').text, 'two!');
      expect(_focused(tester, 'b'), isTrue);
    });
  });

  testWidgets('a table without a place is drawn under the text or the items', (
    tester,
  ) async {
    final core = FakeNoteCore(kind: NoteKind.text);
    core.pushRemote(_view('words', ids: [], loose: ['a']));
    await _pump(tester, core);
    expect(
      tester.getTopLeft(find.text('cell of a')).dy,
      greaterThan(tester.getBottomLeft(_field(null)).dy),
    );

    core.pushRemote(
      _view(
        '',
        ids: [],
        loose: ['a'],
        kind: NoteKind.checklist,
        items: const [
          ItemView(id: 'i', text: 'milk', checked: false, order: '0'),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(_field(null), findsNothing);
    expect(
      tester.getTopLeft(find.text('cell of a')).dy,
      greaterThan(tester.getBottomLeft(find.text('milk')).dy),
    );
  });

  testWidgets('a tap below everything is a tap at the end of the text', (
    tester,
  ) async {
    final core = FakeNoteCore(kind: NoteKind.text);
    core.pushRemote(_view('one\n$_at\ntwo'));
    await _pump(tester, core);
    await tester.tap(find.byKey(const Key('below-body')));
    await tester.pumpAndSettle();
    expect(_focused(tester, 'a'), isTrue);
    expect(_text(tester, 'a').selection.extentOffset, 3);
  });

  testWidgets('a wide table scrolls by itself, a long one with the note', (
    tester,
  ) async {
    final core = FakeNoteCore(kind: NoteKind.text, body: 'above\nbelow');
    await core.insertTable(6, [
      for (var row = 0; row < 40; row++)
        [for (var column = 0; column < 20; column++) 'cell $row.$column'],
    ]);
    await _pump(tester, core);
    expect(tester.takeException(), isNull);
    final above = tester.getTopLeft(_field(null));

    await tester.drag(find.text('cell 1.1'), const Offset(-300, 0));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('cell 1.1')).dx, lessThan(0));
    expect(tester.getTopLeft(_field(null)), above);

    await tester.drag(find.text('cell 5.5'), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('cell 5.5')).dy, lessThan(above.dy));
  });

  testWidgets('typing beside a table does not build its cells again', (
    tester,
  ) async {
    final core = FakeNoteCore(kind: NoteKind.text, body: 'above\nbelow');
    await core.insertTable(6, [
      ['cell'],
    ]);
    await _pump(tester, core);
    final before = tester.widget(find.text('cell'));
    await tester.enterText(_field(null), 'above!');
    await tester.pumpAndSettle();
    expect(tester.widget(find.text('cell')), same(before));
  });

  testWidgets('a screen reader is told it is a table', (tester) async {
    final semantics = tester.ensureSemantics();
    final core = FakeNoteCore(kind: NoteKind.text);
    core.pushRemote(_view('one\n$_at\ntwo'));
    await _pump(tester, core);
    var roles = <SemanticsRole>[];
    SemanticsNode? node = tester.getSemantics(find.text('cell of a'));
    for (; node != null; node = node.parent) {
      roles.add(node.role);
    }
    expect(
      roles,
      containsAllInOrder([
        SemanticsRole.cell,
        SemanticsRole.row,
        SemanticsRole.table,
      ]),
    );
    semantics.dispose();
  });

  testWidgets('the only table is taken out while somebody types', (
    tester,
  ) async {
    final core = FakeNoteCore(kind: NoteKind.text);
    core.pushRemote(_view('one\n$_at\ntwo'));
    await _pump(tester, core);
    await core.editBody('', 'one\n$_at\ntwo');
    core.pushRemote(_view('one\n$_at\ntwo'));
    await tester.pumpAndSettle();
    await tester.enterText(_field('a'), 'two!');

    // No table in the view, and still two fields until the pause.
    core.pushRemote(_view('one\ntwo!', ids: []));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
    expect(_text(tester, 'a').text, 'two!');

    await tester.pump(typingGrace);
    await tester.pumpAndSettle();
    expect(_text(tester).text, 'one\ntwo!');
    expect(_focused(tester), isTrue);
    expect(_text(tester).selection.extentOffset, 8);
  });
}
