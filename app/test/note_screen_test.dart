/// Widget tests for the note screen, against a faked core.
///
/// These check one thing above all: that the screen is a function of the view it
/// is given. A gesture must produce an *edit* and nothing else, and the rendered
/// list must follow the stream even when the change did not originate here.
library;

import 'dart:async';

import 'package:easynotes/core/app_visibility.dart';

import 'support/fake_note_core.dart';
import 'support/fake_note_library.dart';

import 'package:easynotes/core/invites.dart';
import 'package:easynotes/core/note_view.dart';
import 'package:easynotes/ui/invites.dart';
import 'package:easynotes/ui/live_text.dart';
import 'package:easynotes/ui/note_screen.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> pumpScreen(
  WidgetTester tester,
  FakeNoteCore core, {
  FakeStorageHealth? storage,
  FakeNoteLibrary? invites,
  String? relayUrl,
  String? relayAccess,
  bool seedBlankItem = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: NoteScreen(
        core: core,
        storage: storage ?? FakeStorageHealth(),
        noteId: 'this-note',
        invites: invites ?? (FakeNoteLibrary()..setUpSharing()),
        relayUrl: relayUrl,
        relayAccess: relayAccess,
        seedBlankItem: seedBlankItem,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// Open the collaborators screen and make a link, returning the invite it
/// made.
Future<String> makeLink(WidgetTester tester, FakeNoteLibrary invites) async {
  await tester.tap(find.byKey(const Key('share-button')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('new-invite')));
  await tester.pumpAndSettle();
  return invites.invitesFor('this-note').single.id;
}

List<String> visibleItems(WidgetTester tester) => tester
    .widgetList<TextField>(find.byType(TextField))
    .where(
      (f) => (f.key as ValueKey<String>?)?.value.startsWith('text:') ?? false,
    )
    .map((f) => f.controller!.text)
    .toList();

/// Unfold the crossed-off items, which start collapsed below the rest.
Future<void> showCrossedOff(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('crossed-off-items')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('crossed-off items stay as this person last left them', (
    tester,
  ) async {
    final library = FakeNoteLibrary();
    Future<void> open() async {
      // A note the library has: the screen closes itself on one it does not,
      // since that is what a note deleted on another device looks like.
      final id = await library.createNote();
      final core = library.core(id);
      await core.addItem('milk');
      await core.setChecked(await core.addItem('bread'), true);
      await tester.pumpWidget(
        MaterialApp(
          home: NoteScreen(
            key: UniqueKey(),
            core: core,
            storage: FakeStorageHealth(),
            noteId: id,
            invites: library,
            library: library,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await open();
    expect(visibleItems(tester), ['milk']);
    await showCrossedOff(tester);
    expect(library.calls, contains('setTickedShown(true)'));

    // The next note opens unfolded, because the setting is the person's.
    await open();
    expect(visibleItems(tester), ['milk', 'bread']);
  });

  testWidgets('the list is people, not phones, and a guest cannot manage it', (
    tester,
  ) async {
    final invites = FakeNoteLibrary()..setUpSharing('Anna');
    invites.setPeople(
      'this-note',
      const People(
        shared: true,
        canManage: false,
        people: [
          Person(member: 'olga', invite: '', name: 'Olga', owner: true),
          Person(member: 'anna', invite: 'i1', name: 'Anna', me: true),
          Person(member: 'other-anna', invite: 'i2', name: 'Anna'),
        ],
      ),
    );
    await pumpScreen(tester, FakeNoteCore(), invites: invites);
    await tester.tap(find.byKey(const Key('share-button')));
    await tester.pumpAndSettle();
    expect(find.text('Olga'), findsOneWidget);
    expect(find.text('Owner'), findsOneWidget);
    expect(find.text('Anna (you)'), findsOneWidget);
    // Two accounts that both chose "Anna" are two entries.
    expect(find.text('Anna'), findsOneWidget);
    expect(find.byKey(const Key('people-footer')), findsOneWidget);
    expect(find.text('Names are chosen by each person.'), findsOneWidget);
    expect(find.textContaining('Device'), findsNothing);
    expect(find.byKey(const Key('new-invite')), findsNothing);
    expect(find.byKey(const Key('invites-heading')), findsNothing);
    expect(find.byKey(const Key('stop-sharing')), findsNothing);
    expect(find.byKey(const Key('remove-other-anna')), findsNothing);
    await tester.tap(find.byKey(const Key('share-done')));
    await tester.pumpAndSettle();
  });

  testWidgets('send a copy moves below Reminders in the overflow menu', (
    tester,
  ) async {
    final core = FakeNoteCore(title: 'Groceries', items: const ['milk']);
    final library = FakeNoteLibrary(notes: {'note': core});
    await tester.pumpWidget(
      MaterialApp(
        home: NoteScreen(
          core: core,
          storage: library,
          noteId: 'note',
          invites: library,
          library: library,
          onReminders: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.person_add_outlined), findsOneWidget);
    expect(find.byKey(const Key('share-content-button')), findsNothing);
    await tester.tap(find.byKey(const Key('note-more-menu')));
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('Send a copy')).dy,
      greaterThan(tester.getTopLeft(find.text('Reminders')).dy),
    );
    await tester.tap(find.text('Send a copy'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('share-content-preview')), findsOneWidget);
    expect(find.text('Share as checklist'), findsOneWidget);
  });

  testWidgets('a copy has the tables written out, under a list too', (
    tester,
  ) async {
    const table = '| milk | 2 |\n| --- | --- |';
    for (final (core, expected) in [
      (
        FakeNoteCore(kind: NoteKind.text, body: 'a\n\uFFFC')
          ..bodyTextWithTables = 'a\n\n$table',
        'a\n\n$table',
      ),
      (
        FakeNoteCore(items: const ['eggs'])..bodyTextWithTables = table,
        '[ ] eggs\n\n$table',
      ),
    ]) {
      final library = FakeNoteLibrary(notes: {'note': core});
      await tester.pumpWidget(
        MaterialApp(
          home: NoteScreen(
            key: UniqueKey(),
            core: core,
            storage: library,
            noteId: 'note',
            invites: library,
            library: library,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('note-more-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send a copy'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<SelectableText>(
              find.byKey(const Key('share-content-preview')),
            )
            .data,
        expected,
      );
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
    }
  });

  Future<FakeNoteLibrary> pumpInLibrary(WidgetTester tester) async {
    final core = FakeNoteCore(title: 'Groceries', items: const ['milk']);
    final library = FakeNoteLibrary(notes: {'note': core});
    await tester.pumpWidget(
      MaterialApp(
        home: NoteScreen(
          core: core,
          storage: library,
          noteId: 'note',
          invites: library,
          library: library,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return library;
  }

  testWidgets('pin is a button on the app bar, not in the overflow sheet', (
    tester,
  ) async {
    final library = await pumpInLibrary(tester);
    Finder pinIcon(IconData icon) => find.descendant(
      of: find.byKey(const Key('note-pin')),
      matching: find.byIcon(icon),
    );

    expect(find.byTooltip('Pin'), findsOneWidget);
    expect(pinIcon(Icons.push_pin_outlined), findsOneWidget);
    await tester.tap(find.byKey(const Key('note-pin')));
    await tester.pumpAndSettle();
    expect(library.calls, contains('setPinned(note, true)'));
    // The button follows the note's summary rather than its own state.
    expect(find.byTooltip('Unpin'), findsOneWidget);
    expect(pinIcon(Icons.push_pin), findsOneWidget);

    await tester.tap(find.byKey(const Key('note-pin')));
    await tester.pumpAndSettle();
    expect(library.calls, contains('setPinned(note, false)'));
    expect(find.byTooltip('Pin'), findsOneWidget);

    await tester.tap(find.byKey(const Key('note-more-menu')));
    await tester.pumpAndSettle();
    expect(find.text('Pin'), findsNothing);
    expect(find.text('Unpin'), findsNothing);
    expect(find.text('Archive'), findsOneWidget);
    expect(find.text('Move to trash'), findsOneWidget);
  });

  testWidgets('a note in the trash offers no pin', (tester) async {
    final library = await pumpInLibrary(tester);
    await library.setTrashed('note', true);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('note-pin')), findsNothing);
    expect(find.byTooltip('Pin'), findsNothing);
  });

  testWidgets('a shared note draws the people on it instead of the add icon', (
    tester,
  ) async {
    final invites = FakeNoteLibrary()..setUpSharing('Anna Berg');
    invites.setPeople(
      'this-note',
      const People(
        shared: true,
        canManage: true,
        people: [
          Person(
            member: 'me',
            invite: '',
            name: 'Anna Berg',
            owner: true,
            me: true,
          ),
          Person(member: 'olga', invite: 'i1', name: 'Olga Petrov'),
          Person(member: 'ben', invite: 'i2', name: 'Ben Ash'),
          Person(member: 'cara', invite: 'i3', name: 'Cara Vale'),
        ],
      ),
    );
    await pumpScreen(tester, FakeNoteCore(), invites: invites);

    expect(find.byIcon(Icons.person_add_outlined), findsNothing);
    expect(find.text('OP'), findsOneWidget);
    expect(find.text('BA'), findsOneWidget);
    expect(find.text('CV'), findsOneWidget);
    expect(find.text('AB'), findsNothing, reason: 'this person is not drawn');
  });

  testWidgets('the stack follows somebody let in while Share is open', (
    tester,
  ) async {
    final invites = FakeNoteLibrary()..setUpSharing('Anna Berg');
    const me = Person(
      member: 'me',
      invite: '',
      name: 'Anna Berg',
      owner: true,
      me: true,
    );
    const olga = Person(member: 'olga', invite: 'i1', name: 'Olga Petrov');
    invites.setPeople(
      'this-note',
      const People(shared: true, canManage: true, people: [me, olga]),
    );
    await pumpScreen(tester, FakeNoteCore(), invites: invites);
    expect(find.text('OP'), findsOneWidget);

    await tester.tap(find.byKey(const Key('share-button')));
    await tester.pumpAndSettle();
    invites.setPeople(
      'this-note',
      const People(
        shared: true,
        canManage: true,
        people: [
          me,
          olga,
          Person(member: 'ben', invite: 'i2', name: 'Ben Ash'),
        ],
      ),
    );
    await tester.tap(find.byKey(const Key('share-done')));
    await tester.pumpAndSettle();

    expect(find.text('BA'), findsOneWidget);
  });

  testWidgets('the stack asks again while the note stays open', (tester) async {
    final invites = FakeNoteLibrary()..setUpSharing('Anna Berg');
    const me = Person(
      member: 'me',
      invite: '',
      name: 'Anna Berg',
      owner: true,
      me: true,
    );
    invites.setPeople(
      'this-note',
      const People(shared: true, canManage: true, people: [me]),
    );
    await pumpScreen(tester, FakeNoteCore(), invites: invites);
    expect(find.byIcon(Icons.person_add_outlined), findsOneWidget);

    invites.setPeople(
      'this-note',
      const People(
        shared: true,
        canManage: true,
        people: [
          me,
          Person(member: 'olga', invite: 'i1', name: 'Olga Petrov'),
        ],
      ),
    );
    await tester.pump(const Duration(seconds: 20));
    await tester.pump();

    expect(find.text('OP'), findsOneWidget);
  });
  testWidgets('renders the title and items it is given', (tester) async {
    final core = FakeNoteCore(
      title: 'Groceries',
      items: const ['milk', 'bread', 'eggs'],
    );
    await pumpScreen(tester, core);

    expect(find.text('Groceries'), findsOneWidget);
    expect(visibleItems(tester), ['milk', 'bread', 'eggs']);
    expect(core.edits, isEmpty);
    expect(focusedFieldText(tester), isNull);
  });

  testWidgets('a title typed before the app is hidden is still saved', (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['milk']);
    await pumpScreen(tester, core);
    addTearDown(() => appIsForeground.value = true);

    await tester.enterText(find.byKey(const Key('title-field')), 'Groceries');
    await tester.pumpAndSettle();
    // The title waits for submit or focus loss, so nothing has gone yet.
    expect(core.edits, isEmpty);

    // What main.dart's AppLifecycleListener.onHide does before the system may
    // reclaim the app. A screen test installs no lifecycle listener, so the
    // notifier the screen listens to is the seam here.
    appIsForeground.value = false;
    await tester.pumpAndSettle();

    expect(core.edits, ['setTitle(Groceries)']);
    expect(core.current.title, 'Groceries');
    // The hide commits the title only: the list is where it was.
    expect(visibleItems(tester), ['milk']);
  });

  testWidgets('a remote rename leaves a title being typed alone', (
    tester,
  ) async {
    final core = FakeNoteCore(title: 'Groceries', items: const ['milk']);
    await pumpScreen(tester, core);
    final field = find.byKey(const Key('title-field'));
    await tester.tap(field);
    await tester.pumpAndSettle();
    await tester.enterText(field, 'Weekly shop');
    await tester.pumpAndSettle();
    final controller = tester.widget<TextField>(field).controller;

    // The other person renames the note while this title is still being typed.
    core.pushRemote(NoteView(title: 'Shopping', items: core.current.items));
    await tester.pumpAndSettle();

    // The typed title is still there, under the same caret: the peer's rename
    // replaced neither the text nor the field under it.
    expect(tester.widget<TextField>(field).controller, same(controller));
    expect(controller!.text, 'Weekly shop');
    expect(focusedFieldText(tester), 'Weekly shop');

    // And it is what this person's title becomes once they are done.
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(core.edits, ['setTitle(Weekly shop)']);
    expect(core.current.title, 'Weekly shop');
  });

  testWidgets('tapping away from an untouched title shows a remote rename', (
    tester,
  ) async {
    final core = FakeNoteCore(title: 'Groceries', items: const ['milk']);
    await pumpScreen(tester, core);
    final field = find.byKey(const Key('title-field'));
    await tester.tap(field);
    await tester.pumpAndSettle();

    core.pushRemote(NoteView(title: 'Shopping', items: core.current.items));
    await tester.pumpAndSettle();
    // The caret is in the field, so the rename waits rather than moving the
    // text under it.
    expect(tester.widget<TextField>(field).controller!.text, 'Groceries');

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();

    // Nothing was typed here, so nothing is sent and the peer's title stands
    // rather than being reverted to the one this field opened with.
    expect(tester.widget<TextField>(field).controller!.text, 'Shopping');
    expect(core.edits, isEmpty);
  });

  testWidgets('a title that is still being written is not reverted', (
    tester,
  ) async {
    final core = _SlowTitleCore(title: 'Groceries', items: const ['milk']);
    await pumpScreen(tester, core);
    core.gate = Completer<void>();
    final field = find.byKey(const Key('title-field'));
    await tester.tap(field);
    await tester.pumpAndSettle();
    await tester.enterText(field, 'Weekly shop');
    await tester.pumpAndSettle();

    // Submitted: the write is on its way and nothing has come back yet.
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(core.current.title, 'Groceries');
    expect(tester.widget<TextField>(field).controller!.text, 'Weekly shop');

    // A peer's change to an item rebuilds the screen with the title this field
    // opened with. That is not a rename and must not undo what was sent.
    core.pushRemote(NoteView(title: 'Groceries', items: core.current.items));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, 'Weekly shop');

    // And the write coming back says what is already shown.
    core.gate!.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, 'Weekly shop');
    expect(core.current.title, 'Weekly shop');
  });

  testWidgets('an attachment arriving leaves a title being typed alone', (
    tester,
  ) async {
    final core = FakeNoteCore(title: 'Groceries', items: const ['milk']);
    await pumpScreen(tester, core);
    final field = find.byKey(const Key('title-field'));
    await tester.tap(field);
    await tester.pumpAndSettle();
    await tester.enterText(field, 'Weekly shop');
    await tester.pumpAndSettle();
    final controller = tester.widget<TextField>(field).controller;

    // A picture lands, drawing a row above the title.
    await core.importAttachment(
      'kitchen.png',
      Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4]),
    );
    await tester.pumpAndSettle();
    expect(core.current.attachments, hasLength(1));

    // The title is the same field, still holding what is being typed there.
    expect(tester.widget<TextField>(field).controller, same(controller));
    expect(controller!.text, 'Weekly shop');
    expect(focusedFieldText(tester), 'Weekly shop');
  });

  testWidgets('a remote rename is shown when the title is not being typed in', (
    tester,
  ) async {
    final core = FakeNoteCore(title: 'Groceries', items: const ['milk']);
    await pumpScreen(tester, core);
    final field = find.byKey(const Key('title-field'));
    final controller = tester.widget<TextField>(field).controller;

    core.pushRemote(NoteView(title: 'Shopping', items: core.current.items));
    await tester.pumpAndSettle();

    // The same field now showing what the note says: no stale title, and no
    // new controller for the person's next tap to land in.
    expect(tester.widget<TextField>(field).controller, same(controller));
    expect(controller!.text, 'Shopping');
    expect(find.text('Groceries'), findsNothing);
    expect(
      core.edits,
      isEmpty,
      reason: 'showing a remote rename must not echo an edit back',
    );
  });

  testWidgets('an empty checklist starts with one focused blank item', (
    tester,
  ) async {
    final core = FakeNoteCore();
    await pumpScreen(tester, core);

    expect(core.edits, ['addItem()']);
    expect(visibleItems(tester), ['']);
    expect(focusedFieldText(tester), '');
    expect(find.byKey(const Key('empty-state')), findsNothing);

    await core.setTitle('Groceries');
    await tester.pumpAndSettle();
    expect(core.current.items, hasLength(1));
    expect(core.edits.where((edit) => edit == 'addItem()'), hasLength(1));
  });

  testWidgets('a joined note is not seeded with a blank item', (tester) async {
    // Its items are on the relay and about to arrive; a blank made here would
    // sync out to everyone on the list.
    final core = FakeNoteCore();
    await pumpScreen(tester, core, seedBlankItem: false);

    expect(core.edits, isEmpty);
    expect(visibleItems(tester), isEmpty);
    expect(find.byKey(const Key('add-list-entry')), findsOneWidget);
  });

  testWidgets(
    'deleting the last item leaves a blank list until Add is tapped',
    (tester) async {
      final core = FakeNoteCore();
      await pumpScreen(tester, core);
      final id = core.current.items.single.id;

      await tester.tap(find.byKey(Key('delete:$id')));
      await tester.pumpAndSettle();
      await core.setTitle('Still empty');
      await tester.pumpAndSettle();

      expect(core.current.items, isEmpty);
      expect(visibleItems(tester), isEmpty);
      expect(find.byType(Checkbox), findsNothing);
      expect(find.byKey(const Key('empty-state')), findsNothing);
      expect(find.text('Nothing on this checklist yet.'), findsNothing);
      expect(core.edits.where((edit) => edit == 'addItem()'), hasLength(1));

      await tester.tap(find.byKey(const Key('add-list-entry')));
      await tester.pumpAndSettle();
      expect(visibleItems(tester), ['']);
      expect(focusedFieldText(tester), '');
    },
  );

  testWidgets('the add icon lines up with checkboxes and its label with text', (
    tester,
  ) async {
    for (final direction in TextDirection.values) {
      final core = FakeNoteCore(items: const ['milk']);
      await tester.pumpWidget(
        MaterialApp(
          home: Directionality(
            textDirection: direction,
            child: NoteScreen(
              key: UniqueKey(),
              core: core,
              storage: FakeStorageHealth(),
              noteId: 'this-note',
              invites: FakeNoteLibrary()..setUpSharing(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final add = find.descendant(
        of: find.byKey(const Key('add-list-entry')),
        matching: find.byIcon(Icons.add),
      );
      expect(
        tester.getCenter(add).dx,
        tester.getCenter(find.byType(Checkbox)).dx,
      );
      final text = find.byKey(Key('text:${core.current.items.single.id}'));
      expect(
        tester.getRect(find.text('Checklist item')).left,
        tester.getRect(text).left,
      );
    }
  });

  testWidgets('adding an entry makes a blank item, focused, saved as typed', (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['milk']);
    await pumpScreen(tester, core);

    await tester.tap(find.byKey(const Key('add-list-entry')));
    await tester.pumpAndSettle();

    expect(core.edits, ['addItem()']);
    final id = core.current.items.last.id;
    expect(
      tester.widget<TextField>(find.byKey(Key('text:$id'))).focusNode!.hasFocus,
      isTrue,
      reason: 'the new row should be ready to type into',
    );

    await tester.enterText(find.byKey(Key('text:$id')), 'asparagus');
    await tester.pumpAndSettle();
    expect(core.edits, contains('setItemText($id, asparagus)'));
    expect(visibleItems(tester), ['milk', 'asparagus']);
  });

  testWidgets('an entry left blank is gone when the note is closed', (
    tester,
  ) async {
    final core = FakeNoteCore();
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            key: const Key('open'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => NoteScreen(
                  core: core,
                  storage: FakeStorageHealth(),
                  noteId: 'this-note',
                  invites: FakeNoteLibrary()..setUpSharing(),
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open')));
    await tester.pumpAndSettle();

    final id = core.current.items.single.id;
    await tester.enterText(find.byKey(Key('text:$id')), '   ');
    await tester.pumpAndSettle();

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.byType(NoteScreen), findsNothing);
    // Dropped, not deleted: text a peer typed into it meanwhile is kept.
    expect(core.edits, contains('dropIfBlank($id)'));
    expect(core.edits, isNot(contains('removeItem($id)')));
    expect(core.current.items, isEmpty);
  });

  testWidgets('a note deleted while it is open leaves the screen', (
    tester,
  ) async {
    // The real core answers UnknownNote once the library has forgotten the
    // note, and this screen still has the blank row an empty checklist opens
    // with. Back in that window must not leave the screen stuck.
    final core = _GoneCore();
    final library = FakeNoteLibrary(notes: {'this-note': core});
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            key: const Key('open'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => NoteScreen(
                  core: core,
                  storage: FakeStorageHealth(),
                  noteId: 'this-note',
                  invites: library,
                  library: library,
                ),
              ),
            ),
            child: const Text('notes'),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open')));
    await tester.pumpAndSettle();
    expect(core.current.items, hasLength(1));

    // Removed from the account, and Back arrives before the list's answer
    // has rebuilt this screen.
    core.gone = true;
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(NoteScreen), findsNothing);
    expect(find.text('notes'), findsOneWidget);

    // The list's answer arrives after this screen has left, and does not take
    // the list away with it.
    await library.forgetNote('this-note');
    await tester.pumpAndSettle();
    expect(find.text('notes'), findsOneWidget);
  });

  testWidgets('checking an item sends an edit and strikes the text through', (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['milk', 'bread']);
    await pumpScreen(tester, core);
    final id = core.current.items[1].id;

    await tester.tap(find.byKey(Key('check:$id')));
    await tester.pumpAndSettle();

    expect(core.edits, contains('setChecked($id, true)'));
    // Crossed off, it moves below the rest, folded away until asked for.
    expect(visibleItems(tester), ['milk']);
    expect(find.text('Crossed off items (1)'), findsOneWidget);
    await showCrossedOff(tester);
    final text = tester.widget<TextField>(find.byKey(Key('text:$id')));
    expect(text.style?.decoration, TextDecoration.lineThrough);
  });

  testWidgets('editing an item saves it as it is typed', (tester) async {
    // The core folds a burst of typing into one envelope (ADR 0016), so the
    // screen does not wait for the field to lose focus.
    final core = FakeNoteCore(items: const ['eggs']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;

    await tester.enterText(find.byKey(Key('text:$id')), 'eggs (12)');
    await tester.pumpAndSettle();

    expect(core.edits, ['setItemText($id, eggs (12))']);
  });

  testWidgets('enter in an item starts a new one after it', (tester) async {
    final core = FakeNoteCore(items: const ['milk', 'bread']);
    await pumpScreen(tester, core);
    final milk = core.current.items[0].id;

    await tester.showKeyboard(find.byKey(Key('text:$milk')));
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pumpAndSettle();

    expect(visibleItems(tester), ['milk', '', 'bread']);
    expect(core.current.items.map((item) => item.text), ['milk', '', 'bread']);
    expect(
      focusedFieldText(tester),
      '',
      reason: 'the new row has the keyboard',
    );
  });

  testWidgets('typing on after enter, before the new item exists, keeps every '
      'letter', (tester) async {
    // Making an item is a round trip to the core, and a person types straight
    // through it. The keyboard has to be in the new row from the moment Enter
    // is pressed: on Android a letter sent while it moves is dropped, so it
    // cannot move a round trip later, which is when the next letter comes.
    final core = _SlowAddCore(items: const ['milk', 'bread']);
    await pumpScreen(tester, core);
    final milk = core.current.items[0].id;

    await tester.showKeyboard(find.byKey(Key('text:$milk')));
    core.gate = Completer<void>();
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pump();
    // The core has not answered, and the new row already has the keyboard.
    expect(visibleItems(tester), ['milk', '', 'bread']);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'eggs',
        selection: TextSelection.collapsed(offset: 4),
      ),
    );
    await tester.pump();
    // And Enter again, still before it has.
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pump();
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'jam',
        selection: TextSelection.collapsed(offset: 3),
      ),
    );
    await tester.pump();
    expect(visibleItems(tester), ['milk', 'eggs', 'jam', 'bread']);

    core.gate!.complete();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'jam!',
        selection: TextSelection.collapsed(offset: 4),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();

    expect(visibleItems(tester), ['milk', 'eggs', 'jam!', 'bread']);
    expect(core.current.items.map((item) => item.text), [
      'milk',
      'eggs',
      'jam!',
      'bread',
    ], reason: 'and that is what the core holds');
    expect(
      focusedFieldText(tester),
      'jam!',
      reason: 'the keyboard never left the row it was typing into',
    );
  });

  group('enter in the middle of an item splits it at the caret', () {
    /// Put the caret (or a selection) in [id]'s row and press Enter.
    Future<void> enterAt(
      WidgetTester tester,
      String id,
      String text,
      TextSelection selection,
    ) async {
      await tester.showKeyboard(find.byKey(Key('text:$id')));
      tester.testTextInput.updateEditingValue(
        TextEditingValue(text: text, selection: selection),
      );
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.next);
    }

    testWidgets('in the middle: the words right of the caret move down', (
      tester,
    ) async {
      final core = FakeNoteCore(items: const ['milk', 'bread and butter']);
      await pumpScreen(tester, core);
      final bread = core.current.items[1].id;

      await enterAt(
        tester,
        bread,
        'bread and butter',
        const TextSelection.collapsed(offset: 6),
      );
      await tester.pump();
      // Drawn at once, before the core has said anything: the words never
      // blink out.
      expect(visibleItems(tester), ['milk', 'bread ', 'and butter']);
      expect(focusedFieldText(tester), 'and butter');
      expect(
        focusedSelection(tester),
        const TextSelection.collapsed(offset: 0),
      );
      await tester.pumpAndSettle();

      expect(core.current.items.map((item) => item.text), [
        'milk',
        'bread ',
        'and butter',
      ]);
      expect(core.edits.where((edit) => edit.startsWith('splitItem')), [
        'splitItem($bread, bread  | and butter)',
      ]);
      expect(
        core.edits.where((edit) => edit.startsWith('addItem')),
        isEmpty,
        reason: 'one split, not an add and a move',
      );
      expect(focusedFieldText(tester), 'and butter');
      expect(
        focusedSelection(tester),
        const TextSelection.collapsed(offset: 0),
      );

      // A letter typed straight away lands in front of the moved words.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'xand butter',
          selection: TextSelection.collapsed(offset: 1),
        ),
      );
      await tester.pumpAndSettle();
      expect(core.current.items.map((item) => item.text), [
        'milk',
        'bread ',
        'xand butter',
      ]);
    });

    testWidgets('at the start: the item empties and the new one has it all', (
      tester,
    ) async {
      final core = FakeNoteCore(items: const ['milk', 'bread']);
      await pumpScreen(tester, core);
      final milk = core.current.items[0].id;

      await enterAt(
        tester,
        milk,
        'milk',
        const TextSelection.collapsed(offset: 0),
      );
      await tester.pumpAndSettle();

      expect(visibleItems(tester), ['', 'milk', 'bread']);
      expect(core.current.items.map((item) => item.text), [
        '',
        'milk',
        'bread',
      ]);
      expect(focusedFieldText(tester), 'milk');
      expect(
        focusedSelection(tester),
        const TextSelection.collapsed(offset: 0),
      );
    });

    testWidgets('at the end: a new empty item, as before', (tester) async {
      final core = FakeNoteCore(items: const ['milk', 'bread']);
      await pumpScreen(tester, core);
      final milk = core.current.items[0].id;

      await enterAt(
        tester,
        milk,
        'milk',
        const TextSelection.collapsed(offset: 4),
      );
      await tester.pumpAndSettle();

      expect(visibleItems(tester), ['milk', '', 'bread']);
      expect(core.edits.where((edit) => edit.startsWith('splitItem')), isEmpty);
      expect(core.edits, contains('insertItemAfter($milk, )'));
      expect(focusedFieldText(tester), '');
    });

    testWidgets('a selection is typed over, then the item splits', (
      tester,
    ) async {
      final core = FakeNoteCore(items: const ['bread and butter']);
      await pumpScreen(tester, core);
      final bread = core.current.items[0].id;

      await enterAt(
        tester,
        bread,
        'bread and butter',
        const TextSelection(baseOffset: 5, extentOffset: 9),
      );
      await tester.pumpAndSettle();

      expect(visibleItems(tester), ['bread', ' butter']);
      expect(core.current.items.map((item) => item.text), ['bread', ' butter']);
      expect(
        focusedSelection(tester),
        const TextSelection.collapsed(offset: 0),
      );
    });

    testWidgets('a selection to the end is typed over, and the new item is '
        'empty', (tester) async {
      final core = FakeNoteCore(items: const ['bread and butter']);
      await pumpScreen(tester, core);
      final bread = core.current.items[0].id;

      await enterAt(
        tester,
        bread,
        'bread and butter',
        const TextSelection(baseOffset: 5, extentOffset: 16),
      );
      await tester.pumpAndSettle();

      expect(visibleItems(tester), ['bread', '']);
      expect(core.current.items.map((item) => item.text), ['bread', '']);
    });

    testWidgets('a crossed-off item keeps its tick; the moved words are new', (
      tester,
    ) async {
      final core = FakeNoteCore(items: const ['milk', 'bread and butter']);
      await pumpScreen(tester, core);
      final bread = core.current.items[1].id;
      await tester.tap(find.byKey(Key('check:$bread')));
      await tester.pumpAndSettle();
      await showCrossedOff(tester);

      await enterAt(
        tester,
        bread,
        'bread and butter',
        const TextSelection.collapsed(offset: 5),
      );
      await tester.pumpAndSettle();

      final items = core.current.items;
      final head = items.firstWhere((item) => item.id == bread);
      final tail = items.firstWhere((item) => item.text == ' and butter');
      expect(head.text, 'bread');
      expect(head.checked, isTrue);
      expect(tail.checked, isFalse);
      expect(
        visibleItems(tester),
        containsAll(['milk', 'bread', ' and butter']),
      );
      expect(focusedFieldText(tester), ' and butter');
    });

    testWidgets('enter twice before the core answers keeps every word in '
        'order', (tester) async {
      final core = _SlowAddCore(items: const ['a b c', 'z']);
      await pumpScreen(tester, core);
      final abc = core.current.items[0].id;

      core.gate = Completer<void>();
      await enterAt(
        tester,
        abc,
        'a b c',
        const TextSelection.collapsed(offset: 1),
      );
      await tester.pump();
      expect(visibleItems(tester), ['a', ' b c', 'z']);
      expect(
        focusedSelection(tester),
        const TextSelection.collapsed(offset: 0),
      );

      // Again, in the new row, before the first split has come back.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: ' b c',
          selection: TextSelection.collapsed(offset: 2),
        ),
      );
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.next);
      await tester.pump();
      expect(visibleItems(tester), ['a', ' b', ' c', 'z']);

      core.gate!.complete();
      await tester.pumpAndSettle();

      expect(visibleItems(tester), ['a', ' b', ' c', 'z']);
      expect(core.current.items.map((item) => item.text), [
        'a',
        ' b',
        ' c',
        'z',
      ]);
      expect(focusedFieldText(tester), ' c');
    });
  });

  testWidgets('deleting an item sends an edit', (tester) async {
    final core = FakeNoteCore(items: const ['milk', 'bread']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;

    // The X is only on the row being edited.
    expect(find.byKey(Key('delete:$id')), findsNothing);
    await tester.showKeyboard(find.byKey(Key('text:$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(Key('delete:$id')));
    await tester.pumpAndSettle();

    expect(core.edits, contains('removeItem($id)'));
    expect(visibleItems(tester), ['bread']);
  });

  testWidgets('backspace past empty removes the row under a queued write '
      'without an unhandled exception', (tester) async {
    final core = _SlowAddCore(items: const ['milk']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;
    final field = find.byKey(Key('text:$id'));

    await tester.showKeyboard(field);
    await tester.pumpAndSettle();

    // A keystroke is on its way to the core when the text is cleared.
    await tester.enterText(field, 'milk and');
    await tester.enterText(field, '');
    // Backspace on empty removes the row, out from under the write.
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.enterText(field, 'bread');
    await tester.pumpAndSettle(const Duration(milliseconds: 50));

    expect(core.edits, contains('removeItem($id)'));
    expect(core.current.items, isEmpty);
    expect(
      tester.takeException(),
      isNull,
      reason: 'a write for a row that is gone has nothing left to say',
    );
  });

  group('sharing', () {
    setUp(() => invitePollInterval = const Duration(milliseconds: 100));
    tearDown(() => joinAlerts = null);

    testWidgets('sending a link asks once to notify when someone joins', (
      tester,
    ) async {
      final alerts = joinAlerts = RecordingJoinAlerts();
      final invites = FakeNoteLibrary()..setUpSharing();
      await pumpScreen(tester, FakeNoteCore(), invites: invites);
      await makeLink(tester, invites);
      // A second link is not a new question.
      await tester.tap(find.byKey(const Key('new-invite')));
      await tester.pumpAndSettle();
      expect(invites.invitesFor('this-note'), hasLength(2));
      expect(alerts.calls, ['requestPermission()']);
      await tester.tap(find.byKey(const Key('share-done')));
      await tester.pumpAndSettle();
    });

    testWidgets('share makes a link that carries no key', (tester) async {
      final core = FakeNoteCore(items: const ['milk']);
      final invites = FakeNoteLibrary()..setUpSharing();
      await pumpScreen(tester, core, invites: invites);

      final id = await makeLink(tester, invites);

      expect(invites.calls, contains('createInvite(this-note)'));
      expect(find.byKey(Key('invite-link-$id')), findsOneWidget);
      expect(find.byKey(Key('invite-status-$id')), findsOneWidget);
      expect(find.text('Not opened yet'), findsOneWidget);
    });

    testWidgets('Send link hands the link to the share sheet', (tester) async {
      const channel = MethodChannel('eu.fraisl.easynotes/content_sharing');
      final sent = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        sent.add((call.arguments as Map)['text'] as String);
        return true;
      });
      final invites = FakeNoteLibrary()..setUpSharing();
      await pumpScreen(tester, FakeNoteCore(), invites: invites);

      await makeLink(tester, invites);

      final link = invites.invitesFor('this-note').single.link;
      // The link last, so a pasted message still reads as one.
      expect(sent, ['Open the note I shared with you in EasyNotes: $link']);
      expect(find.text('Link copied'), findsNothing);
    });

    testWidgets('Send link shares the relay page, not the custom scheme', (
      tester,
    ) async {
      const channel = MethodChannel('eu.fraisl.easynotes/content_sharing');
      final sent = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        sent.add((call.arguments as Map)['text'] as String);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final invites = FakeNoteLibrary()..setUpSharing();
      await pumpScreen(
        tester,
        FakeNoteCore(),
        invites: invites,
        relayUrl: 'https://sync.example.com',
        relayAccess: 'KEY',
      );

      final id = await makeLink(tester, invites);

      final message = sent.single;
      expect(
        message,
        startsWith(
          'Open the note I shared with you in EasyNotes: https://sync.example.com/#',
        ),
      );
      expect(message, endsWith('#$id'));
      // One link, so a messenger cannot pick the relay address out of the
      // fragment and leave the invite as plain text.
      expect('https://'.allMatches(message).length, 1);
      expect(message, isNot(contains('easynotes://')));
    });

    testWidgets('with no share sheet, Send link copies instead', (
      tester,
    ) async {
      String? copied;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final invites = FakeNoteLibrary()..setUpSharing();
      await pumpScreen(tester, FakeNoteCore(), invites: invites);

      final id = await makeLink(tester, invites);

      expect(copied, invites.invitesFor('this-note').single.link);
      expect(find.text('Link copied'), findsOneWidget);
      expect(find.byKey(Key('copy-invite-$id')), findsOneWidget);
    });

    testWidgets('whoever opens the link is let in without anyone asking', (
      tester,
    ) async {
      final invites = FakeNoteLibrary()..setUpSharing();
      await pumpScreen(tester, FakeNoteCore(), invites: invites);
      final id = await makeLink(tester, invites);

      final alerts = joinAlerts = RecordingJoinAlerts();
      invites.fakeOpened(id, name: 'Anna');
      await tester.pump(invitePollInterval);
      await tester.pumpAndSettle();

      // Said in the dialog the owner is looking at, so not notified too.
      expect(alerts.calls.where((c) => c.startsWith('joined')), isEmpty);
      // No request to answer, no code to compare: she is in.
      expect(find.textContaining('wants to join'), findsNothing);
      expect(invites.calls, contains('checkInvite($id)'));
      expect(
        find.text('Anna joined. They can open this note now.'),
        findsOneWidget,
      );
      expect(find.byKey(Key('invite-link-$id')), findsNothing);
      expect(find.text('Anna'), findsOneWidget);
      await tester.tap(find.byKey(const Key('share-done')));
      await tester.pumpAndSettle();
      invites.relayError = 'Offline';
      await tester.tap(find.byKey(const Key('share-button')));
      await tester.pumpAndSettle();
      expect(find.text('Anna'), findsOneWidget);
    });

    // The note list polls every link too, less often. When its check is the
    // one that lets somebody in, the core has forgotten the invite by this
    // screen's next look.
    testWidgets('a join another check finished is announced all the same', (
      tester,
    ) async {
      final invites = FakeNoteLibrary()..setUpSharing();
      await pumpScreen(tester, FakeNoteCore(), invites: invites);
      final id = await makeLink(tester, invites);

      invites.fakeOpened(id, name: 'Anna');
      expect((await invites.checkInvite(id)).joined, 'Anna');
      await tester.pump(invitePollInterval);
      await tester.pumpAndSettle();

      expect(
        find.text('Anna joined. They can open this note now.'),
        findsOneWidget,
      );
      expect(find.byKey(Key('invite-link-$id')), findsNothing);
      await tester.tap(find.byKey(const Key('share-done')));
      await tester.pumpAndSettle();
    });

    testWidgets(
      'somebody on their way in is shown until this device is online',
      (tester) async {
        final invites = FakeNoteLibrary()..setUpSharing();
        await pumpScreen(tester, FakeNoteCore(), invites: invites);
        final id = await makeLink(tester, invites);

        invites.online = false;
        invites.fakeOpened(id, name: 'Anna');
        await tester.pump(invitePollInterval);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('adding-Anna')), findsOneWidget);

        invites.online = true;
        await tester.pump(invitePollInterval);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('adding-Anna')), findsNothing);
        expect(
          find.text('Anna joined. They can open this note now.'),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('share-done')));
        await tester.pumpAndSettle();
      },
    );

    testWidgets('a link can be cancelled', (tester) async {
      final invites = FakeNoteLibrary()..setUpSharing();
      await pumpScreen(tester, FakeNoteCore(), invites: invites);
      final id = await makeLink(tester, invites);

      await tester.tap(find.byKey(Key('withdraw-invite-$id')));
      await tester.pumpAndSettle();

      expect(invites.calls, contains('withdrawInvite($id)'));
      expect(invites.invitesFor('this-note'), isEmpty);
      expect(find.byKey(Key('invite-link-$id')), findsNothing);
      expect(find.byKey(const Key('no-invites')), findsOneWidget);
    });

    testWidgets('coming back finds the link that was sent', (tester) async {
      final invites = FakeNoteLibrary()..setUpSharing();
      await pumpScreen(tester, FakeNoteCore(), invites: invites);
      final id = await makeLink(tester, invites);
      await tester.tap(find.byKey(const Key('share-done')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('share-button')));
      await tester.pumpAndSettle();

      expect(find.byKey(Key('invite-link-$id')), findsOneWidget);
      expect(
        invites.calls.where((c) => c.startsWith('createInvite')),
        hasLength(1),
      );
    });

    testWidgets('with no relay it says so rather than showing a link', (
      tester,
    ) async {
      final invites = FakeNoteLibrary()
        ..setUpSharing()
        ..relayError =
            'Sharing needs a relay, and this device is not '
            'connected to one.';
      await pumpScreen(tester, FakeNoteCore(), invites: invites);

      await tester.tap(find.byKey(const Key('share-button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('new-invite')));
      await tester.pumpAndSettle();

      expect(find.textContaining('needs a relay'), findsOneWidget);
      expect(find.byKey(const Key('invites-table')), findsNothing);
    });

    testWidgets('several people are invited at once, one link each', (
      tester,
    ) async {
      final invites = FakeNoteLibrary()..setUpSharing();
      await pumpScreen(tester, FakeNoteCore(), invites: invites);
      final first = await makeLink(tester, invites);
      await tester.tap(find.byKey(const Key('new-invite')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('new-invite')));
      await tester.pumpAndSettle();

      final ids = [for (final i in invites.invitesFor('this-note')) i.id];
      expect(ids, hasLength(3));
      expect(ids.first, first);
      for (final id in ids) {
        expect(find.byKey(Key('invite-link-$id')), findsOneWidget);
      }
      expect(find.text('Invite links (3)'), findsOneWidget);
      expect(find.text('Not opened yet'), findsNWidgets(3));

      // Anna opens the second; the others stay open, waiting for theirs.
      invites.fakeOpened(ids[1], name: 'Anna');
      await tester.pump(invitePollInterval);
      await tester.pumpAndSettle();
      expect(find.text('Anna'), findsOneWidget);
      expect(find.byKey(Key('invite-link-${ids[1]}')), findsNothing);
      expect(find.byKey(Key('invite-link-${ids[0]}')), findsOneWidget);
      expect(find.byKey(Key('invite-link-${ids[2]}')), findsOneWidget);
      expect(find.text('Invite links (2)'), findsOneWidget);
      expect(find.text('People (2)'), findsOneWidget);

      // Cancelling one leaves the other.
      await tester.ensureVisible(find.byKey(Key('withdraw-invite-${ids[0]}')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(Key('withdraw-invite-${ids[0]}')));
      await tester.pumpAndSettle();
      expect(invites.invitesFor('this-note').map((i) => i.id), [ids[2]]);

      // Ben opens the last.
      invites.fakeOpened(ids[2], name: 'Ben');
      await tester.pump(invitePollInterval);
      await tester.pumpAndSettle();
      expect(find.text('Ben'), findsOneWidget);
      expect(find.text('Anna'), findsOneWidget);
      expect(find.byKey(const Key('no-invites')), findsOneWidget);
      await tester.tap(find.byKey(const Key('share-done')));
      await tester.pumpAndSettle();
    });
  });

  testWidgets('the screen follows the stream, not its own state', (
    tester,
  ) async {
    // This is the one that matters. Nothing was tapped: the change arrived the
    // way a collaborator's edit arrives from the relay, and the screen must
    // render it anyway.
    final core = FakeNoteCore(title: 'Groceries', items: const ['milk']);
    await pumpScreen(tester, core);
    expect(visibleItems(tester), ['milk']);

    core.pushRemote(
      const NoteView(
        title: 'Shopping',
        items: [
          ItemView(
            id: 'remote-1',
            text: 'coffee',
            checked: false,
            order: '0001',
          ),
          ItemView(
            id: 'remote-2',
            text: 'oat milk',
            checked: true,
            order: '0002',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(visibleItems(tester), ['coffee']);
    expect(find.text('Shopping'), findsOneWidget);
    await showCrossedOff(tester);
    expect(visibleItems(tester), ['coffee', 'oat milk']);
    expect(
      core.edits,
      isEmpty,
      reason: 'rendering a remote change must not echo an edit back',
    );
  });

  testWidgets('a remote rename replaces the text in an unfocused field', (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['eggs']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;

    core.pushRemote(
      NoteView(
        title: core.current.title,
        items: [
          ItemView(id: id, text: 'eggs (12)', checked: false, order: '0000'),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(visibleItems(tester), ['eggs (12)']);
  });

  testWidgets('a remote change to a row is pointed out rather than silent', (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['eggs']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;

    core.pushRemote(
      NoteView(
        title: core.current.title,
        items: [
          ItemView(id: id, text: 'eggs (12)', checked: false, order: '0000'),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(ValueKey('flash:$id:1')), findsOneWidget);
  });

  testWidgets('two people typing in one item keep one line', (tester) async {
    final core = FakeNoteCore(items: const ['milk']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;
    final field = find.byKey(ValueKey('text:$id'));
    final controller = tester.widget<TextField>(field).controller!;

    // This person starts the line.
    await tester.enterText(field, 'milk and');
    await tester.pumpAndSettle();

    // The other person's line lands in the core while this row is still open,
    // and is taken so the next letter builds on it instead of replacing it.
    await core.remoteItemText(id, 'milk and eggs');
    await tester.pumpAndSettle();
    expect(controller.text, 'milk and eggs');

    // Carrying on neither duplicates the other person's words nor drops them.
    await tester.enterText(field, 'milk and eggs, please');
    await tester.pumpAndSettle();
    expect(controller.text, 'milk and eggs, please');
    expect(core.current.items.single.text, 'milk and eggs, please');
  });

  testWidgets('a remote edit to the item being typed in appears in place', (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['milk']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;
    final field = find.byKey(ValueKey('text:$id'));
    await tester.tap(field);
    await tester.pumpAndSettle();
    final controller = tester.widget<TextField>(field).controller!;
    // The caret after "milk", as if this person were about to carry on.
    controller.selection = const TextSelection.collapsed(offset: 4);

    // The other device adds to the same line.
    core.pushRemote(
      NoteView(
        title: core.current.title,
        items: [
          ItemView(
            id: id,
            text: 'milk and eggs',
            checked: false,
            order: '0000',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(controller.text, 'milk and eggs');
    // Nothing was typed here, so nothing was sent back over the other person.
    expect(core.edits, isEmpty);
    // And the caret stayed where it was, rather than jumping to the end.
    expect(controller.selection, const TextSelection.collapsed(offset: 4));
  });

  testWidgets('leaving an item after a remote edit does not put the old text '
      'back', (tester) async {
    final core = FakeNoteCore(items: const ['milk']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;
    final field = find.byKey(ValueKey('text:$id'));
    await tester.tap(field);
    await tester.pumpAndSettle();

    core.pushRemote(
      NoteView(
        title: core.current.title,
        items: [
          ItemView(
            id: id,
            text: 'milk and eggs',
            checked: false,
            order: '0000',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    // Tapping away commits; there is nothing newer to commit.
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(core.edits, isEmpty);
    expect(visibleItems(tester), ['milk and eggs']);
  });

  testWidgets('a line is remembered when its row is left, and a correction '
      'says what it replaces', (tester) async {
    final core = FakeNoteCore(items: const ['']);
    await pumpScreen(tester, core);
    final field = find.byKey(ValueKey('text:${core.current.items[0].id}'));
    Future<void> leaveWith(String text) async {
      await tester.tap(field);
      await tester.enterText(field, text);
      await tester.pumpAndSettle();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
    }

    await leaveWith('Mikl');
    await leaveWith('Milk');
    expect(core.remembered, [('Mikl', null), ('Milk', 'Mikl')]);
    expect(core.history, {'Milk': 1});
  });

  testWidgets("somebody else's edit is not remembered as this person's", (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['milk']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;
    final field = find.byKey(ValueKey('text:$id'));

    await core.remoteItemText(id, 'milk and eggs');
    await tester.pumpAndSettle();
    await tester.tap(field);
    await tester.pumpAndSettle();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(core.remembered, isEmpty);

    // What this person then types into it is theirs, and replaces the line as
    // it stood.
    await tester.tap(field);
    await tester.enterText(field, 'milk and bread');
    await tester.pumpAndSettle();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(core.remembered, [('milk and bread', 'milk and eggs')]);
  });

  testWidgets('typing on after a remote edit sends the merged line', (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['milk']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;
    final field = find.byKey(ValueKey('text:$id'));
    await tester.tap(field);
    await tester.pumpAndSettle();

    core.pushRemote(
      NoteView(
        title: core.current.title,
        items: [
          ItemView(
            id: id,
            text: 'milk and eggs',
            checked: false,
            order: '0000',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(field, 'milk and eggs, please');
    await tester.pumpAndSettle();
    expect(core.edits, contains('setItemText($id, milk and eggs, please)'));
  });

  testWidgets('a view from before the last write does not wind the row back', (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['milk']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;
    final field = find.byKey(ValueKey('text:$id'));
    await tester.tap(field);
    await tester.pumpAndSettle();
    final controller = tester.widget<TextField>(field).controller!;

    await tester.enterText(field, 'milk and');
    await tester.pumpAndSettle();
    final staleRev = core.rev;
    await tester.enterText(field, 'milk and eggs');
    await tester.pumpAndSettle();

    // A view published before the last write reaches the screen late, which is
    // what a relay delivers when two edits cross. It says something this row
    // really did say a moment ago — and is still older than what it says now.
    core.pushRemote(
      NoteView(
        title: core.current.title,
        items: [
          ItemView(id: id, text: 'milk and', checked: false, order: '0000'),
        ],
      ),
      rev: staleRev,
    );
    await tester.pumpAndSettle();

    expect(controller.text, 'milk and eggs');
    // And the caret is where the person left it, at the end.
    expect(controller.selection, const TextSelection.collapsed(offset: 13));
  });

  testWidgets('our own typing arriving after a remote edit does not undo it', (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['milk']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;
    final field = find.byKey(ValueKey('text:$id'));
    await tester.tap(field);
    await tester.pumpAndSettle();
    final controller = tester.widget<TextField>(field).controller!;

    await tester.enterText(field, 'milk and');
    await tester.pumpAndSettle();
    final ownRev = core.rev;

    // The other person's line lands and is shown.
    core.pushRemote(
      NoteView(
        title: core.current.title,
        items: [
          ItemView(
            id: id,
            text: 'milk and eggs, and bread',
            checked: false,
            order: '0000',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.text, 'milk and eggs, and bread');

    // This row's own view, published before that edit, reaches the screen late.
    // It is not news, and adopting it would type their line away.
    core.pushRemote(
      NoteView(
        title: core.current.title,
        items: [
          ItemView(id: id, text: 'milk and', checked: false, order: '0000'),
        ],
      ),
      rev: ownRev,
    );
    await tester.pumpAndSettle();

    expect(controller.text, 'milk and eggs, and bread');
    expect(visibleItems(tester), ['milk and eggs, and bread']);
  });

  testWidgets('a write the core rebased onto a peer edit is shown and kept', (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['milk']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;
    final field = find.byKey(ValueKey('text:$id'));
    await tester.tap(field);
    await tester.pumpAndSettle();
    final controller = tester.widget<TextField>(field).controller!;

    await tester.enterText(field, 'milk and');
    await tester.pumpAndSettle();
    final wroteAt = core.rev;

    // The core put this row's change onto a line that had moved meanwhile, so
    // the view for that write has the same revision as the write and says
    // something else. That merge is what to show, and what leaving sends from.
    core.pushRemote(
      NoteView(
        title: core.current.title,
        items: [
          ItemView(
            id: id,
            text: 'milk, eggs and',
            checked: false,
            order: '0000',
          ),
        ],
      ),
      rev: wroteAt,
    );
    await tester.pumpAndSettle();
    expect(controller.text, 'milk, eggs and');

    final editsBefore = core.edits.length;
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    // Leaving sends nothing: the field already holds what the core does.
    expect(core.edits.length, editsBefore);
  });

  testWidgets(
    'a remote delete of the row being typed in leaves nothing behind',
    (tester) async {
      final core = FakeNoteCore(items: const ['milk', 'bread']);
      await pumpScreen(tester, core);
      final milk = core.current.items[0].id;
      final bread = core.current.items[1].id;
      await tester.tap(find.byKey(ValueKey('text:$milk')));
      await tester.pumpAndSettle();

      core.pushRemote(
        NoteView(
          title: core.current.title,
          items: [
            ItemView(id: bread, text: 'bread', checked: false, order: '0000'),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(visibleItems(tester), ['bread']);
      expect(find.byKey(ValueKey('text:$milk')), findsNothing);
      // Nothing was written back for the row that is no longer there.
      expect(core.edits, isEmpty);
    },
  );

  testWidgets('leaving an item sends what was held for a pause', (
    tester,
  ) async {
    final library = FakeNoteLibrary();
    final id = await library.createNote();
    final core = library.core(id);
    await core.addItem('milk');
    await tester.pumpWidget(
      MaterialApp(
        home: NoteScreen(
          core: core,
          storage: FakeStorageHealth(),
          noteId: id,
          invites: library,
          library: library,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final field = find.byKey(ValueKey('text:${core.current.items[0].id}'));
    await tester.tap(field);
    await tester.pumpAndSettle();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(library.calls, contains('sendHeldEdits()'));
  });

  testWidgets('dragging an item reports the index the core expects', (
    tester,
  ) async {
    // ReorderableListView counts the target index with the dragged item still in
    // place; the core wants it without. Getting this wrong moves items one slot
    // off, which is the kind of bug that only shows up in a demo.
    final core = FakeNoteCore(items: const ['one', 'two', 'three']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;

    final state = tester.state<State<NoteScreen>>(find.byType(NoteScreen));
    final list = tester.widget<ReorderableListView>(
      find.byType(ReorderableListView),
    );
    expect(state, isNotNull);

    // Dragging item 0 down past item 2 arrives as (oldIndex: 0, newIndex: 2):
    // `onReorderItem` reports the target slot in the list without the dragged
    // item, which is the index the core wants.
    list.onReorderItem!(0, 2);
    await tester.pumpAndSettle();

    expect(core.edits, contains('moveItem($id, 2)'));
    expect(visibleItems(tester), ['two', 'three', 'one']);
  });

  testWidgets('dragging an item upwards passes the index through unchanged', (
    tester,
  ) async {
    final core = FakeNoteCore(items: const ['one', 'two', 'three']);
    await pumpScreen(tester, core);
    final id = core.current.items[2].id;

    final list = tester.widget<ReorderableListView>(
      find.byType(ReorderableListView),
    );
    list.onReorderItem!(2, 0);
    await tester.pumpAndSettle();

    expect(core.edits, contains('moveItem($id, 0)'));
    expect(visibleItems(tester), ['three', 'one', 'two']);
  });

  testWidgets('a dropped row is drawn where it landed before the core answers', (
    tester,
  ) async {
    // ReorderableListView expects the list to change in the frame the drop
    // lands. Drawn from the old view until the core's came back, the row snapped
    // back to where it was picked up and then jumped to the drop.
    final core = _SlowMoveCore(items: const ['one', 'two', 'three']);
    await pumpScreen(tester, core);
    final id = core.current.items[0].id;

    core.gate = Completer<void>();
    final list = tester.widget<ReorderableListView>(
      find.byType(ReorderableListView),
    );
    list.onReorderItem!(0, 2);
    await tester.pump();
    expect(visibleItems(tester), ['two', 'three', 'one']);
    expect(core.current.items.map((item) => item.text), [
      'one',
      'two',
      'three',
    ]);

    core.gate!.complete();
    for (var i = 0; i < 5; i++) {
      await tester.pump();
      expect(visibleItems(tester), ['two', 'three', 'one']);
    }
    await tester.pumpAndSettle();
    expect(core.edits, contains('moveItem($id, 2)'));
    expect(visibleItems(tester), ['two', 'three', 'one']);
  });

  testWidgets('a drop the core refuses goes back, and says so', (tester) async {
    final core = _SlowMoveCore(items: const ['one', 'two', 'three'])
      ..fail = true;
    await pumpScreen(tester, core);

    final list = tester.widget<ReorderableListView>(
      find.byType(ReorderableListView),
    );
    list.onReorderItem!(0, 2);
    await tester.pumpAndSettle();

    expect(visibleItems(tester), ['one', 'two', 'three']);
    expect(find.text("That item couldn't be moved."), findsOneWidget);
  });

  testWidgets('enter puts the new row in place in one edit, with no frame '
      'drawing it anywhere else', (tester) async {
    final core = FakeNoteCore(items: const ['milk', 'bread', 'eggs']);
    await pumpScreen(tester, core);
    final milk = core.current.items[0].id;

    await tester.showKeyboard(find.byKey(Key('text:$milk')));
    await tester.testTextInput.receiveAction(TextInputAction.next);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(visibleItems(tester), ['milk', '', 'bread', 'eggs']);
    }
    await tester.pumpAndSettle();

    expect(core.edits, ['insertItemAfter($milk, )']);
    expect(core.current.items.map((item) => item.text), [
      'milk',
      '',
      'bread',
      'eggs',
    ]);
  });

  testWidgets(
    '"Checklist item" adds the new row at the end, past a crossed-off '
    'one in the middle',
    (tester) async {
      // Crossed-off items keep their place in the order and are drawn in their
      // own block. Moving the new row to the first of them put it mid-list.
      final core = FakeNoteCore(items: const ['milk', 'bread', 'eggs']);
      await core.setChecked(core.current.items[1].id, true);
      core.edits.clear();
      await pumpScreen(tester, core);

      await tester.tap(find.byKey(const Key('add-list-entry')));
      await tester.pumpAndSettle();

      expect(visibleItems(tester), ['milk', 'eggs', '']);
      expect(core.edits, ['addItem()']);
      expect(focusedFieldText(tester), '');
    },
  );

  testWidgets('dragging beside a folded section never lands inside it', (
    tester,
  ) async {
    // Rows this device folded away are not drawn, so they are not places a
    // drop can land: counting them as targets is how a dragged row used to
    // vanish into the fold instead of appearing where it was dropped.
    final core = FakeNoteCore(items: const ['bread']);
    final dairy = await core.addHeading('Dairy');
    await core.addItem('milk');
    await core.addItem('cheese');
    await core.addHeading('Produce');
    await core.addItem('apples');
    await core.setCollapsed(dairy, true);
    await pumpScreen(tester, core);
    expect(visibleItems(tester), ['bread', 'apples']);

    final list = tester.widget<ReorderableListView>(
      find.byType(ReorderableListView),
    );
    // The drawn rows are bread, Dairy, Produce, apples; below apples is the
    // third slot in the list without bread.
    list.onReorderItem!(0, 3);
    await tester.pumpAndSettle();

    expect(visibleItems(tester), ['apples', 'bread']);
    expect(core.current.items.map((item) => item.text), [
      'Dairy',
      'milk',
      'cheese',
      'Produce',
      'apples',
      'bread',
    ], reason: 'bread is after the folded run, not inside it');
  });

  testWidgets('says so when an edit could not be kept', (tester) async {
    // The screen a person is typing into is the one that has to say it: a
    // warning only the note list draws is a warning they see after the edit
    // they have lost.
    final storage = FakeStorageHealth();
    addTearDown(storage.dispose);
    await pumpScreen(
      tester,
      FakeNoteCore(items: const ['milk']),
      storage: storage,
    );

    expect(find.byKey(const Key('storage-error')), findsNothing);

    storage.push('QuotaExceededError');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('storage-error')), findsOneWidget);

    // And the browser's own words are a tap away, for whoever can act on them.
    await tester.tap(find.byKey(const Key('storage-error')));
    await tester.pumpAndSettle();
    expect(find.text('QuotaExceededError'), findsOneWidget);
  });

  group('text notes', () {
    TextField bodyField(WidgetTester tester) =>
        tester.widget<TextField>(find.byKey(const Key('body-text')));

    testWidgets('switching an empty text note to checkboxes focuses one item', (
      tester,
    ) async {
      final core = FakeNoteCore(kind: NoteKind.text);
      await pumpScreen(tester, core);
      expect(core.edits, isEmpty);
      expect(visibleItems(tester), isEmpty);

      await tester.tap(find.byKey(const Key('kind-toggle')));
      await tester.pumpAndSettle();

      expect(core.edits, ['setKind(checklist)', 'addItem()']);
      expect(visibleItems(tester), ['']);
      expect(focusedFieldText(tester), '');
    });

    testWidgets('a text note is a body, with no list under it', (tester) async {
      await pumpScreen(
        tester,
        FakeNoteCore(kind: NoteKind.text, body: 'Call the plumber'),
      );
      expect(bodyField(tester).controller!.text, 'Call the plumber');
      expect(find.byKey(const Key('new-item-field')), findsNothing);
      expect(find.byTooltip('Show checkboxes'), findsOneWidget);
    });

    testWidgets('typing sends the body as it is typed', (tester) async {
      final core = FakeNoteCore(kind: NoteKind.text);
      await pumpScreen(tester, core);

      await tester.enterText(find.byKey(const Key('body-text')), 'milk');
      await tester.pumpAndSettle();
      expect(core.edits, ['editBodySplice(0, 0, milk)']);
      expect(core.current.body, 'milk');
    });

    testWidgets('the switch turns lines into items, and back', (tester) async {
      final core = FakeNoteCore(kind: NoteKind.text, body: 'milk\nbread\n');
      await pumpScreen(tester, core);

      await tester.tap(find.byKey(const Key('kind-toggle')));
      await tester.pumpAndSettle();
      expect(core.edits, ['setKind(checklist)']);
      expect(visibleItems(tester), ['milk', 'bread']);
      expect(find.byKey(const Key('body-text')), findsNothing);
      expect(find.byTooltip('Hide checkboxes'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kind-toggle')));
      await tester.pumpAndSettle();
      expect(bodyField(tester).controller!.text, '[ ] milk\n[ ] bread');
      expect(visibleItems(tester), isEmpty);
    });

    testWidgets('hiding and showing checkboxes keeps checked items', (
      tester,
    ) async {
      final core = FakeNoteCore(items: const ['milk', 'bread']);
      await core.setChecked(core.current.items.first.id, true);
      await pumpScreen(tester, core);

      await tester.tap(find.byKey(const Key('kind-toggle')));
      await tester.pumpAndSettle();
      expect(bodyField(tester).controller!.text, '[x] milk\n[ ] bread');

      await tester.tap(find.byKey(const Key('kind-toggle')));
      await tester.pumpAndSettle();
      expect(core.current.items.map((i) => i.checked), [true, false]);
      await showCrossedOff(tester);
      for (final item in core.current.items) {
        expect(
          tester.widget<Checkbox>(find.byKey(Key('check:${item.id}'))).value,
          item.checked,
        );
      }
    });

    testWidgets('a checklist that a merge left text on shows the text', (
      tester,
    ) async {
      // What the peer who was typing while this device converted sees: the
      // rule is that a merge never hides anything.
      final core = FakeNoteCore(items: const ['milk']);
      await pumpScreen(tester, core);
      core.pushRemote(
        NoteView(title: '', body: 'coffee', items: core.current.items),
      );
      await tester.pumpAndSettle();

      expect(bodyField(tester).controller!.text, 'coffee');
      expect(visibleItems(tester), ['milk']);
    });

    testWidgets('a text note that a merge left items on shows the items', (
      tester,
    ) async {
      final core = FakeNoteCore(kind: NoteKind.text, body: 'milk');
      await pumpScreen(tester, core);
      core.pushRemote(
        const NoteView(
          kind: NoteKind.text,
          title: '',
          body: 'milk',
          items: [
            ItemView(id: 'late', text: 'coffee', checked: false, order: 'a'),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(visibleItems(tester), ['coffee']);
    });

    testWidgets('someone else typing does not move the caret', (tester) async {
      final core = FakeNoteCore(kind: NoteKind.text, body: 'milk and bread');
      await pumpScreen(tester, core);
      final controller = bodyField(tester).controller!;
      // The caret after "milk", as if this person were about to type there.
      controller.selection = const TextSelection.collapsed(offset: 4);

      // The other device adds a word in front of it, and one after it.
      core.pushRemote(
        const NoteView(
          kind: NoteKind.text,
          title: '',
          body: 'oat milk and bread',
          items: [],
        ),
      );
      await tester.pumpAndSettle();
      expect(controller.text, 'oat milk and bread');
      expect(controller.selection, const TextSelection.collapsed(offset: 8));

      core.pushRemote(
        const NoteView(
          kind: NoteKind.text,
          title: '',
          body: 'oat milk and rye bread',
          items: [],
        ),
      );
      await tester.pumpAndSettle();
      expect(controller.selection, const TextSelection.collapsed(offset: 8));
      expect(core.edits, isEmpty);
    });

    testWidgets('a remote edit waits until this person pauses', (tester) async {
      final core = FakeNoteCore(kind: NoteKind.text, body: 'milk');
      await pumpScreen(tester, core);
      final field = find.byKey(const Key('body-text'));
      final controller = bodyField(tester).controller!;

      await tester.enterText(field, 'milk and');

      // The other device's line arrives between two keystrokes. Taking it now
      // would move the words under the caret, so it waits for a pause.
      core.pushRemote(
        const NoteView(
          kind: NoteKind.text,
          title: '',
          body: 'milk and eggs',
          items: [],
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(controller.text, 'milk and');
      expect(controller.selection, const TextSelection.collapsed(offset: 8));

      // A pause, and it lands, with this person's text still in it.
      await tester.pump(typingGrace);
      await tester.pumpAndSettle();
      expect(controller.text, 'milk and eggs');
    });

    testWidgets('a body view from before the last send does not wind back', (
      tester,
    ) async {
      final core = FakeNoteCore(kind: NoteKind.text, body: 'milk');
      await pumpScreen(tester, core);
      final controller = bodyField(tester).controller!;
      final field = find.byKey(const Key('body-text'));
      await tester.enterText(field, 'milk and');
      await tester.pumpAndSettle();
      final staleRev = core.rev;
      await tester.enterText(field, 'milk and eggs');
      await tester.pumpAndSettle();

      // Published before this person's last keystroke, delivered after it.
      core.pushRemote(
        const NoteView(
          kind: NoteKind.text,
          title: '',
          body: 'milk and',
          items: [],
        ),
        rev: staleRev,
      );
      await tester.pumpAndSettle();

      expect(controller.text, 'milk and eggs');
      expect(controller.selection, const TextSelection.collapsed(offset: 13));
    });
  });

  group('sections', () {
    /// A list with one section and two rows in it.
    Future<(FakeNoteCore, String)> sections(WidgetTester tester) async {
      final core = FakeNoteCore(items: const []);
      final heading = await core.addHeading('Dairy');
      await core.addItem('milk');
      await core.addItem('cheese');
      await pumpScreen(tester, core);
      return (core, heading);
    }

    testWidgets('a heading is drawn without a checkbox and counts its rows', (
      tester,
    ) async {
      final (_, heading) = await sections(tester);

      expect(
        find.byKey(Key('heading-text:$heading')),
        findsOneWidget,
        reason: 'the heading is a row like any other',
      );
      expect(find.byType(Checkbox), findsNWidgets(2));
      expect(find.text('0 of 2'), findsOneWidget);
      expect(visibleItems(tester), ['milk', 'cheese']);
    });

    testWidgets('folding a section hides its rows on this device only', (
      tester,
    ) async {
      final (core, heading) = await sections(tester);

      await tester.tap(find.byKey(Key('fold:$heading')));
      await tester.pumpAndSettle();

      expect(visibleItems(tester), isEmpty);
      expect(find.byKey(Key('heading-text:$heading')), findsOneWidget);
      // The fold reached the core, which is what keeps it across a relaunch;
      // it is a local row, so nothing about it is an edit to the note.
      expect(await core.collapsed(), {heading});
      expect(
        core.edits.where((edit) => edit.startsWith('setHeading')),
        isEmpty,
      );

      await tester.tap(find.byKey(Key('fold:$heading')));
      await tester.pumpAndSettle();
      expect(visibleItems(tester), ['milk', 'cheese']);
    });

    testWidgets('typing a hash and a space turns a row into a heading', (
      tester,
    ) async {
      final core = FakeNoteCore(items: const []);
      await pumpScreen(tester, core);

      await tester.enterText(
        find.byKey(Key('text:${core.current.items.single.id}')),
        '# Dairy',
      );
      // Leaving the row is what settles a line.
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();

      final item = core.current.items.first;
      expect(item.heading, isTrue);
      expect(item.text, 'Dairy');
      expect(core.edits, contains('setHeading(${item.id}, true)'));
    });

    testWidgets('removing a heading keeps the rows under it', (tester) async {
      final (core, heading) = await sections(tester);

      await tester.tap(find.byKey(Key('heading-menu:$heading')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove heading'));
      await tester.pumpAndSettle();

      expect(core.current.items.map((i) => i.text), ['milk', 'cheese']);
      expect(core.current.items.any((i) => i.heading), isFalse);
      expect(visibleItems(tester), ['milk', 'cheese']);
    });

    testWidgets('turning a heading into an item keeps it where it was', (
      tester,
    ) async {
      final (core, heading) = await sections(tester);

      await tester.tap(find.byKey(Key('heading-menu:$heading')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Turn into item'));
      await tester.pumpAndSettle();

      expect(core.current.items.first.text, 'Dairy');
      expect(core.current.items.first.heading, isFalse);
      expect(visibleItems(tester), ['Dairy', 'milk', 'cheese']);
    });

    testWidgets('a row crossed off says which section it came from', (
      tester,
    ) async {
      final (core, heading) = await sections(tester);
      await tester.tap(find.byKey(Key('check:${core.current.items[1].id}')));
      await tester.pumpAndSettle();
      await showCrossedOff(tester);

      // The section is folded open, so the crossed-off row is drawn with it.
      expect(visibleItems(tester), ['cheese', 'milk']);
      expect(
        find.byKey(const ValueKey('crossed-section:Dairy')),
        findsOneWidget,
      );
      expect(find.text('Crossed off items (1)'), findsOneWidget);
      expect(find.byKey(Key('count:$heading')), findsOneWidget);
      expect(find.text('1 of 2'), findsOneWidget);
    });

    testWidgets('the section row adds a heading, focused', (tester) async {
      final core = FakeNoteCore(items: const ['milk']);
      await pumpScreen(tester, core);

      await tester.tap(find.byKey(const Key('add-section')));
      await tester.pumpAndSettle();

      expect(core.current.items.last.heading, isTrue);
      expect(focusedFieldText(tester), '');
      expect(
        find.byKey(Key('heading-text:${core.current.items.last.id}')),
        findsOneWidget,
      );
    });
  });

  group('what this person adds over and over', () {
    final bar = find.byKey(const Key('suggestion-bar'));
    Finder field(String id) => find.byKey(ValueKey('text:$id'));
    Finder chip(String line) => find.byKey(Key('suggestion:$line'));
    List<String> offered(WidgetTester tester) => [
      for (final chip in tester.widgetList<ActionChip>(find.byType(ActionChip)))
        (chip.label as Text).data!,
    ];

    /// A list with Milk, Mint and Bread crossed off on it, best first.
    Future<_SlowSuggestCore> groceries(
      WidgetTester tester, {
      List<String> items = const ['tea', 'rice'],
    }) async {
      final core = _SlowSuggestCore(items: items);
      for (final (line, times) in [('Milk', 3), ('Mint', 2), ('Bread', 1)]) {
        await core.setChecked(await core.addItem(line), true);
        for (var i = 0; i < times; i++) {
          await core.rememberItem(line);
        }
      }
      core
        ..remembered.clear()
        ..edits.clear();
      await pumpScreen(tester, core);
      return core;
    }

    /// Enter at the end of [id]'s line, which is how a new row is made.
    Future<void> enter(WidgetTester tester, String id) async {
      await tester.tap(field(id));
      await tester.pump();
      await tester.testTextInput.receiveAction(TextInputAction.next);
      await tester.pumpAndSettle();
    }

    Future<void> newRow(WidgetTester tester) async {
      await tester.tap(find.byKey(const Key('add-list-entry')));
      await tester.pumpAndSettle();
    }

    testWidgets('a blank row is offered it, and typing narrows it', (
      tester,
    ) async {
      await groceries(tester);
      expect(bar, findsNothing);
      await newRow(tester);
      expect(offered(tester), ['Milk', 'Mint', 'Bread']);

      tester.testTextInput.enterText('mi');
      await tester.pumpAndSettle();
      expect(offered(tester), ['Milk', 'Mint']);
      tester.testTextInput.enterText('min');
      await tester.pumpAndSettle();
      expect(offered(tester), ['Mint']);

      // Nothing left to offer: the toolbar is back.
      tester.testTextInput.enterText('minced');
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      expect(find.byKey(const Key('kind-toggle')).hitTestable(), findsOne);
    });

    for (final scale in [1.0, 2.0, 3.0]) {
      testWidgets('the bar is as high as the toolbar and moves no row, at '
          '$scale times the text size', (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final core = await groceries(tester);
        await newRow(tester);
        tester.testTextInput.enterText('zz');
        await tester.pumpAndSettle();
        expect(bar, findsNothing);
        List<Rect> rows() => [
          for (final item in core.current.items.where((i) => !i.checked))
            tester.getRect(field(item.id)),
          tester.getRect(find.byKey(const Key('add-list-entry'))),
          tester.getRect(find.byKey(const Key('kind-toggle'))),
        ];
        final before = rows();

        tester.testTextInput.enterText('');
        await tester.pumpAndSettle();
        expect(bar, findsOne);
        expect(
          tester.getSize(bar).height,
          tester.getSize(find.byKey(const Key('kind-toggle'))).height,
        );
        final (chips, whole) = (
          tester.getRect(chip('Milk')),
          tester.getRect(bar),
        );
        expect(chips.top, greaterThanOrEqualTo(whole.top));
        expect(chips.bottom, lessThanOrEqualTo(whole.bottom));
        expect(rows(), before);
      });
    }

    testWidgets('a row that had words is not being added', (tester) async {
      final core = await groceries(tester, items: ['mi']);
      final id = core.current.items.first.id;
      await tester.tap(field(id));
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      tester.testTextInput.enterText('mil');
      await tester.pumpAndSettle();
      expect(bar, findsNothing);

      // Emptied, it is a row to fill like any other.
      tester.testTextInput.enterText('');
      await tester.pumpAndSettle();
      expect(offered(tester), ['Milk', 'Mint', 'Bread']);
      tester.testTextInput.enterText('mi');
      await tester.pumpAndSettle();
      expect(offered(tester), ['Milk', 'Mint']);
    });

    testWidgets('nothing is offered with the caret inside the line', (
      tester,
    ) async {
      await groceries(tester);
      await newRow(tester);
      tester.testTextInput.enterText('mi');
      await tester.pumpAndSettle();
      expect(bar, findsOne);

      Future<void> caret(int at) async {
        tester.testTextInput.updateEditingValue(
          TextEditingValue(
            text: 'mi',
            selection: TextSelection.collapsed(offset: at),
          ),
        );
        await tester.pumpAndSettle();
      }

      await caret(1);
      expect(bar, findsNothing);
      await caret(2);
      expect(offered(tester), ['Milk', 'Mint']);
    });

    testWidgets('a heading, a crossed-off row and a text note get none', (
      tester,
    ) async {
      final core = await groceries(tester);
      await tester.tap(find.byKey(const Key('add-section')));
      await tester.pumpAndSettle();
      expect(focusedFieldText(tester), '');
      expect(bar, findsNothing);

      await showCrossedOff(tester);
      final crossed = core.current.items.firstWhere((i) => i.checked).id;
      await tester.ensureVisible(field(crossed));
      await tester.tap(field(crossed));
      await tester.pumpAndSettle();
      tester.testTextInput.enterText('');
      await tester.pumpAndSettle();
      expect(focusedFieldText(tester), '');
      expect(bar, findsNothing);

      await core.setKind(NoteKind.text);
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      expect(core.asked, isEmpty);
    });

    testWidgets("somebody else's edit to the row being added is no trouble", (
      tester,
    ) async {
      final core = await groceries(tester);
      await newRow(tester);
      tester.testTextInput.enterText('mi');
      await tester.pumpAndSettle();
      expect(bar, findsOne);

      // Theirs lands after the caret, which is then inside the line. It comes
      // with the view, so while the note is being built.
      await core.remoteItemText(core.current.items.last.id, 'mi and more');
      await tester.pumpAndSettle();
      expect(focusedFieldText(tester), 'mi and more');
      expect(bar, findsNothing);
    });

    testWidgets('only the newest prefix waits, and a late answer is dropped', (
      tester,
    ) async {
      final core = await groceries(tester);
      core.gate = Completer<void>();
      await newRow(tester);
      for (final text in ['m', 'mi', 'min']) {
        tester.testTextInput.enterText(text);
        await tester.pump();
      }
      expect(core.asked, [''], reason: 'one question at a time');
      expect(bar, findsNothing);

      final first = core.gate!;
      core.gate = Completer<void>();
      first.complete();
      await tester.pump();
      await tester.pump();
      expect(core.asked, ['', 'min']);
      expect(bar, findsNothing, reason: 'the answer was about a blank row');

      core.gate!.complete();
      core.gate = null;
      await tester.pumpAndSettle();
      expect(offered(tester), ['Mint']);
    });

    testWidgets('an answer for a row that was left is dropped', (tester) async {
      final core = await groceries(tester);
      core.gate = Completer<void>();
      await newRow(tester);
      await tester.tap(field(core.current.items.first.id));
      await tester.pump();
      core.gate!.complete();
      await tester.pumpAndSettle();
      expect(focusedFieldText(tester), 'tea');
      expect(bar, findsNothing);
    });

    testWidgets('one tap fills the row and opens the next one under it', (
      tester,
    ) async {
      final core = await groceries(tester);
      // In the middle of the list, and inside a section.
      await core.setHeading(await core.addHeading('Later'), true);
      await tester.pumpAndSettle();
      await enter(tester, core.current.items.first.id);
      final row = core.current.items[1].id;
      tester.testTextInput.enterText('mi');
      await tester.pumpAndSettle();
      core
        ..edits.clear()
        ..remembered.clear();

      await tester.tap(chip('Milk'));
      await tester.pumpAndSettle();

      final items = core.current.items;
      expect(items.map((i) => i.text).take(4), ['tea', 'Milk', '', 'rice']);
      expect(items[1].id, row);
      expect(core.edits, [
        'setItemText($row, Milk)',
        'insertItemAfter($row, )',
      ]);
      expect(core.remembered, [('Milk', null)], reason: 'once');

      // Straight on with the next: it has the keyboard, which never closed,
      // and is offered what is left.
      expect(focusedFieldText(tester), '');
      final next = find.byWidgetPredicate(
        (w) => w is TextField && (w.focusNode?.hasFocus ?? false),
      );
      expect(
        tester.getTopLeft(next).dy,
        inExclusiveRange(
          tester.getTopLeft(find.text('Milk').first).dy,
          tester.getTopLeft(find.text('rice')).dy,
        ),
      );
      expect(tester.testTextInput.isVisible, isTrue);
      expect(offered(tester), ['Mint', 'Bread']);
    });

    testWidgets('a tap on a suggestion is not a tap outside the row', (
      tester,
    ) async {
      final core = await groceries(tester);
      await newRow(tester);
      final row = core.current.items.last.id;
      // A mouse is what closes the keyboard on a tap outside, here and in a
      // phone's browser.
      final finger = await tester.startGesture(
        tester.getCenter(chip('Milk')),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(tester.widget<TextField>(field(row)).focusNode!.hasFocus, isTrue);
      await finger.up();
      await tester.pumpAndSettle();
      expect(
        core.current.items.any((i) => i.id == row && i.text == 'Milk'),
        isTrue,
      );
    });

    testWidgets('a row the core has not made yet keeps the words', (
      tester,
    ) async {
      final core = await groceries(tester);
      final first = core.current.items.first.id;
      core.insertGate = Completer<void>();
      await enter(tester, first);
      expect(core.current.items.map((i) => i.text).take(2), ['tea', 'rice']);
      await tester.tap(chip('Milk'));
      await tester.pump();
      await tester.pump();
      core.insertGate!.complete();
      core.insertGate = null;
      await tester.pumpAndSettle();

      expect(core.current.items.map((i) => i.text).take(4), [
        'tea',
        'Milk',
        '',
        'rice',
      ]);
      expect(core.remembered, [('Milk', null)]);
    });

    testWidgets('two quick taps fill one row', (tester) async {
      final core = await groceries(tester);
      await newRow(tester);
      core.gate = Completer<void>();
      final at = tester.getCenter(chip('Milk'));
      await tester.tapAt(at);
      await tester.pump();
      await tester.pump();
      // Still the last row's suggestions, so this belongs to no row.
      await tester.tapAt(at);
      await tester.pump();
      core.gate!.complete();
      core.gate = null;
      await tester.pumpAndSettle();
      expect(core.current.items.where((i) => !i.checked).map((i) => i.text), [
        'tea',
        'rice',
        'Milk',
        '',
      ]);
    });

    testWidgets('closing brings the toolbar back until the next row', (
      tester,
    ) async {
      final core = await groceries(tester);
      await newRow(tester);
      await tester.tap(find.byKey(const Key('close-suggestions')));
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      expect(focusedFieldText(tester), '', reason: 'the keyboard stays');
      expect(tester.testTextInput.isVisible, isTrue);
      tester.testTextInput.enterText('mi');
      await tester.pumpAndSettle();
      expect(bar, findsNothing);

      await enter(tester, core.current.items.last.id);
      expect(offered(tester), ['Milk', 'Mint', 'Bread']);
    });

    testWidgets('what is crossed off meanwhile is offered', (tester) async {
      final core = await groceries(tester);
      await newRow(tester);
      await tester.tap(find.byKey(Key('check:${core.current.items.first.id}')));
      await tester.pumpAndSettle();
      expect(offered(tester), contains('tea'));
    });

    testWidgets('crossing off the row being added to takes the bar away', (
      tester,
    ) async {
      final core = await groceries(tester);
      await showCrossedOff(tester);
      await newRow(tester);
      tester.testTextInput.enterText('mi');
      await tester.pumpAndSettle();
      expect(bar, findsOne);
      final row = core.current.items.last.id;
      await tester.tap(find.byKey(Key('check:$row')));
      await tester.pumpAndSettle();
      expect(focusedFieldText(tester), 'mi', reason: 'it keeps the keyboard');
      expect(bar, findsNothing);
    });

    testWidgets('leaving the list gives the toolbar back', (tester) async {
      await groceries(tester);
      await newRow(tester);
      expect(bar, findsOne);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
    });

    testWidgets('each suggestion is a button that says its line', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await groceries(tester);
      await newRow(tester);
      for (final line in ['Milk', 'Mint', 'Bread']) {
        expect(
          tester.getSemantics(chip(line)),
          isSemantics(label: line, isButton: true, hasTapAction: true),
        );
      }
      // The toolbar behind the bar is not there for a screen reader either.
      expect(find.bySemanticsLabel('Hide checkboxes'), findsNothing);
      semantics.dispose();
    });

    group('on desktop', () {
      final desktop = TargetPlatformVariant.desktop();
      final menu = find.byKey(const Key('suggestion-menu'));
      final focused = find.byWidgetPredicate(
        (w) => w is TextField && (w.focusNode?.hasFocus ?? false),
      );
      List<String> inMenu(WidgetTester tester) => [
        for (final text in tester.widgetList<Text>(
          find.descendant(of: menu, matching: find.byType(Text)),
        ))
          text.data!,
      ];
      String? chosen(WidgetTester tester) => tester
          .widgetList<Semantics>(
            find.descendant(of: menu, matching: find.byType(Semantics)),
          )
          .indexed
          .where((each) => each.$2.properties.selected ?? false)
          .map(
            (each) => tester
                .widget<Text>(
                  find.descendant(
                    of: find.byWidget(each.$2),
                    matching: find.byType(Text),
                  ),
                )
                .data,
          )
          .firstOrNull;
      Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
        await tester.sendKeyEvent(key);
        await tester.pumpAndSettle();
      }

      Future<void> pressEnter(WidgetTester tester) async {
        await tester.testTextInput.receiveAction(TextInputAction.next);
        await tester.pumpAndSettle();
      }

      Future<void> type(WidgetTester tester, String text) async {
        tester.testTextInput.enterText(text);
        await tester.pumpAndSettle();
      }

      testWidgets('a blank row opens no menu, a letter or Down does', (
        tester,
      ) async {
        await groceries(tester);
        await newRow(tester);
        expect(menu, findsNothing);
        expect(bar, findsNothing);

        await press(tester, LogicalKeyboardKey.arrowDown);
        expect(inMenu(tester), ['Milk', 'Mint', 'Bread']);
        expect(chosen(tester), isNull);

        await type(tester, 'mi');
        expect(inMenu(tester), ['Milk', 'Mint']);
        await type(tester, 'min');
        expect(inMenu(tester), ['Mint']);
        await type(tester, 'minced');
        expect(menu, findsNothing);
        await type(tester, '');
        expect(menu, findsNothing);
        await type(tester, 'b');
        expect(inMenu(tester), ['Bread']);
      }, variant: desktop);

      testWidgets('Down and Up move, and Up from the first chooses nothing', (
        tester,
      ) async {
        await groceries(tester);
        await newRow(tester);
        await type(tester, 'mi');
        expect(chosen(tester), isNull);
        final steps = [
          (LogicalKeyboardKey.arrowDown, 'Milk'),
          (LogicalKeyboardKey.arrowDown, 'Mint'),
          (LogicalKeyboardKey.arrowDown, 'Mint'),
          (LogicalKeyboardKey.arrowUp, 'Milk'),
          (LogicalKeyboardKey.arrowUp, null),
          (LogicalKeyboardKey.arrowDown, 'Milk'),
        ];
        for (final (key, line) in steps) {
          await press(tester, key);
          expect(chosen(tester), line);
          expect(focusedFieldText(tester), 'mi', reason: 'the row is focused');
        }
        // More letters are another question: nothing is chosen in the answer.
        await type(tester, 'mil');
        expect(inMenu(tester), ['Milk']);
        expect(chosen(tester), isNull);
      }, variant: desktop);

      testWidgets('Enter takes the chosen line and opens the next row', (
        tester,
      ) async {
        final core = await groceries(tester);
        await newRow(tester);
        final row = core.current.items.last.id;
        await type(tester, 'mi');
        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.arrowDown);
        core.edits.clear();
        await pressEnter(tester);

        expect(core.edits, [
          'setItemText($row, Mint)',
          'insertItemAfter($row, )',
        ]);
        expect(core.remembered, [('Mint', null)]);
        expect(focusedFieldText(tester), '');
        expect(menu, findsNothing);
      }, variant: desktop);

      testWidgets('Enter with nothing chosen is Enter as ever', (tester) async {
        final core = await groceries(tester);
        await newRow(tester);
        await type(tester, 'mi');
        expect(menu, findsOne);
        await pressEnter(tester);
        expect(core.current.items.where((i) => !i.checked).map((i) => i.text), [
          'tea',
          'rice',
          'mi',
          '',
        ]);
        expect(menu, findsNothing);
      }, variant: desktop);

      testWidgets('Escape closes it until the text changes', (tester) async {
        await groceries(tester);
        await newRow(tester);
        await type(tester, 'm');
        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.escape);
        expect(menu, findsNothing);
        expect(focusedFieldText(tester), 'm');
        await press(tester, LogicalKeyboardKey.arrowDown);
        expect(menu, findsNothing);
        await type(tester, 'mi');
        expect(inMenu(tester), ['Milk', 'Mint']);
        expect(chosen(tester), isNull);
      }, variant: desktop);

      testWidgets('Tab goes where it went, and not into the menu', (
        tester,
      ) async {
        await groceries(tester);
        await newRow(tester);
        Future<Rect> afterTab() async {
          await press(tester, LogicalKeyboardKey.tab);
          return tester.getRect(
            find.byElementPredicate(
              (e) => e == FocusManager.instance.primaryFocus!.context,
            ),
          );
        }

        await type(tester, 'zz');
        expect(menu, findsNothing);
        final without = await afterTab();
        await tester.tap(find.text('zz'));
        await type(tester, '');
        await type(tester, 'mi');
        expect(menu, findsOne);
        expect(await afterTab(), without);
        expect(menu, findsNothing);
      }, variant: desktop);

      testWidgets('an input method keeps its keys', (tester) async {
        await groceries(tester);
        await newRow(tester);
        await type(tester, 'mi');
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: 'mi',
            selection: TextSelection.collapsed(offset: 2),
            composing: TextRange(start: 0, end: 2),
          ),
        );
        await tester.pumpAndSettle();
        expect(menu, findsOne);
        await press(tester, LogicalKeyboardKey.arrowDown);
        expect(chosen(tester), isNull);
        await press(tester, LogicalKeyboardKey.escape);
        expect(menu, findsOne);
      }, variant: desktop);

      testWidgets('it lies over the rows, moves none, and stays at its row', (
        tester,
      ) async {
        final core = await groceries(
          tester,
          items: [for (var i = 0; i < 30; i++) 'line $i'],
        );
        await enter(tester, core.current.items[2].id);
        List<Rect> rows() => [
          for (final i in [0, 1, 2, 3, 4, 5])
            tester.getRect(find.text('line $i')),
        ];
        final before = rows();
        await type(tester, 'mi');
        expect(rows(), before);
        final below =
            tester.getTopLeft(menu).dy - tester.getBottomLeft(focused).dy;
        expect(below, inInclusiveRange(0, 1));
        expect(
          tester.getRect(menu).overlaps(tester.getRect(find.text('line 3'))),
          isTrue,
        );

        final was = tester.getTopLeft(menu).dy;
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: tester.getCenter(find.text('line 5')),
            scrollDelta: const Offset(0, 60),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(menu).dy, was - 60);
        expect(
          tester.getTopLeft(menu).dy - tester.getBottomLeft(focused).dy,
          below,
        );
      }, variant: desktop);

      testWidgets('at the foot of the window it opens upwards', (tester) async {
        final core = await groceries(
          tester,
          items: [for (var i = 0; i < 30; i++) 'line $i'],
        );
        // Enough of them that they do not fit under the last row.
        for (final line in ['Mango', 'Melon', 'Mustard']) {
          await core.setChecked(await core.addItem(line), true);
        }
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.byKey(const Key('add-list-entry')),
          200,
          scrollable: find
              .descendant(
                of: find.byType(ReorderableListView),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await newRow(tester);
        await type(tester, 'm');
        expect(inMenu(tester), hasLength(5));
        expect(tester.getTopLeft(menu).dy, greaterThanOrEqualTo(0));
        expect(
          tester.getBottomLeft(menu).dy,
          lessThanOrEqualTo(tester.getTopLeft(focused).dy + 1),
        );
      }, variant: desktop);

      testWidgets('a click takes a line without leaving the row first', (
        tester,
      ) async {
        final core = await groceries(tester);
        await newRow(tester);
        final row = core.current.items.last.id;
        await type(tester, 'mi');
        // Chosen with the keys, but it is the click that counts.
        await press(tester, LogicalKeyboardKey.arrowDown);
        final mouse = await tester.startGesture(
          tester.getCenter(chip('Mint')),
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump();
        expect(focusedFieldText(tester), 'mi');
        await mouse.up();
        await tester.pumpAndSettle();
        expect(core.current.items.singleWhere((i) => i.id == row).text, 'Mint');
        expect(focusedFieldText(tester), '');
        expect(core.remembered, [('Mint', null)]);
      }, variant: desktop);

      testWidgets('a screen reader hears how many, and then each', (
        tester,
      ) async {
        await groceries(tester);
        await newRow(tester);
        tester.takeAnnouncements();
        List<String> said() => [
          for (final each in tester.takeAnnouncements()) each.message,
        ];
        await type(tester, 'm');
        expect(said(), ['2 suggestions']);
        await type(tester, 'mi');
        expect(said(), isEmpty, reason: 'once, when it opens');
        await press(tester, LogicalKeyboardKey.arrowDown);
        expect(said(), ['Milk, 1 of 2']);
        await press(tester, LogicalKeyboardKey.arrowDown);
        expect(said(), ['Mint, 2 of 2']);
        await press(tester, LogicalKeyboardKey.arrowDown);
        expect(said(), isEmpty, reason: 'it did not move');
      }, variant: desktop);

      testWidgets('crossing the row off closes it', (tester) async {
        final core = await groceries(tester);
        await showCrossedOff(tester);
        await newRow(tester);
        await type(tester, 'mi');
        expect(menu, findsOne);
        await tester.tap(
          find.byKey(Key('check:${core.current.items.last.id}')),
        );
        await tester.pumpAndSettle();
        expect(core.current.items.last.checked, isTrue);
        expect(menu, findsNothing);
      }, variant: desktop);
    });

    testWidgets('leaving a row remembers what was typed into it', (
      tester,
    ) async {
      final core = FakeNoteCore(items: const []);
      await pumpScreen(tester, core);

      await tester.enterText(
        find.byKey(Key('text:${core.current.items.single.id}')),
        'Oat milk',
      );
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();

      expect(core.history['Oat milk'], 1);
    });

    testWidgets('opening a row and leaving it remembers nothing', (
      tester,
    ) async {
      final core = FakeNoteCore(items: const ['milk']);
      await pumpScreen(tester, core);

      await tester.tap(find.byKey(Key('text:${core.current.items.single.id}')));
      await tester.pumpAndSettle();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();

      expect(core.history, isEmpty, reason: 'nothing was added');
    });
  });
}

/// The text of whichever item field has the keyboard, or null.
String? focusedFieldText(WidgetTester tester) => tester
    .widgetList<TextField>(find.byType(TextField))
    .where((field) => field.focusNode?.hasFocus ?? false)
    .map((field) => field.controller?.text)
    .firstOrNull;

TextSelection? focusedSelection(WidgetTester tester) => tester
    .widgetList<TextField>(find.byType(TextField))
    .where((field) => field.focusNode?.hasFocus ?? false)
    .map((field) => field.controller?.selection)
    .firstOrNull;

/// A core whose title write comes back later, so a test can look at the field
/// while its own edit is still on its way.
class _SlowTitleCore extends FakeNoteCore {
  _SlowTitleCore({super.title, super.items});

  Completer<void>? gate;

  @override
  Future<void> setTitle(String title) async {
    await gate?.future;
    await super.setTitle(title);
  }
}

/// A core whose note has left the device, as the real one answers once the
/// library has forgotten it.
class _GoneCore extends FakeNoteCore {
  bool gone = false;

  @override
  NoteView get current {
    if (gone) throw StateError('unknown note');
    return super.current;
  }
}

/// A core that moves items only when told to, or not at all, so a test can look
/// at the frames between a drop and the core's answer.
class _SlowMoveCore extends FakeNoteCore {
  _SlowMoveCore({super.items});

  Completer<void>? gate;
  bool fail = false;

  @override
  Future<void> moveItem(String itemId, int toIndex) async {
    await gate?.future;
    if (fail) throw StateError('refused');
    return super.moveItem(itemId, toIndex);
  }
}

/// A core that answers for suggestions, and makes the row Enter asks for, only
/// when told to.
class _SlowSuggestCore extends FakeNoteCore {
  _SlowSuggestCore({super.items});

  Completer<void>? gate;
  Completer<void>? insertGate;

  /// Every prefix the screen has asked about.
  final List<String> asked = [];

  @override
  Future<List<String>> suggestions(String prefix, {int limit = 5}) async {
    asked.add(prefix);
    await gate?.future;
    return super.suggestions(prefix, limit: limit);
  }

  @override
  Future<String> insertItemAfter(String itemId, String text) async {
    await insertGate?.future;
    return super.insertItemAfter(itemId, text);
  }
}

/// A core that makes items only when told to, so a test can type into the
/// time it takes.
class _SlowAddCore extends FakeNoteCore {
  _SlowAddCore({super.items});

  Completer<void>? gate;

  @override
  Future<String> addItem(String text) async {
    await gate?.future;
    return super.addItem(text);
  }

  @override
  Future<String> insertItemAfter(String afterId, String text) async {
    await gate?.future;
    return super.insertItemAfter(afterId, text);
  }

  @override
  Future<({String id, int rev})> splitItem(
    String itemId,
    String from,
    String head,
    String tail,
  ) async {
    await gate?.future;
    return super.splitItem(itemId, from, head, tail);
  }

  /// A new text comes back later, as it does across the bridge — by when the
  /// field it was typed for may already have the keyboard.
  @override
  Future<int> setItemText(String itemId, String text) async {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    return super.setItemText(itemId, text);
  }

  @override
  Future<int> editItemText(String itemId, String from, String to) async {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    return super.editItemText(itemId, from, to);
  }
}
