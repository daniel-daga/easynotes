/// Making, filling in and rearranging a table in a note
/// ([ADR 0042](../../docs/decisions.md#adr-0042)).
library;

import 'dart:async';

import 'package:easynotes/core/note_view.dart';
import 'package:easynotes/ui/note_screen.dart';
import 'package:easynotes/ui/note_table.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_note_core.dart';
import 'support/fake_note_library.dart';

const _at = '\uFFFC';
const _id = 'table-0';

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

/// A note that says "above" and "below" with a table of [cells] between.
Future<FakeNoteCore> _open(
  WidgetTester tester, [
  List<List<String>> cells = const [
    ['item', 'amount'],
    ['milk', '2'],
  ],
]) async {
  final core = FakeNoteCore(kind: NoteKind.text, body: 'above\nbelow');
  await core.insertTable(6, cells);
  await _pump(tester, core);
  return core;
}

final _cell = find.byKey(const Key('cell-text'));

Finder _body(String? above) =>
    find.byKey(Key(above == null ? 'body-text' : 'body-text:$above'));

TextEditingController _text(WidgetTester tester, Finder field) =>
    tester.widget<TextField>(field).controller!;

bool _focused(WidgetTester tester, Finder field) =>
    tester.widget<TextField>(field).focusNode!.hasFocus;

Future<void> _tap(WidgetTester tester, Finder what) async {
  await tester.tap(what);
  await tester.pumpAndSettle();
}

Future<void> _press(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  bool shift = false,
}) async {
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(key);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.pumpAndSettle();
}

/// Choose [what] from the menu of the row or the column being edited.
Future<void> _choose(WidgetTester tester, String axis, String what) async {
  await _tap(tester, find.byKey(Key('$axis-handle')));
  await _tap(tester, find.text(what));
}

List<List<String>> _cells(FakeNoteCore core) =>
    core.current.tables.single.cells;

