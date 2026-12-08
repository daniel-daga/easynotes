/// A build that comes with a sync server, from its first launch.
///
/// What these hold is the promise of a preconfigured build: sync is one tap
/// and the account, with no address or key typed, shown or put in a link; the
/// rules of the one setup still apply — nothing connects before the account
/// exists, and backing out leaves the device as it was; and a build without
/// one is the app it always was.
library;

import 'dart:convert';

import 'support/fake_note_library.dart';
import 'package:easynotes/core/default_relay.dart';
import 'package:easynotes/core/relay_profiles.dart';
import 'package:easynotes/core/relay_session.dart';
import 'package:easynotes/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

const _relay = 'https://sync.example.com';
const _secret = 'ASRciIVJtU8m60KIfMaTLg1HrJI9dhPOzsPW5gQdPigp';

void main() {
  final key = base64Url.encode(List<int>.filled(32, 5)).replaceAll('=', '');
  final builtIn = DefaultRelay.parse(relay: _relay, access: key)!;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  /// A first launch over fakes: no account, no notes, onboarding pending
  /// unless [onboarding] says otherwise.
  Future<(RelaySession, List<FakeNoteLibrary>)> pumpApp(
    WidgetTester tester, {
    DefaultRelay? defaultRelay,
    bool onboarding = true,
    String? link,
  }) async {
    final profiles = RelayProfiles(defaultRelay: defaultRelay);
    await profiles.load();
    final opened = <FakeNoteLibrary>[];
    final first = FakeNoteLibrary();
    opened.add(first);
    final session = RelaySession(
      profiles: profiles,
      library: first,
      profile: profiles.selected,
      open: (profile, {connect = true, allowEphemeral = true}) async {
        final next = FakeNoteLibrary();
        opened.add(next);
        return next;
      },
    );
    await tester.pumpWidget(
      EasyNotesApp(
        session: session,
        showOnboarding: onboarding,
        initialInviteLink: link,
        defaultRelay: defaultRelay,
      ),
    );
    await settle(tester);
    return (session, opened);
  }

  Future<void> tap(WidgetTester tester, String key) async {
    final finder = find.byKey(Key(key));
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await settle(tester);
  }

  /// Onboarding to its setup page, then "Turn on sync".
  Future<void> turnOnSync(WidgetTester tester) async {
    await tap(tester, 'onboarding-next');
    await tap(tester, 'onboarding-turn-on-sync');
  }

  /// Nothing on screen may name the key, or ask for an address or a key.
  void expectNothingTechnical() {
    expect(find.textContaining(key), findsNothing);
    expect(find.byKey(const Key('relay-setup-url')), findsNothing);
    expect(find.byKey(const Key('relay-setup-access')), findsNothing);
  }

  testWidgets('without a built-in server the first run is as it was', (
    tester,
  ) async {
    await pumpApp(tester);
    await tap(tester, 'onboarding-next');

    expect(find.byKey(const Key('onboarding-turn-on-sync')), findsNothing);
    expect(find.byKey(const Key('onboarding-sync-step')), findsOneWidget);
    await tap(tester, 'onboarding-sync-step');
    // The address is the first question, as always.
    expect(find.byKey(const Key('relay-setup-url')), findsOneWidget);
  });

  testWidgets('turning sync on goes from one tap straight to the account', (
    tester,
  ) async {
    final (session, opened) = await pumpApp(tester, defaultRelay: builtIn);
    await turnOnSync(tester);

    // Verified with the built-in address and key, never typed.
    expect(opened.first.calls, contains('verifyRelay($_relay, $key)'));
    // An empty device has no notes to ask about: the account is next.
    expect(find.byKey(const Key('relay-setup-move-question')), findsNothing);
    expect(find.byKey(const Key('create-account-button')), findsOneWidget);
    expect(find.byKey(const Key('adopt-account-button')), findsOneWidget);
    expectNothingTechnical();
    // Nothing connects before the account exists (ADR 0031 §1).
    expect(
      opened.expand((library) => library.calls),
      isNot(contains(startsWith('connect('))),
    );
    expect(session.profile.url, isNull);
  });

  testWidgets('a new phone restores with twelve words and no address', (
    tester,
  ) async {
    final (session, opened) = await pumpApp(tester, defaultRelay: builtIn);
    await turnOnSync(tester);

    await tap(tester, 'adopt-account-button');
    expectNothingTechnical();
    await tester.enterText(
      find.byKey(const Key('adopt-phrase-field')),
      FakeNoteLibrary.phrase.join(' '),
    );
    await tester.pump();
    await tap(tester, 'adopt-confirm');

    expect(session.profile.url, _relay);
    expect(session.profile.access, key);
    expect(session.library.hasAccount, isTrue);
    final calls = opened.expand((library) => library.calls).toList();
    final adopted = calls.indexWhere((c) => c.startsWith('adoptAccount('));
    final connected = calls.indexOf('connect($_relay, $key)');
    expect(adopted, isNot(-1));
    expect(connected, greaterThan(adopted));
    // And the first run moves on to its send-off by itself.
    expect(find.byKey(const Key('onboarding-done')), findsOneWidget);
    expect(find.textContaining('sync across your devices'), findsOneWidget);
  });

  testWidgets('backing out of the account leaves the device as it was', (
    tester,
  ) async {
    final (session, opened) = await pumpApp(tester, defaultRelay: builtIn);
    final before = session.profiles.profiles.map((p) => p.id).toList();
    await turnOnSync(tester);
    expect(find.byKey(const Key('create-account-button')), findsOneWidget);

    await tester.pageBack();
    await settle(tester);

    expect(session.profile.url, isNull);
    expect(session.profile.access, isNull);
    expect(session.profiles.profiles.map((p) => p.id).toList(), before);
    expect(session.profiles.profiles.every((p) => p.url == null), isTrue);
    expect(
      opened.expand((library) => library.calls),
      isNot(contains(startsWith('connect('))),
    );
    // Back at the choice, which still offers the same three ways on.
    expect(find.byKey(const Key('onboarding-turn-on-sync')), findsOneWidget);
    expect(find.byKey(const Key('onboarding-own-server')), findsOneWidget);
  });

  testWidgets('an invite to the built-in server needs no key in the link', (
    tester,
  ) async {
    final (session, _) = await pumpApp(
      tester,
      defaultRelay: builtIn,
      onboarding: false,
      link: 'easynotes://join#relay=$_relay#$_secret',
    );

    // Joining sets sync up first, with the key this build already has.
    expect(find.byKey(const Key('create-account-button')), findsOneWidget);
    await tap(tester, 'adopt-account-button');
    await tester.enterText(
      find.byKey(const Key('adopt-phrase-field')),
      FakeNoteLibrary.phrase.join(' '),
    );
    await tester.pump();
    await tap(tester, 'adopt-confirm');

    expect(session.profile.url, _relay);
    expect(session.profile.access, key);
  });
}

/// Futures that are not frames — a profile switch, a verification — need room
/// to finish; `pumpAndSettle` alone would stop at the first idle frame.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
  await tester.pumpAndSettle();
}
