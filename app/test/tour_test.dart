/// The tour over the note list: it points at real controls, lets the ones it
/// says to try be tried, and is over when it is skipped.
library;

import 'package:easynotes/core/relay_profiles.dart';
import 'package:easynotes/core/relay_session.dart';
import 'package:easynotes/main.dart';
import 'package:easynotes/ui/note_list_screen.dart';
import 'package:easynotes/ui/note_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_note_library.dart';

void main() {
  Future<FakeNoteLibrary> pumpTour(WidgetTester tester, {String? link}) async {
    final library = FakeNoteLibrary();
    await tester.pumpWidget(
      MaterialApp(
        home: NoteListScreen(
          library: library,
          startTour: true,
          initialInviteLink: link,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return library;
  }

  Finder stop(int number) => find.byKey(ValueKey('tour-stop-$number'));

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.tap(find.byKey(Key(key)));
    await tester.pumpAndSettle();
  }

  testWidgets('Next walks every stop and Done ends it', (tester) async {
    await pumpTour(tester);
    for (var number = 1; number <= 5; number++) {
      expect(stop(number), findsOneWidget);
      expect(find.text('$number of 5'), findsOneWidget);
      // The note types are open for their own stop and for no other.
      expect(
        find.byKey(const Key('new-list-button')),
        number == 2 ? findsOneWidget : findsNothing,
      );
      await tap(tester, 'tour-next');
    }
    expect(find.byKey(const Key('tour-scrim')), findsNothing);
    await tap(tester, 'new-note-button');
    expect(find.byKey(const Key('new-list-button')), findsOneWidget);
  });

  testWidgets('Skip and Back both end it without leaving the app', (
    tester,
  ) async {
    await pumpTour(tester);
    await tap(tester, 'tour-next');
    await tap(tester, 'tour-skip');
    expect(find.byKey(const Key('tour-scrim')), findsNothing);
    expect(find.byKey(const Key('new-list-button')), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await pumpTour(tester);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('tour-scrim')), findsNothing);
    expect(find.byKey(const Key('exit-dialog')), findsNothing);
  });

  testWidgets('a note made on the way is made, and the tour waits for it', (
    tester,
  ) async {
    final library = await pumpTour(tester);
    await tap(tester, 'new-note-button');
    expect(stop(2), findsOneWidget);
    await tap(tester, 'new-list-button');
    expect(library.calls, contains('createNote()'));
    expect(find.byType(NoteScreen), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(stop(3), findsOneWidget);
  });

  testWidgets('only the control a stop says to try can be used', (
    tester,
  ) async {
    await pumpTour(tester);
    // Dimmed: the search bar does not answer.
    await tester.tapAt(
      tester.getCenter(find.byKey(const Key('search-button'))),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search-field')), findsNothing);
    expect(stop(1), findsOneWidget);

    await tap(tester, 'tour-next');
    await tap(tester, 'tour-next');
    // Pointed at: a tap on it is "Next", not a search.
    await tester.tapAt(
      tester.getCenter(find.byKey(const Key('search-button'))),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('search-field')), findsNothing);
    expect(stop(4), findsOneWidget);
  });

  testWidgets('the card stays on screen and off its control', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    for (final size in const [
      Size(360, 640),
      Size(740, 360),
      Size(1280, 800),
    ]) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(const SizedBox());
      await pumpTour(tester);
      for (final target in const [
        'new-note-button',
        'new-list-button',
        'search-button',
      ]) {
        final card = tester.getRect(
          find.descendant(
            of: find.byWidgetPredicate(
              (w) => w.key.toString().contains('tour-stop-'),
            ),
            matching: find.byType(Card),
          ),
        );
        final control = tester.getRect(find.byKey(Key(target)));
        expect(card.overlaps(control), isFalse, reason: '$target at $size');
        expect((Offset.zero & size).contains(card.topLeft), isTrue);
        expect((Offset.zero & size).contains(card.bottomRight), isTrue);
        await tap(tester, 'tour-next');
      }
    }
  });

  testWidgets('somebody who came to open a link is not shown around', (
    tester,
  ) async {
    await pumpTour(tester, link: 'easynotes://join#abc');
    expect(find.byKey(const Key('tour-scrim')), findsNothing);
  });

  testWidgets('Settings starts it again', (tester) async {
    await tester.pumpWidget(
      MaterialApp(home: NoteListScreen(library: FakeNoteLibrary())),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('tour-scrim')), findsNothing);

    await tester.tap(find.byTooltip('Open navigation menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.byKey(const Key('tour-entry')), 100);
    // All of it: that stops at the row's first edge, and the tap is in the
    // middle.
    await tester.ensureVisible(find.byKey(const Key('tour-entry')));
    await tester.pumpAndSettle();
    await tap(tester, 'tour-entry');
    expect(stop(1), findsOneWidget);
  });

  testWidgets('it follows onboarding, and only onboarding', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final profiles = RelayProfiles();
    await profiles.load();
    Future<void> pumpApp({required bool onboarding}) async {
      await tester.pumpWidget(const SizedBox());
      final session = RelaySession(
        profiles: profiles,
        library: FakeNoteLibrary(),
        profile: profiles.selected,
        open: (profile, {connect = true, allowEphemeral = true}) async =>
            FakeNoteLibrary(),
      );
      await tester.pumpWidget(
        EasyNotesApp(session: session, showOnboarding: onboarding),
      );
      await tester.pumpAndSettle();
    }

    await pumpApp(onboarding: true);
    for (final key in const [
      'onboarding-next',
      'onboarding-continue',
      'onboarding-start-writing',
    ]) {
      await tester.ensureVisible(find.byKey(Key(key)));
      await tester.pumpAndSettle();
      await tap(tester, key);
    }
    expect(stop(1), findsOneWidget);

    await pumpApp(onboarding: false);
    expect(find.byKey(const Key('tour-scrim')), findsNothing);
  });
}