void main() {
  testWidgets('a tapped cell becomes a field, and what is typed is sent', (
    tester,
  ) async {
    final core = await _open(tester);
    expect(_cell, findsNothing);
    final before = tester.getRect(find.byType(Table));

    await _tap(tester, find.text('milk'));
    expect(_cell, findsOneWidget);
    expect(_text(tester, _cell).text, 'milk');
    expect(tester.testTextInput.isVisible, isTrue);
    expect(
      tester.getRect(find.byType(Table)),
      before,
      reason: 'nothing moves under the finger',
    );
    expect(core.edits, isEmpty);

    await tester.enterText(_cell, 'oat milk');
    await tester.pumpAndSettle();
    expect(core.edits, ['editCell(row-1, column-0, milk -> oat milk)']);

    await _tap(tester, find.text('amount'));
    expect(find.text('oat milk'), findsOneWidget);
    expect(_text(tester, _cell).text, 'amount');
  });

  testWidgets('the caret goes where the tap was', (tester) async {
    await _open(tester);
    await tester.tapAt(
      tester.getTopLeft(find.text('milk')) + const Offset(1, 5),
    );
    await tester.pumpAndSettle();
    expect(_text(tester, _cell).selection.extentOffset, 0);
    await tester.tapAt(
      tester.getTopRight(find.text('amount')) + const Offset(-1, 5),
    );
    await tester.pumpAndSettle();
    expect(_text(tester, _cell).selection.extentOffset, 6);
  });

  testWidgets('Tab and Enter go on, Shift and Tab back, the keyboard stays', (
    tester,
  ) async {
    final core = await _open(tester);
    await _tap(tester, find.text('item'));
    tester.testTextInput.log.clear();

    await _press(tester, LogicalKeyboardKey.tab);
    expect(_text(tester, _cell).text, 'amount');
    await _press(tester, LogicalKeyboardKey.enter);
    expect(_text(tester, _cell).text, 'milk');
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pumpAndSettle();
    expect(_text(tester, _cell).text, '2');
    await _press(tester, LogicalKeyboardKey.tab, shift: true);
    expect(_text(tester, _cell).text, 'milk');
    expect(_focused(tester, _cell), isTrue);

    expect(
      tester.testTextInput.log.map((call) => call.method),
      isNot(contains('TextInput.hide')),
    );
    expect(core.edits, isEmpty, reason: 'going through it is not editing');

    await _press(tester, LogicalKeyboardKey.escape);
    expect(_cell, findsNothing);
  });

  testWidgets('Shift and Enter break the line', (tester) async {
    final core = await _open(tester);
    await _tap(tester, find.text('milk'));
    _text(tester, _cell).selection = const TextSelection.collapsed(offset: 2);
    await _press(tester, LogicalKeyboardKey.enter, shift: true);
    expect(_cells(core)[1][0], 'mi\nlk');
    expect(_text(tester, _cell).selection.extentOffset, 3);
  });

  testWidgets('Tab after the last cell makes a row, typed in at once', (
    tester,
  ) async {
    final core = await _open(tester);
    await _tap(tester, find.text('2'));
    // The core takes its time, and the person does not.
    final answer = Completer<void>();
    core.tableEditsWaitFor = answer.future;
    await _press(tester, LogicalKeyboardKey.tab);
    expect(_text(tester, _cell).text, '');
    await tester.enterText(_cell, 'b');
    await tester.enterText(_cell, 'bread');
    await _press(tester, LogicalKeyboardKey.tab);
    await tester.enterText(_cell, '1');
    // Nor does the next row wait for this one.
    await _press(tester, LogicalKeyboardKey.tab);
    await tester.enterText(_cell, 'eggs');
    expect(core.edits, isEmpty);

    answer.complete();
    await tester.pumpAndSettle();
    expect(core.edits.first, 'insertTableLine($_id, row, 2)');
    expect(core.edits, contains('insertTableLine($_id, row, 3)'));
    expect(core.edits.where((e) => e.startsWith('insert')), hasLength(2));
    expect(_cells(core), [
      ['item', 'amount'],
      ['milk', '2'],
      ['bread', '1'],
      ['eggs', ''],
    ]);
    expect(_text(tester, _cell).text, 'eggs');
    expect(_focused(tester, _cell), isTrue);
    expect(find.text('bread'), findsOneWidget);
  });

  testWidgets('a full table gets no further row', (tester) async {
    final core = await _open(tester, [
      for (var i = 0; i < TableView.maxRows; i++) ['$i'],
    ]);
    await tester.ensureVisible(find.text('99'));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('99'));
    await _press(tester, LogicalKeyboardKey.tab);
    expect(core.edits, isEmpty);
    expect(find.text('A table can have up to 100 rows.'), findsOneWidget);
    expect(_text(tester, _cell).text, '99');
  });

  group('while somebody else edits it too', () {
    testWidgets('their words arrive in the cell and the caret stays', (
      tester,
    ) async {
      final core = await _open(tester);
      await _tap(tester, find.text('milk'));
      _text(tester, _cell).selection = const TextSelection.collapsed(offset: 4);
      await core.editCell(_id, 'row-1', 'column-0', 'milk', 'oat milk');
      await tester.pumpAndSettle();
      expect(_text(tester, _cell).text, 'oat milk');
      expect(_text(tester, _cell).selection.extentOffset, 8);

      core.edits.clear();
      await tester.enterText(_cell, 'oat milk!');
      await tester.pumpAndSettle();
      expect(core.edits, ['editCell(row-1, column-0, oat milk -> oat milk!)']);
    });

    testWidgets('what is on its way is not wound back', (tester) async {
      final core = await _open(tester);
      await _tap(tester, find.text('milk'));
      final answer = Completer<void>();
      core.tableEditsWaitFor = answer.future;
      await tester.enterText(_cell, 'milk a');
      await tester.enterText(_cell, 'milk ab');
      core.changeTable(
        _id,
        (table) => TableView(
          id: table.id,
          at: table.at,
          rows: table.rows,
          columns: table.columns,
          cells: const [
            ['item', 'amount'],
            ['milk!', '2'],
          ],
        ),
      );
      await _press(tester, LogicalKeyboardKey.tab);
      expect(find.text('milk ab'), findsOneWidget);

      answer.complete();
      await tester.pumpAndSettle();
      expect(_cells(core)[1][0], 'milk ab!');
      expect(find.text('milk ab!'), findsOneWidget);
    });

    testWidgets('a row removed under the caret takes the field with it', (
      tester,
    ) async {
      final core = await _open(tester);
      await _tap(tester, find.text('milk'));
      final answer = Completer<void>();
      core.tableEditsWaitFor = answer.future;
      await tester.enterText(_cell, 'milk!');
      await core.removeTableLine(_id, TableAxis.row, 'row-1');
      await tester.pumpAndSettle();
      expect(_cell, findsNothing);
      answer.complete();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(_cells(core), [
        ['item', 'amount'],
      ]);
    });

    testWidgets('a row put above keeps the caret in its cell', (tester) async {
      final core = await _open(tester);
      await _tap(tester, find.text('milk'));
      tester.testTextInput.log.clear();
      await core.insertTableLine(_id, TableAxis.row, 0);
      await core.moveTableLine(_id, TableAxis.column, 'column-0', 1);
      await tester.pumpAndSettle();
      expect(_text(tester, _cell).text, 'milk');
      expect(_focused(tester, _cell), isTrue);
      expect(
        tester.testTextInput.log.map((call) => call.method),
        isNot(contains('TextInput.hide')),
      );
    });
  });

  group('rows and columns', () {
    testWidgets('are added, moved and deleted from their handles', (
      tester,
    ) async {
      final core = await _open(tester);
      expect(find.byKey(const Key('row-handle')), findsNothing);
      await _tap(tester, find.text('milk'));

      await _choose(tester, 'row', 'Insert row above');
      await _choose(tester, 'column', 'Insert column right');
      expect(_cells(core), [
        ['item', '', 'amount'],
        ['', '', ''],
        ['milk', '', '2'],
      ]);
      expect(_text(tester, _cell).text, 'milk');
      expect(_focused(tester, _cell), isTrue);

      await _choose(tester, 'row', 'Move row up');
      await _choose(tester, 'column', 'Move column right');
      expect(_cells(core), [
        ['', 'item', 'amount'],
        ['', 'milk', '2'],
        ['', '', ''],
      ]);

      // Words are asked about, and blanks are not.
      await _choose(tester, 'column', 'Delete column');
      expect(_cells(core).first, hasLength(3));
      await _tap(tester, find.text('Cancel'));
      expect(_cells(core).first, hasLength(3));
      expect(_focused(tester, _cell), isTrue);
      await _choose(tester, 'column', 'Delete column');
      await _tap(tester, find.byKey(const Key('confirm-delete-in-table')));
      expect(_cells(core), [
        ['', 'amount'],
        ['', '2'],
        ['', ''],
      ]);
      expect(_cell, findsNothing);
      await tester.tapAt(
        tester.getBottomLeft(find.byType(Table)) + const Offset(20, -10),
      );
      await tester.pumpAndSettle();
      await _choose(tester, 'row', 'Delete row');
      expect(_cells(core), [
        ['', 'amount'],
        ['', '2'],
      ]);
    });

    testWidgets('the first cannot go up, nor the last down', (tester) async {
      final core = await _open(tester);
      await _tap(tester, find.text('item'));
      core.edits.clear();
      await _choose(tester, 'row', 'Move row up');
      expect(find.text('Move row up'), findsOneWidget, reason: 'greyed out');
      expect(core.edits, isEmpty);
    });

    testWidgets('are dragged by their handles', (tester) async {
      final core = await _open(tester, [
        ['a', 'b', 'c'],
        ['d', 'e', 'f'],
        ['g', 'h', 'i'],
      ]);
      await _tap(tester, find.text('a'));
      Future<void> drag(String axis, String to) async {
        final handle = tester.getCenter(find.byKey(Key('$axis-handle')));
        final gesture = await tester.startGesture(handle);
        final end = tester.getCenter(find.text(to));
        final by = axis == 'row'
            ? Offset(0, end.dy + 8 - handle.dy)
            : Offset(end.dx + 8 - handle.dx, 0);
        await gesture.moveBy(by / 2);
        await gesture.moveBy(by / 2);
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
      }

      await drag('row', 'g');
      expect(core.edits, ['moveTableLine($_id, row, row-0, 2)']);
      await drag('column', 'e');
      expect(core.edits.last, 'moveTableLine($_id, column, column-0, 1)');
      expect(_cells(core), [
        ['e', 'd', 'f'],
        ['h', 'g', 'i'],
        ['b', 'a', 'c'],
      ]);
      expect(_text(tester, _cell).text, 'a');
      core.edits.clear();
      await tester.drag(
        find.byKey(const Key('row-handle')),
        const Offset(0, 25),
      );
      await tester.pumpAndSettle();
      expect(core.edits, isEmpty, reason: 'dropped where it was');
    });

    testWidgets('are reached from the keyboard', (tester) async {
      final core = await _open(tester);
      await _tap(tester, find.text('milk'));
      await _press(tester, LogicalKeyboardKey.contextMenu);
      expect(find.text('Insert row above'), findsOneWidget);
      expect(find.text('Insert column left'), findsOneWidget);
      await _press(tester, LogicalKeyboardKey.escape);
      expect(find.text('Insert row above'), findsNothing);
      expect(_focused(tester, _cell), isTrue);
      expect(core.edits, isEmpty);
    });

    testWidgets('the row\'s handle stays on the screen', (tester) async {
      await _open(tester, [
        [for (var i = 0; i < 20; i++) 'column number $i'],
      ]);
      await _tap(tester, find.text('column number 0'));
      for (var i = 0; i < 12; i++) {
        await _press(tester, LogicalKeyboardKey.tab);
      }
      expect(_text(tester, _cell).text, 'column number 12');
      final screen = tester.getRect(find.byType(NoteTable));
      final field = tester.getRect(_cell);
      expect(field.left, greaterThanOrEqualTo(screen.left));
      expect(field.right, lessThanOrEqualTo(screen.right));
      final handle = find.byKey(const Key('row-handle'));
      expect(tester.getRect(handle).left, screen.left);
      await _tap(tester, handle);
      expect(find.text('Insert row below'), findsOneWidget);
    });
  });

  group('the whole table', () {
    testWidgets('becomes text', (tester) async {
      final core = await _open(tester);
      await _tap(tester, find.text('milk'));
      await _choose(tester, 'row', 'Turn table into text');
      expect(core.current.tables, isEmpty);
      expect(_text(tester, _body(null)).text, core.current.body);
      expect(core.current.body, startsWith('above\nitem'));
      expect(core.current.body, endsWith('\nbelow'));
    });

    testWidgets('is deleted, after a question', (tester) async {
      final core = await _open(tester);
      await _tap(tester, find.text('milk'));
      await _choose(tester, 'column', 'Delete table');
      expect(core.current.tables, hasLength(1));
      await _tap(tester, find.byKey(const Key('confirm-delete-in-table')));
      expect(core.current.tables, isEmpty);
      expect(_text(tester, _body(null)).text, 'above\nbelow');
    });

    testWidgets('is edited under a list too, and stays a table there', (
      tester,
    ) async {
      final core = await _open(tester);
      await core.setKind(NoteKind.checklist);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('add-table')), findsNothing);
      await _tap(tester, find.text('milk'));
      await tester.enterText(_cell, 'oats');
      await tester.pumpAndSettle();
      expect(_cells(core)[1][0], 'oats');
      await _tap(tester, find.byKey(const Key('row-handle')));
      expect(find.text('Delete table'), findsOneWidget);
      expect(find.text('Turn table into text'), findsNothing);
    });
  });

  group('the arrow keys', () {
    testWidgets('go through a table from the text above to the one below', (
      tester,
    ) async {
      await _open(tester);
      await _tap(tester, _body(null));
      // Into the column that is under the caret.
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_text(tester, _cell).text, 'amount');
      await _tap(tester, _body(null));
      _text(tester, _body(null)).selection = const TextSelection.collapsed(
        offset: 0,
      );
      await tester.pump();
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_text(tester, _cell).text, 'item');
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_text(tester, _cell).text, 'milk');
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_cell, findsNothing);
      expect(_focused(tester, _body(_id)), isTrue);
      expect(_text(tester, _body(_id)).selection.extentOffset, 0);

      await _press(tester, LogicalKeyboardKey.arrowUp);
      expect(_text(tester, _cell).text, 'milk');
      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_text(tester, _cell).text, 'milk', reason: 'inside the word');
      await _press(tester, LogicalKeyboardKey.arrowUp);
      await _press(tester, LogicalKeyboardKey.arrowUp);
      expect(_focused(tester, _body(null)), isTrue);
      expect(_text(tester, _body(null)).selection.extentOffset, 5);
    });

    testWidgets('go on sideways from the end of a cell', (tester) async {
      await _open(tester);
      await _tap(tester, find.text('item'));
      _text(tester, _cell).selection = const TextSelection.collapsed(offset: 4);
      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(_text(tester, _cell).text, 'amount');
      expect(_text(tester, _cell).selection.extentOffset, 0);
      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_text(tester, _cell).text, 'item');
      expect(_text(tester, _cell).selection.extentOffset, 4);
    });

    testWidgets('stay in a text of several lines', (tester) async {
      final core = FakeNoteCore(kind: NoteKind.text, body: 'one\ntwo\nbelow');
      await core.insertTable(8, [
        ['x'],
      ]);
      await _pump(tester, core);
      await _tap(tester, _body(null));
      _text(tester, _body(null)).selection = const TextSelection.collapsed(
        offset: 1,
      );
      await tester.pump();
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_cell, findsNothing);
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_cell, findsOneWidget);
    });
  });

  group('a new table', () {
    testWidgets('goes after the line the caret is in, ready to be typed in', (
      tester,
    ) async {
      final core = FakeNoteCore(kind: NoteKind.text, body: '🎉 one\ntwo');
      await _pump(tester, core);
      await _tap(tester, _body(null));
      _text(tester, _body(null)).selection = const TextSelection.collapsed(
        offset: 4,
      );
      await _tap(tester, find.byKey(const Key('add-table')));
      expect(core.current.body, '🎉 one\n$_at\ntwo');
      expect(_cells(core), [
        ['', ''],
        ['', ''],
      ]);
      expect(_focused(tester, _cell), isTrue);
      await tester.enterText(_cell, 'first');
      await tester.pumpAndSettle();
      expect(_cells(core)[0][0], 'first');

      // Under it, from the text under it.
      await _tap(tester, _body(_id));
      await _tap(tester, find.byKey(const Key('add-table')));
      expect(core.current.body, '🎉 one\n$_at\ntwo\n$_at');
    });

    testWidgets('takes a blank line, or the end without a caret', (
      tester,
    ) async {
      final core = FakeNoteCore(kind: NoteKind.text, body: 'a\n\nb');
      await _pump(tester, core);
      await _tap(tester, _body(null));
      _text(tester, _body(null)).selection = const TextSelection.collapsed(
        offset: 2,
      );
      await _tap(tester, find.byKey(const Key('add-table')));
      expect(core.current.body, 'a\n$_at\nb');

      final other = FakeNoteCore(kind: NoteKind.text, body: 'a\nb');
      await tester.pumpWidget(const SizedBox());
      await _pump(tester, other);
      await _tap(tester, find.byKey(const Key('add-table')));
      expect(other.current.body, 'a\nb\n$_at');
      expect(_focused(tester, _cell), isTrue);
    });

    testWidgets('is on the screen, however long the note is', (tester) async {
      final core = FakeNoteCore(
        kind: NoteKind.text,
        body: [for (var i = 0; i < 100; i++) 'line $i'].join('\n'),
      );
      await _pump(tester, core);
      await _tap(tester, find.byKey(const Key('add-table')));
      final screen = Offset.zero & tester.view.physicalSize;
      expect(
        screen.contains(tester.getCenter(_cell) * tester.view.devicePixelRatio),
        isTrue,
      );
    });

    testWidgets('what was typed just before is there first', (tester) async {
      final core = FakeNoteCore(kind: NoteKind.text);
      await _pump(tester, core);
      await tester.enterText(_body(null), 'one');
      await tester.enterText(_body(null), 'one two');
      await _tap(tester, find.byKey(const Key('add-table')));
      expect(core.current.body, 'one two\n$_at');
    });
  });

  group('a pasted table', () {
    Future<void> paste(WidgetTester tester, String text) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => switch (call.method) {
          'Clipboard.getData' => {'text': text},
          'Clipboard.hasStrings' => {'value': true},
          _ => null,
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final state = tester.state<EditableTextState>(
        find.descendant(of: _body(null), matching: find.byType(EditableText)),
      );
      await state.pasteText(SelectionChangedCause.keyboard);
      await tester.pumpAndSettle();
    }

    testWidgets('is offered to be shown as one', (tester) async {
      final core = FakeNoteCore(kind: NoteKind.text, body: 'a\nb');
      await _pump(tester, core);
      await _tap(tester, _body(null));
      _text(tester, _body(null)).selection = const TextSelection.collapsed(
        offset: 2,
      );
      // It begins like what it stands in front of.
      await paste(tester, 'b\tc\nd\te\n');
      expect(core.current.body, 'a\nb\tc\nd\te\nb');
      expect(core.current.tables, isEmpty, reason: 'nobody has said so');

      await _tap(tester, find.text('Show as table'));
      expect(core.edits.last, 'textToTable(2)');
      expect(core.current.body, 'a\n$_at\nb');
      expect(_cells(core), [
        ['b', 'c'],
        ['d', 'e'],
      ]);
    });

    testWidgets('that has been changed since stays text', (tester) async {
      final core = FakeNoteCore(kind: NoteKind.text);
      await _pump(tester, core);
      await _tap(tester, _body(null));
      await paste(tester, 'b\tc\nd\te');
      await tester.enterText(_body(null), 'something else');
      await _tap(tester, find.text('Show as table'));
      expect(core.current.body, 'something else');
      expect(find.textContaining('has been changed'), findsOneWidget);
    });

    testWidgets('is not looked for in prose, or in what is typed', (
      tester,
    ) async {
      final core = FakeNoteCore(kind: NoteKind.text);
      await _pump(tester, core);
      await _tap(tester, _body(null));
      await paste(tester, 'one line\nand another');
      await tester.enterText(_body(null), 'a\tb\nc\t');
      await tester.enterText(_body(null), 'a\tb\nc\td');
      await tester.pumpAndSettle();
      expect(find.text('Show as table'), findsNothing);
    });
  });

  testWidgets('typing in a cell does not build the others again', (
    tester,
  ) async {
    final core = await _open(tester);
    await _tap(tester, find.text('milk'));
    final other = tester.widget(find.text('amount'));
    await tester.enterText(_cell, 'oat milk');
    await tester.pumpAndSettle();
    expect(_cells(core)[1][0], 'oat milk');
    expect(tester.widget(find.text('amount')), same(other));
  });

  testWidgets('a screen reader can edit a cell, a blank one too', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _open(tester, [
      ['milk', ''],
    ]);
    final blank = tester.getSemantics(find.bySemanticsLabel('Blank cell'));
    expect(blank.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    tester.semantics.tap(find.semantics.byLabel('milk'));
    await tester.pumpAndSettle();
    expect(_text(tester, _cell).text, 'milk');
    expect(find.bySemanticsLabel('Row actions'), findsOneWidget);
    expect(find.bySemanticsLabel('Column actions'), findsOneWidget);
    semantics.dispose();
  });
}
