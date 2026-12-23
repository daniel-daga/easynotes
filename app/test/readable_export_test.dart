/// The readable export: every note as Markdown in one zip, with what it could
/// not include said rather than silently left out (ADR 0041).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:easynotes/core/note_core.dart';
import 'package:easynotes/core/note_library.dart';
import 'package:easynotes/core/readable_export.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_note_core.dart';
import 'support/fake_note_library.dart';

final _png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);
final _pdf = Uint8List.fromList('%PDF-1.7'.codeUnits);
final _sound = Uint8List.fromList([0x49, 0x44, 0x33, 9, 9]);
final _day = DateTime(2026, 12, 14, 10, 30);
const _root = 'EasyNotes export 2026-12-14';

Map<String, List<int>> _unzip(ReadableExport export) => {
  for (final file in ZipDecoder().decodeBytes(export.bytes))
    if (file.isFile) file.name: file.content,
};

String _text(Map<String, List<int>> files, String path) {
  final bytes = files[path];
  if (bytes == null) {
    fail('no $path in ${files.keys.toList()}');
  }
  return utf8.decode(bytes);
}

void main() {
  test('every note, its placement and its files are in the zip', () async {
    final library = FakeNoteLibrary(
      notes: {
        'n-text': FakeNoteCore(
          title: 'Ideas',
          kind: NoteKind.text,
          body: 'First line\nSecond line',
        ),
        'n-list': FakeNoteCore(title: 'Groceries', items: ['Milk', 'Bread']),
        'n-archived': FakeNoteCore(title: 'Old plans', kind: NoteKind.text),
        'n-trashed': FakeNoteCore(title: 'Draft', kind: NoteKind.text),
      },
    );
    addTearDown(library.dispose);

    await library.addTag('n-text', 'Home');
    await library.addTag('n-text', 'Work');
    await library.setColour('n-text', NoteColour.teal);
    await library.setPinned('n-text', true);
    await library.setArchived('n-archived', true);
    await library.setTrashed('n-trashed', true);
    await library.createReminder(
      noteId: 'n-list',
      fireAt: DateTime.utc(2026, 12, 20, 8),
      repeat: ReminderRepeat.weekly,
      timezone: 'Europe/Vienna',
    );

    final list = library.core('n-list');
    await list.addHeading('Bakery');
    final milk = list.current.items.firstWhere((item) => item.text == 'Milk');
    await list.setChecked(milk.id, true);

    final text = library.core('n-text');
    await text.importAttachment('photo.png', _png);
    await text.importAttachment('lease.pdf', _pdf, pages: 2);
    text.holdImports = true;
    await text.importAttachment('memo.mp3', _sound);

    final export = await buildReadableExport(library, now: _day);
    final files = _unzip(export);

    expect(export.fileName, 'easynotes-export-2026-12-14.zip');
    expect(export.notes, 4);
    expect(export.attachments, 3);
    expect(export.missing, isEmpty);
    expect(export.failed, isEmpty);

    final ideas = _text(files, '$_root/Notes/Ideas.md');
    expect(ideas, startsWith('---\ntitle: "Ideas"\nkind: "text"\n'));
    expect(ideas, contains('labels: ["Home","Work"]\n'));
    expect(ideas, contains('colour: "teal"\n'));
    expect(ideas, contains('pinned: true\n'));
    expect(ideas, contains('id: "n-text"\n'));
    expect(ideas, contains('# Ideas\n\nFirst line\nSecond line\n'));
    // Published and still-pending attachments alike: an import that has not
    // uploaded yet is exactly the one with no other copy.
    expect(ideas, contains('![photo.png](Ideas/photo.png)'));
    expect(ideas, contains('- [memo.mp3](Ideas/memo.mp3)'));
    expect(files['$_root/Notes/Ideas/photo.png'], _png);
    expect(files['$_root/Notes/Ideas/memo.mp3'], _sound);
    expect(ideas, contains('- [lease.pdf](Ideas/lease.pdf)'));
    expect(files['$_root/Notes/Ideas/lease.pdf'], _pdf);

    final groceries = _text(files, '$_root/Notes/Groceries.md');
    expect(groceries, contains('reminders:\n'));
    expect(
      groceries,
      contains(
        '  - {"at":"2026-12-20T08:00:00.000Z","repeat":"weekly",'
        '"timezone":"Europe/Vienna"}\n',
      ),
    );
    // The interchange format, so the lines become items again when pasted
    // into a note and switched to a checklist.
    final lines = list.current.items
        .map(
          (item) => item.heading
              ? '# ${item.text}'
              : '[${item.checked ? 'x' : ' '}] ${item.text}',
        )
        .join('\n');
    expect(groceries, contains(lines));
    expect(groceries, contains('[x] Milk'));
    expect(groceries, contains('[ ] Bread'));
    expect(groceries, contains('# Bakery'));

    expect(
      _text(files, '$_root/Archive/Old plans.md'),
      contains('archived: true\n'),
    );
    expect(_text(files, '$_root/Trash/Draft.md'), contains('trashed: true\n'));

    final readme = _text(files, '$_root/README.txt');
    expect(readme, contains('NOT encrypted'));
    expect(readme, contains('Notes: 4. Attachments: 3.'));
  });

  test('two notes with one title, and unsafe titles, get distinct safe '
      'names', () async {
    final library = FakeNoteLibrary(
      notes: {
        'aaaaaaaa-1': FakeNoteCore(title: 'Plan', kind: NoteKind.text),
        'bbbbbbbb-2': FakeNoteCore(title: 'plan', kind: NoteKind.text),
        'cccccccc-3': FakeNoteCore(title: 'a/b: c?', kind: NoteKind.text),
        'dddddddd-4': FakeNoteCore(kind: NoteKind.text, body: '\n  Call Mum\n'),
        'eeeeeeee-5': FakeNoteCore(title: 'CON', kind: NoteKind.text),
        'ffffffff-6': FakeNoteCore(title: '...', kind: NoteKind.text),
      },
    );
    addTearDown(library.dispose);

    final export = await buildReadableExport(library, now: _day);
    final names = _unzip(export).keys
        .where((name) => name.endsWith('.md'))
        .map((name) => name.substring('$_root/Notes/'.length))
        .toSet();

    expect(names, hasLength(6));
    // Unique without regard to case, as the file systems it is unpacked on.
    expect(names.map((n) => n.toLowerCase()).toSet(), hasLength(6));
    expect(names, contains('a_b_ c_.md'));
    expect(names, contains('Call Mum.md'));
    expect(names, contains('_CON.md'));
    expect(names, contains('Untitled.md'));
    expect(
      names.where((n) => n.toLowerCase().startsWith('plan')),
      hasLength(2),
    );
  });

  test('an attachment that is not on this device is listed, not '
      'dropped', () async {
    final note = _NoBytes(title: 'Trip', kind: NoteKind.text);
    final library = FakeNoteLibrary(notes: {'n': note});
    addTearDown(library.dispose);
    await note.importAttachment('beach.png', _png);

    final export = await buildReadableExport(library, now: _day);
    final files = _unzip(export);

    expect(export.attachments, 0);
    expect(export.missing, ['Trip — beach.png']);
    expect(
      _text(files, '$_root/Notes/Trip.md'),
      contains('- beach.png (not on this device when exported)'),
    );
    expect(_text(files, '$_root/README.txt'), contains('Trip — beach.png'));
  });

  test('a note that cannot be opened is reported and the rest are '
      'exported', () async {
    final library = _Refusing(
      'broken',
      notes: {
        'broken': FakeNoteCore(title: 'Broken'),
        'fine': FakeNoteCore(title: 'Fine', kind: NoteKind.text),
      },
    );
    addTearDown(library.dispose);

    final export = await buildReadableExport(library, now: _day);

    expect(export.notes, 1);
    expect(export.failed, hasLength(1));
    expect(export.failed.single, startsWith('broken — '));
    expect(_unzip(export).keys, contains('$_root/Notes/Fine.md'));
  });

  test('a table is Markdown in the file and words in its name', () async {
    const table = '| Milk | 2 |\n| --- | --- |\n| Bread | 1 |';
    final library = FakeNoteLibrary(
      notes: {
        'n-text': FakeNoteCore(kind: NoteKind.text, body: '\uFFFC\nafter')
          ..bodyTextWithTables = '$table\n\nafter',
        'n-list': FakeNoteCore(title: 'List', items: ['Eggs'])
          ..bodyTextWithTables = table,
      },
    );
    addTearDown(library.dispose);

    final files = _unzip(await buildReadableExport(library, now: _day));

    final text = _text(files, '$_root/Notes/Milk 2.md');
    expect(text, endsWith('---\n\n$table\n\nafter\n'));
    expect(text, isNot(contains('\uFFFC')));
    expect(
      _text(files, '$_root/Notes/List.md'),
      endsWith('# List\n\n[ ] Eggs\n\n$table\n'),
    );
  });

  test('progress counts notes, and a cancelled export returns '
      'nothing', () async {
    final library = FakeNoteLibrary(
      notes: {
        'a': FakeNoteCore(title: 'A', kind: NoteKind.text),
        'b': FakeNoteCore(title: 'B', kind: NoteKind.text),
      },
    );
    addTearDown(library.dispose);

    final seen = <(int, int)>[];
    await buildReadableExport(
      library,
      now: _day,
      onProgress: (done, total) => seen.add((done, total)),
    );
    expect(seen, [(0, 2), (1, 2), (2, 2)]);

    var asked = 0;
    await expectLater(
      buildReadableExport(library, now: _day, isCancelled: () => ++asked > 1),
      throwsA(isA<ReadableExportCancelled>()),
    );
  });

  test('every handle the export opens is let go of', () async {
    final note = FakeNoteCore(title: 'A', kind: NoteKind.text);
    final library = FakeNoteLibrary(notes: {'a': note});
    addTearDown(library.dispose);

    await buildReadableExport(library, now: _day);

    expect(note.disposals, 1);
  });
}

/// A note whose attachments are named and whose bytes never arrive.
class _NoBytes extends FakeNoteCore {
  _NoBytes({super.title, super.kind});

  @override
  Future<Uint8List?> readAttachment(
    String id, {
    bool thumbnail = false,
  }) async => null;
}

/// A library in which one note cannot be opened.
class _Refusing extends FakeNoteLibrary {
  _Refusing(this.refused, {super.notes});

  final String refused;

  @override
  Future<NoteCore> openNote(String noteId) async {
    if (noteId == refused) throw StateError('unreadable');
    return super.openNote(noteId);
  }
}
