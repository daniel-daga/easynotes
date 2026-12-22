/// Settings → Help and feedback: what is offered depends on the build and on
/// where it was installed from.
library;

import 'package:easynotes/ui/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_note_library.dart';

void main() {
  late List<MethodCall> calls;

  /// A phone whose store and mail app answer as told.
  void phone({bool fromPlay = false, bool opens = true}) {
    calls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('eu.fraisl.easynotes/external_links'),
          (call) async {
            calls.add(call);
            return call.method == 'installedFromPlay' ? fromPlay : opens;
          },
        );
  }

  Future<void> pump(WidgetTester tester, {String contact = ''}) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsScreen(
          library: FakeNoteLibrary(),
          hasRelay: false,
          onSyncDevices: () {},
          onImportKeep: () async {},
          onExportNotes: () async {},
          onAbout: () {},
          contact: contact,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  const rate = Key('rate-entry');
  const feedback = Key('feedback-entry');

  testWidgets('a copy from Google Play can be rated there', (tester) async {
    phone(fromPlay: true);
    await pump(tester);
    await tester.tap(find.byKey(rate));
    await tester.pumpAndSettle();
    expect(calls.last.method, 'openPlayListing');
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a copy from anywhere else is not asked for a rating, and a '
      'build with no contact not for feedback', (tester) async {
    phone();
    await pump(tester);
    expect(find.byKey(rate), findsNothing);
    expect(find.byKey(feedback), findsNothing);
  });

  testWidgets('feedback opens a mail to the publisher', (tester) async {
    phone();
    await pump(tester, contact: 'help@example.org');
    await tester.tap(find.byKey(feedback));
    await tester.pumpAndSettle();
    expect(calls.last.method, 'open');
    expect(
      (calls.last.arguments as Map)['link'],
      'mailto:help@example.org?subject=EasyNotes%20feedback',
    );
  });

  testWidgets('with nothing to open it, the address is shown', (tester) async {
    phone(opens: false);
    await pump(tester, contact: 'https://example.org/help');
    await tester.tap(find.byKey(feedback));
    await tester.pumpAndSettle();
    expect((calls.last.arguments as Map)['link'], 'https://example.org/help');
    expect(find.text('Write to https://example.org/help'), findsOneWidget);
  });
}
