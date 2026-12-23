/// Switching sync server through the real screens, over fakes.
///
/// The bug these hold off (#95): every screen open over the note list is built
/// again when the app rebuilds, and a switch closes the library those screens
/// read. One that threw there lost its state and could no longer leave, so the
/// switch succeeded and ended on a grey page. The fakes throw as the real
/// library does once closed, and take their time to connect, because the bug
/// needs a frame between the closing and the end of the switch.
library;

import 'support/fake_note_library.dart';
import 'package:easynotes/core/relay_profiles.dart';
import 'package:easynotes/core/relay_session.dart';
import 'package:easynotes/main.dart';
import 'package:easynotes/ui/note_list_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

const _a = 'https://a.example';
const _b = 'https://b.example';
const _new = 'https://new.example';

class _Library extends FakeNoteLibrary {
  bool refuseConnection = false;

  @override
  Future<void> connect(String url, {String? access}) async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    if (refuseConnection) throw StateError('no network');
    await super.connect(url, access: access);
  }
}

void main() {
  /// What each profile's collection holds, by profile ID, so that opening one
  /// again finds what was there.
  late Set<String> withAccount;
  late Set<String> withNotes;
  late bool refuseConnection;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    withAccount = {};
    withNotes = {};
    refuseConnection = false;
  });

  Future<_Library> open(
    RelayProfile profile, {
    bool connect = true,
    bool allowEphemeral = true,
  }) async {
    final library = _Library()..refuseConnection = refuseConnection;
    if (withAccount.contains(profile.id)) await library.createAccount();
    if (withNotes.contains(profile.id)) await library.createNote();
    return library;
  }

  /// The app on [_a], with [_b] and a local collection saved beside it.
  Future<RelaySession> pumpApp(WidgetTester tester) async {
    final profiles = RelayProfiles();
    await profiles.load();
    for (final url in [_b, _a]) {
      final profile = await profiles.prepare(url);
      withAccount.add(profile.id);
      await profiles.activate(profile);
    }
    final session = RelaySession(
      profiles: profiles,
      library: await open(profiles.selected),
      profile: profiles.selected,
      open: open,
    );
    await tester.pumpWidget(EasyNotesApp(session: session));
    await tester.pumpAndSettle();
    return session;
  }

  /// Frames while a switch happens. Not `pumpAndSettle`: a spinner turns.
  Future<void> wait(WidgetTester tester) async {
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String key) async {
    final finder = find.byKey(Key(key));
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> openSwitcher(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Open navigation menu'));
    await tester.pumpAndSettle();
    await tap(tester, 'settings-entry');
    await tap(tester, 'sync-status');
    await tap(tester, 'switch-server');
  }

  /// The note list of the session's own library, with nothing over it.
  void expectOnNoteList(WidgetTester tester, RelaySession session) {
    expect(
      tester.state<NavigatorState>(find.byType(Navigator).first).canPop(),
      isFalse,
    );
    expect(
      tester.widget<NoteListScreen>(find.byType(NoteListScreen)).library,
      same(session.library),
    );
    expect(find.byType(ErrorWidget, skipOffstage: false), findsNothing);
  }

  Iterable<RelayProfile> locals(RelaySession session) =>
      session.profiles.profiles.where((p) => p.url == null);

  Future<void> addServer(WidgetTester tester) async {
    await openSwitcher(tester);
    await tap(tester, 'connect-server');
    await tester.enterText(find.byKey(const Key('relay-setup-url')), _new);
    await tap(tester, 'relay-setup-url-continue');
    await tester.tap(find.byKey(const Key('relay-setup-access-continue')));
    await wait(tester);
  }

  testWidgets('switching back and forth always ends on the note list', (
    tester,
  ) async {
    final session = await pumpApp(tester);
    for (final (key, url) in [
      ('saved-server-$_b', _b),
      ('saved-server-local', null),
      ('saved-server-$_a', _a),
      ('saved-server-$_b', _b),
      ('saved-server-$_a', _a),
    ]) {
      await openSwitcher(tester);
      await tap(tester, key);
      await tester.tap(find.text('Switch'));
      await wait(tester);
      expect(session.profile.url, url);
      expectOnNoteList(tester, session);
      expect(locals(session), hasLength(1));
    }
  });

  testWidgets('Back during a switch still ends on the note list', (
    tester,
  ) async {
    final session = await pumpApp(tester);
    await openSwitcher(tester);
    await tap(tester, 'saved-server-$_b');
    await tester.tap(find.text('Switch'));
    await tester.pump(const Duration(milliseconds: 20));
    expect(session.switching, isFalse, reason: 'only connecting is left');
    await tester.binding.handlePopRoute();
    await wait(tester);
    expect(session.profile.url, _b);
    expectOnNoteList(tester, session);
  });

  testWidgets('a server that cannot be reached after the switch is said on '
      'the note list', (tester) async {
    final session = await pumpApp(tester);
    refuseConnection = true;
    await openSwitcher(tester);
    await tap(tester, 'saved-server-$_b');
    await tester.tap(find.text('Switch'));
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(
      find.text('Switched, but sync could not start: no network'),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(session.profile.url, _b);
    expectOnNoteList(tester, session);
  });

  testWidgets('adding a server this device has not used ends on its note '
      'list', (tester) async {
    final session = await pumpApp(tester);
    await addServer(tester);
    // The account belongs to the server, so it is part of the same setup.
    await tap(tester, 'adopt-account-button');
    await tester.enterText(
      find.byKey(const Key('adopt-phrase-field')),
      FakeNoteLibrary.phrase.join(' '),
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('adopt-confirm')));
    await wait(tester);
    expect(session.profile.url, _new);
    expectOnNoteList(tester, session);
    expect(locals(session), hasLength(1));
  });

  testWidgets('backing out of the account of a new server ends on the notes '
      'it started from', (tester) async {
    final session = await pumpApp(tester);
    await addServer(tester);
    await tester.binding.handlePopRoute();
    await wait(tester);
    expect(session.profile.url, _a);
    expectOnNoteList(tester, session);
    expect(
      session.profiles.profiles.map((p) => p.url),
      unorderedEquals([_a, _b, null]),
    );
  });

  testWidgets('deleting the account leaves one local collection', (
    tester,
  ) async {
    final session = await pumpApp(tester);
    final local = locals(session).single;
    withNotes.add(local.id);
    withAccount.remove(session.profile.id);
    await (session.library as _Library).deleteAccount();
    await session.reopenAsLocal();
    await wait(tester);
    expect(locals(session).map((p) => p.id), [local.id]);
    expect(session.profile.id, local.id);
    expect(session.library.notes, hasLength(1));
    expectOnNoteList(tester, session);
  });
}
