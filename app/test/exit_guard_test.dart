/// Back on the screens the app can be left from: it undoes what was opened
/// last, then asks, and only then closes the app.
library;

import 'package:easynotes/ui/note_list_screen.dart';
import 'package:easynotes/ui/onboarding_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_note_library.dart';

void main() {
  const dialog = Key('exit-dialog');
  late int exits;

  setUp(() {
    exits = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'SystemNavigator.pop') exits++;
          return null;
        });
  });

  Future<void> back(WidgetTester tester) async {
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
  }

  Future<void> pumpList(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(home: NoteListScreen(library: FakeNoteLibrary())),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('Back on the note list asks, and only Exit exits', (
    tester,
  ) async {
    await pumpList(tester);
    await back(tester);
    expect(find.byKey(dialog), findsOneWidget);
    await tester.tap(find.byKey(const Key('exit-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(dialog), findsNothing);

    // Back again on the question is a no, not a second question.
    await back(tester);
    await back(tester);
    expect(find.byKey(dialog), findsNothing);
    expect(exits, 0);

    await back(tester);
    await tester.tap(find.byKey(const Key('exit-confirm')));
    await tester.pumpAndSettle();
    expect(exits, 1);
  });

  testWidgets('Back closes the drawer or the search before it asks', (
    tester,
  ) async {
    await pumpList(tester);
    await tester.tap(find.byTooltip('Open navigation menu'));
    await tester.pumpAndSettle();
    expect(find.byType(Drawer), findsOneWidget);
    await back(tester);
    expect(find.byType(Drawer), findsNothing);
    expect(find.byKey(dialog), findsNothing);

    await tester.tap(find.byKey(const Key('search-button')));
    await tester.pumpAndSettle();
    await back(tester);
    expect(find.byKey(const Key('search-field')), findsNothing);
    expect(find.byKey(dialog), findsNothing);
  });

  testWidgets('Back in onboarding goes back a page, and asks on the first', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: OnboardingScreen(onContinue: () {}, onSetUpSync: () {}),
      ),
    );
    await tester.ensureVisible(find.byKey(const Key('onboarding-next')));
    await tester.tap(find.byKey(const Key('onboarding-next')));
    await tester.pumpAndSettle();
    await back(tester);
    expect(find.byKey(const Key('onboarding-welcome')), findsOneWidget);
    expect(find.byKey(dialog), findsNothing);
    await back(tester);
    expect(find.byKey(dialog), findsOneWidget);
  });

  testWidgets('no other platform asks', (tester) async {
    await pumpList(tester);
    await back(tester);
    expect(find.byKey(dialog), findsNothing);
    expect(exits, 1);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
