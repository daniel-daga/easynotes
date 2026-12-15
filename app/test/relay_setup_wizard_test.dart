/// The first-run relay setup: address, access key, then the handshake.
///
/// What these hold is the promise of the three screens: the address is read
/// before the key, nothing is committed until the relay has answered, and a
/// relay that does not answer leaves the collection where it was.
library;

import 'dart:async';
import 'dart:convert';

import 'package:easynotes/core/default_relay.dart';
import 'package:easynotes/core/note_library.dart'
    show OldRelayReport, RelayMovePreview, RelayMoveReport;
import 'package:easynotes/core/relay_profiles.dart';
import 'package:easynotes/core/relay_session.dart';
import 'package:easynotes/ui/relay_setup_wizard.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final key = base64Url.encode(List<int>.filled(32, 3)).replaceAll('=', '');

  late List<String> verified;
  late List<String> switched;
  late List<String> moved;
  late List<String?> keys;
  late List<String> events;
  late bool? result;
  Object? verifyFails;
  Object? switchFails;
  Object? moveFails;
  Object? accessFails;
  late List<String> relayMoves;
  late int exports;
  late int backups;
  Object? relayMoveFails;
  late RelayMoveReport relayMoveReport;
  late List<String> clears;
  Object? clearFails;
  late OldRelayReport clearReport;

  setUp(() {
    clears = [];
    clearFails = null;
    clearReport = const OldRelayReport(deleted: 2, account: true);
    relayMoves = [];
    exports = 0;
    backups = 0;
    relayMoveFails = null;
    relayMoveReport = const RelayMoveReport(notes: 3);
    verified = [];
    switched = [];
    moved = [];
    keys = [];
    events = [];
    result = null;
    verifyFails = null;
    switchFails = null;
    moveFails = null;
    accessFails = null;
  });

  /// The wizard over a home route, so that popping it has somewhere to go and
  /// the value it popped with can be read.
  Future<void> pump(
    WidgetTester tester, {
    bool servedOverHttps = false,
    bool mobileRelease = false,
    RelaySetupMode mode = RelaySetupMode.connect,
    RelayProfile? profile,
    List<RelayProfile> profiles = const [],
    bool offerMove = false,
    DefaultRelay? preset,
    DefaultRelay? defaultRelay,
    Future<void> Function(RelayProfile)? onRemoveCollection,
    RelayMoveSteps? moveSteps,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await Navigator.of(context).push<bool>(
                  MaterialPageRoute<bool>(
                    builder: (_) => RelaySetupWizard(
                      mode: mode,
                      profile: profile,
                      profiles: profiles,
                      hasLocalNotes: offerMove,
                      preset: preset,
                      defaultRelay: defaultRelay,
                      servedOverHttps: servedOverHttps,
                      mobileRelease: mobileRelease,
                      onVerifyRelay: (url, {access}) async {
                        events.add('verify');
                        verified.add(
                          access == null ? url : '$url with $access',
                        );
                        if (verifyFails case final error?) throw error;
                      },
                      onSwitchRelay: (url, {access}) async {
                        events.add('switch');
                        switched.add(
                          access == null ? '$url' : '$url with $access',
                        );
                        if (switchFails case final error?) throw error;
                      },
                      onMoveLocalToRelay: offerMove
                          ? (url, {access}) async {
                              events.add('move');
                              moved.add(
                                access == null ? url : '$url with $access',
                              );
                              if (moveFails case final error?) throw error;
                            }
                          : null,
                      onMoveToRelay: mode == RelaySetupMode.moveCollection
                          ? (url, {access}) async {
                              events.add('move to relay');
                              relayMoves.add(
                                access == null ? url : '$url with $access',
                              );
                              if (relayMoveFails case final error?) {
                                throw error;
                              }
                              return relayMoveReport;
                            }
                          : null,
                      onRemoveCollection: onRemoveCollection,
                      moveSteps: moveSteps,
                      onClearOldRelay: (url, {access}) async {
                        events.add('clear old relay');
                        clears.add(access == null ? url : '$url with $access');
                        if (clearFails case final error?) throw error;
                        return clearReport;
                      },
                      onSaveBackup: () async {
                        events.add('backup');
                        backups++;
                      },
                      onExportNotes: () async {
                        events.add('export');
                        exports++;
                      },
                      onSetAccess: (access) async {
                        events.add('access');
                        keys.add(access);
                        if (accessFails case final error?) throw error;
                      },
                    ),
                  ),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  /// Tap something that may be below the fold, scrolling it into view the way
  /// a person on a small phone would.
  Future<void> tapKey(WidgetTester tester, String key) async {
    final finder = find.byKey(Key(key));
    await tester.scrollUntilVisible(
      finder,
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> enterUrl(WidgetTester tester, String url) async {
    await tester.enterText(find.byKey(const Key('relay-setup-url')), url);
    await tapKey(tester, 'relay-setup-url-continue');
  }

  Future<void> enterAccess(WidgetTester tester, [String? access]) async {
    if (access != null) {
      await tester.enterText(
        find.byKey(const Key('relay-setup-access')),
        access,
      );
    }
    await tapKey(tester, 'relay-setup-access-continue');
  }

  group('the relay this build comes with', () {
    late DefaultRelay builtIn;
    setUp(() {
      builtIn = DefaultRelay.parse(
        relay: 'https://sync.example.com',
        access: key,
      )!;
    });

    /// No step of it may put the address or the key in front of anyone.
    void expectNothingTechnical(WidgetTester tester) {
      expect(find.byKey(const Key('relay-setup-url')), findsNothing);
      expect(find.byKey(const Key('relay-setup-access')), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining(key), findsNothing);
      expect(find.textContaining('sync.example.com'), findsNothing);
    }

    testWidgets('skips the address and key, verifies, then commits', (
      tester,
    ) async {
      await pump(tester, preset: builtIn);

      expect(verified, ['https://sync.example.com with $key']);
      expect(switched, ['https://sync.example.com with $key']);
      expect(events, ['verify', 'switch']);
      expect(result, isTrue);
    });

    testWidgets('asks about the notes here once the server has answered', (
      tester,
    ) async {
      await pump(tester, preset: builtIn, offerMove: true);

      expect(verified, ['https://sync.example.com with $key']);
      expect(
        find.byKey(const Key('relay-setup-move-question')),
        findsOneWidget,
      );
      expectNothingTechnical(tester);
      expect(switched, isEmpty);
      expect(moved, isEmpty);

      await tapKey(tester, 'move-local-notes');
      expect(moved, ['https://sync.example.com with $key']);
      expect(events, ['verify', 'move']);
      expect(result, isTrue);
    });

    testWidgets('a server that does not answer can be tried again', (
      tester,
    ) async {
      verifyFails = StateError('The sync server could not be reached.');
      await pump(tester, preset: builtIn);

      expect(find.byKey(const Key('relay-setup-failed')), findsOneWidget);
      expect(
        find.textContaining('The sync server could not be reached.'),
        findsOneWidget,
      );
      expectNothingTechnical(tester);
      expect(switched, isEmpty);

      verifyFails = null;
      await tapKey(tester, 'relay-setup-retry');
      expect(verified, hasLength(2));
      expect(switched, ['https://sync.example.com with $key']);
      expect(result, isTrue);
    });

    testWidgets('giving up commits nothing and returns to the choice', (
      tester,
    ) async {
      verifyFails = StateError('The sync server could not be reached.');
      await pump(tester, preset: builtIn);
      await tapKey(tester, 'relay-setup-abort');

      expect(switched, isEmpty);
      expect(result, isFalse);
      expect(find.byType(RelaySetupWizard), findsNothing);
    });

    testWidgets('backing out of the account step returns to the choice', (
      tester,
    ) async {
      switchFails = const SyncSetupCancelled();
      await pump(tester, preset: builtIn);

      expect(result, isFalse);
      expect(find.byType(RelaySetupWizard), findsNothing);
      // Never to an address step it never had.
      expect(find.byKey(const Key('relay-setup-url')), findsNothing);
    });

    testWidgets('back from the notes question leaves without committing', (
      tester,
    ) async {
      await pump(tester, preset: builtIn, offerMove: true);
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();

      expect(moved, isEmpty);
      expect(switched, isEmpty);
      expect(result, isFalse);
    });
  });

  testWidgets('asks for the address, then the key, then commits', (
    tester,
  ) async {
    await pump(tester);
    expect(find.byKey(const Key('relay-setup-url')), findsOneWidget);
    expect(find.byKey(const Key('relay-setup-access')), findsNothing);

    await enterUrl(tester, 'wss://New.Example/');
    expect(find.byKey(const Key('relay-setup-access')), findsOneWidget);
    expect(find.textContaining('https://new.example'), findsOneWidget);
    expect(verified, isEmpty);

    await enterAccess(tester, key);
    expect(verified, ['https://new.example with $key']);
    expect(switched, ['https://new.example with $key']);
    expect(events, ['verify', 'switch']);
    expect(result, isTrue);
    expect(find.byType(RelaySetupWizard), findsNothing);
  });

  testWidgets('an open relay is connected with no key', (tester) async {
    await pump(tester);
    await enterUrl(tester, 'https://relay.example');
    await enterAccess(tester);

    expect(verified, ['https://relay.example']);
    expect(switched, ['https://relay.example']);
    expect(result, isTrue);
  });

  testWidgets('an address that is not a relay is explained at its own step', (
    tester,
  ) async {
    await pump(tester);
    await enterUrl(tester, 'relay.example');

    expect(
      find.text('Enter a server address such as https://sync.example.com.'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('relay-setup-access')), findsNothing);
    expect(verified, isEmpty);
  });

  testWidgets('an access key that is not one is refused before connecting', (
    tester,
  ) async {
    await pump(tester);
    await enterUrl(tester, 'https://relay.example');
    await enterAccess(tester, 'nope');

    expect(
      find.text('That is not an access key or server link.'),
      findsOneWidget,
    );
    expect(verified, isEmpty);
    expect(switched, isEmpty);
  });

  testWidgets('a relay link for another relay is refused at the key step', (
    tester,
  ) async {
    await pump(tester);
    await enterUrl(tester, 'https://relay.example');
    await enterAccess(tester, 'https://other.example/#access=$key');

    expect(
      find.text('That link is for another sync server: https://other.example.'),
      findsOneWidget,
    );
    expect(verified, isEmpty);
  });

  testWidgets('a relay link for this relay is accepted at the key step', (
    tester,
  ) async {
    await pump(tester);
    await enterUrl(tester, 'https://relay.example');
    await enterAccess(tester, 'https://relay.example/#access=$key');

    expect(verified, ['https://relay.example with $key']);
    expect(result, isTrue);
  });

  testWidgets('a relay link carries its key into the access step', (
    tester,
  ) async {
    await pump(tester);
    await enterUrl(tester, 'https://relay.example/#access=$key');

    final field = tester.widget<TextFormField>(
      find.byKey(const Key('relay-setup-access')),
    );
    expect(field.controller?.text, key);

    await enterAccess(tester);
    expect(verified, ['https://relay.example with $key']);
    expect(result, isTrue);
  });

  /// What the access-key field holds right now.
  String? accessFieldText(WidgetTester tester) => tester
      .widget<TextFormField>(find.byKey(const Key('relay-setup-access')))
      .controller
      ?.text;

  testWidgets('a key does not follow the address to another server', (
    tester,
  ) async {
    await pump(tester);
    await enterUrl(tester, 'https://a.example/#access=$key');
    expect(accessFieldText(tester), key);

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await enterUrl(tester, 'https://b.example');

    expect(accessFieldText(tester), isEmpty);
    await enterAccess(tester);
    expect(verified, ['https://b.example']);
    expect(result, isTrue);
  });

  testWidgets('another spelling of the same server keeps the key', (
    tester,
  ) async {
    await pump(tester);
    await enterUrl(tester, 'https://a.example/#access=$key');

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await enterUrl(tester, 'wss://A.Example/');

    expect(accessFieldText(tester), key);
    await enterAccess(tester);
    expect(verified, ['https://a.example with $key']);
  });

  testWidgets('a new link replaces the key already in the field', (
    tester,
  ) async {
    final other = base64Url.encode(List<int>.filled(32, 4)).replaceAll('=', '');
    await pump(tester);
    await enterUrl(tester, 'https://relay.example/#access=$key');

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await enterUrl(tester, 'https://relay.example/#access=$other');

    expect(accessFieldText(tester), other);
    await enterAccess(tester);
    expect(verified, ['https://relay.example with $other']);
  });

  testWidgets('the key is obscured while it is typed', (tester) async {
    await pump(tester);
    await enterUrl(tester, 'https://relay.example');

    final field = tester.widget<EditableText>(
      find.descendant(
        of: find.byKey(const Key('relay-setup-access')),
        matching: find.byType(EditableText),
      ),
    );
    expect(field.obscureText, isTrue);
    expect(field.enableSuggestions, isFalse);
  });

  testWidgets('a relay that cannot be reached says so and can be retried', (
    tester,
  ) async {
    verifyFails = 'connection refused';
    await pump(tester);
    await enterUrl(tester, 'https://relay.example');
    await enterAccess(tester, key);

    expect(find.byKey(const Key('relay-setup-failed')), findsOneWidget);
    expect(find.textContaining('connection refused'), findsOneWidget);
    expect(switched, isEmpty);
    expect(result, isNull);

    await tapKey(tester, 'relay-setup-retry');
    expect(find.byKey(const Key('relay-setup-url')), findsOneWidget);
    // What was typed is still there, so a retry is a correction and not a
    // fresh start.
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('relay-setup-url')))
          .controller
          ?.text,
      'https://relay.example',
    );
  });

  testWidgets('aborting after a failure leaves the collection alone', (
    tester,
  ) async {
    verifyFails = 'not a valid relay url';
    await pump(tester);
    await enterUrl(tester, 'https://relay.example');
    await enterAccess(tester, key);
    await tapKey(tester, 'relay-setup-abort');

    expect(result, isFalse);
    expect(switched, isEmpty);
    expect(verified, ['https://relay.example with $key']);
    expect(find.byType(RelaySetupWizard), findsNothing);
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets('a selection that fails after verification is recoverable', (
    tester,
  ) async {
    switchFails = StateError('This tab has no storage.');
    await pump(tester);
    await enterUrl(tester, 'https://relay.example');
    await enterAccess(tester);

    expect(find.byKey(const Key('relay-setup-failed')), findsOneWidget);
    expect(find.textContaining('no storage'), findsOneWidget);
    expect(result, isNull);
  });

  testWidgets('back returns one step at a time and never skips the key', (
    tester,
  ) async {
    await pump(tester);
    await enterUrl(tester, 'https://relay.example');
    expect(find.byKey(const Key('relay-setup-access')), findsOneWidget);

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('relay-setup-url')), findsOneWidget);
  });

  testWidgets('a page served over HTTPS explains why it cannot use http://', (
    tester,
  ) async {
    await pump(tester, servedOverHttps: true);
    await enterUrl(tester, 'http://192.168.1.10:8080');

    expect(
      find.textContaining(
        'only reach a sync server whose address starts with https://',
      ),
      findsOneWidget,
    );
    expect(verified, isEmpty);
  });

  testWidgets('a released phone app refuses a relay without TLS', (
    tester,
  ) async {
    await pump(tester, mobileRelease: true);
    await enterUrl(tester, 'ws://192.168.1.10:8080');

    expect(
      find.textContaining('only sync over an encrypted connection'),
      findsOneWidget,
    );
    expect(verified, isEmpty);
  });

  group('the first relay offers to take the notes along', () {
    testWidgets('the note choice comes after the server has answered', (
      tester,
    ) async {
      await pump(tester, offerMove: true);
      await enterUrl(tester, 'https://relay.example');
      await enterAccess(tester);

      expect(
        find.byKey(const Key('relay-setup-move-question')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('move-local-notes')), findsOneWidget);
      expect(find.byKey(const Key('start-empty-collection')), findsOneWidget);
      expect(events, ['verify']);
      expect(result, isNull);

      await tapKey(tester, 'move-local-notes');
      expect(moved, ['https://relay.example']);
      expect(switched, isEmpty);
      expect(result, isTrue);
    });

    testWidgets('starting empty switches without moving', (tester) async {
      await pump(tester, offerMove: true);
      await enterUrl(tester, 'https://relay.example');
      await enterAccess(tester);
      await tapKey(tester, 'start-empty-collection');

      expect(switched, ['https://relay.example']);
      expect(moved, isEmpty);
      expect(result, isTrue);
    });

    testWidgets('a saved relay collection is never offered the move', (
      tester,
    ) async {
      await pump(
        tester,
        offerMove: true,
        profiles: const [
          RelayProfile(id: 'relay', url: 'https://relay.example'),
        ],
      );
      await enterUrl(tester, 'https://relay.example');
      await enterAccess(tester);

      expect(find.byKey(const Key('relay-setup-move-question')), findsNothing);
      expect(events, ['verify', 'switch']);
      expect(switched, ['https://relay.example']);
      expect(result, isTrue);
    });

    testWidgets('a move that fails before it is written can be retried', (
      tester,
    ) async {
      moveFails = StateError(
        'Some changes could not be saved. Your notes have not moved.',
      );
      await pump(tester, offerMove: true);
      await enterUrl(tester, 'https://relay.example');
      await enterAccess(tester);
      await tapKey(tester, 'move-local-notes');

      expect(find.byKey(const Key('relay-setup-failed')), findsOneWidget);
      expect(find.textContaining('have not moved'), findsOneWidget);
      expect(find.byKey(const Key('relay-setup-retry')), findsOneWidget);
      expect(find.byKey(const Key('relay-setup-close')), findsNothing);
      expect(result, isNull);
    });

    testWidgets('a move that fails after it was written is not retried', (
      tester,
    ) async {
      moveFails = const SyncNotStartedAfterMove(
        'Your collection has moved to https://relay.example and is available '
        'offline. Sync could not start: no network',
      );
      await pump(tester, offerMove: true);
      await enterUrl(tester, 'https://relay.example');
      await enterAccess(tester);
      await tapKey(tester, 'move-local-notes');

      expect(find.byKey(const Key('relay-setup-failed')), findsOneWidget);
      expect(find.textContaining('could not start'), findsOneWidget);
      expect(find.byKey(const Key('relay-setup-retry')), findsNothing);

      await tapKey(tester, 'relay-setup-close');
      expect(result, isTrue);
    });
  });

  group('switching to another server', () {
    testWidgets('says what a server without notes starts with', (tester) async {
      await pump(tester, mode: RelaySetupMode.switchServer);
      await enterUrl(tester, 'https://new.example');

      expect(
        find.text('This server starts with an empty collection.'),
        findsOneWidget,
      );
    });

    testWidgets('says when a saved collection will open instead', (
      tester,
    ) async {
      await pump(
        tester,
        mode: RelaySetupMode.switchServer,
        profiles: const [
          RelayProfile(id: 'relay', url: 'https://relay.example'),
        ],
      );
      await enterUrl(tester, 'https://relay.example');

      expect(
        find.textContaining('already has a collection saved here'),
        findsOneWidget,
      );
    });

    testWidgets('the server in use is refused at its own step', (tester) async {
      await pump(
        tester,
        mode: RelaySetupMode.switchServer,
        profile: const RelayProfile(id: 'relay', url: 'https://relay.example'),
      );
      await enterUrl(tester, 'wss://relay.example');

      expect(
        find.text('You are already using this sync server.'),
        findsOneWidget,
      );
      expect(verified, isEmpty);
    });
  });

  group('changing the access key of the server in use', () {
    const inUse = RelayProfile(id: 'relay', url: 'https://relay.example');

    testWidgets('starts at the key and checks it before saving', (
      tester,
    ) async {
      await pump(tester, mode: RelaySetupMode.accessKey, profile: inUse);
      expect(find.byKey(const Key('relay-setup-url')), findsNothing);
      expect(find.byKey(const Key('relay-setup-access')), findsOneWidget);
      expect(find.text('Server: https://relay.example'), findsOneWidget);

      await enterAccess(tester, key);
      expect(verified, ['https://relay.example with $key']);
      expect(keys, [key]);
      expect(events, ['verify', 'access']);
      expect(result, isTrue);
    });

    testWidgets('a key the server refuses is never saved', (tester) async {
      verifyFails = 'the server refused this key';
      await pump(tester, mode: RelaySetupMode.accessKey, profile: inUse);
      await enterAccess(tester, key);

      expect(keys, isEmpty);
      expect(find.byKey(const Key('relay-setup-failed')), findsOneWidget);
      expect(find.textContaining('refused this key'), findsOneWidget);

      // Retrying returns to the key, not to an address this flow never asks
      // for.
      await tapKey(tester, 'relay-setup-retry');
      expect(find.byKey(const Key('relay-setup-access')), findsOneWidget);
      expect(keys, isEmpty);
    });

    testWidgets('a saved key can be removed, with one confirmation', (
      tester,
    ) async {
      await pump(
        tester,
        mode: RelaySetupMode.accessKey,
        profile: inUse.withAccess(key),
      );
      await tapKey(tester, 'relay-setup-access-remove');
      expect(find.text('Remove access key?'), findsOneWidget);
      await tapKey(tester, 'relay-setup-access-remove-confirm');

      expect(keys, [null]);
      expect(verified, isEmpty);
      expect(result, isTrue);
    });
  });

  group('moving this collection to another server (ADR 0040)', () {
    const inUse = RelayProfile(id: 'relay', url: 'https://old.example');

    Future<void> toConfirm(WidgetTester tester, {String? access}) async {
      await pump(tester, mode: RelaySetupMode.moveCollection, profile: inUse);
      await enterUrl(tester, 'https://new.example');
      await enterAccess(tester, access);
    }

    testWidgets('says what moves, checks the server, and asks before moving', (
      tester,
    ) async {
      await pump(tester, mode: RelaySetupMode.moveCollection, profile: inUse);
      expect(find.text('Move to another server'), findsOneWidget);
      expect(
        find.textContaining('even if old.example is no longer available'),
        findsOneWidget,
      );
      await enterUrl(tester, 'https://new.example');
      expect(find.byKey(const Key('relay-setup-destination')), findsNothing);
      await enterAccess(tester, key);

      expect(verified, ['https://new.example with $key']);
      expect(
        relayMoves,
        isEmpty,
        reason: 'nothing moves before the person says so',
      );
      expect(find.text('Move to new.example?'), findsOneWidget);
      expect(
        find.textContaining('Nothing is deleted from old.example.'),
        findsOneWidget,
      );
      expect(find.textContaining('Move each of them too'), findsOneWidget);
    });

    group('what the move takes (ADR 0040 §1, §7)', () {
      const counted = RelayMovePreview(
        notes: 4,
        shared: 1,
        missingAttachments: 2,
        missingBytes: 3 * 1024 * 1024,
      );

      RelayMoveSteps steps({
        OldRelayReach reach = OldRelayReach.writable,
        RelayMovePreview preview = counted,
        Future<RelayMovePlan> Function()? plan,
        Future<RelayMovePreview> Function({
          void Function(RelayMovePreview left)? onProgress,
          bool Function()? stop,
        })?
        fetch,
      }) => RelayMoveSteps(
        plan:
            plan ??
            () async {
              events.add('plan');
              return RelayMovePlan(reach: reach, preview: preview);
            },
        fetchAttachments:
            fetch ??
            ({onProgress, stop}) async {
              events.add('fetch');
              return const RelayMovePreview(notes: 4);
            },
      );

      testWidgets('asks the old server and counts what goes, and the move '
          'waits for the answer', (tester) async {
        final answer = Completer<RelayMovePlan>();
        await pump(
          tester,
          mode: RelaySetupMode.moveCollection,
          profile: inUse,
          moveSteps: steps(plan: () => answer.future),
        );
        await enterUrl(tester, 'https://new.example');
        await tester.tap(find.byKey(const Key('relay-setup-access-continue')));
        await tester.pump();
        await tester.pump();

        expect(find.byKey(const Key('relay-move-planning')), findsOneWidget);
        expect(
          tester
              .widget<FilledButton>(find.byKey(const Key('relay-move-confirm')))
              .onPressed,
          isNull,
          reason: 'the move waits until the old server has been asked',
        );

        answer.complete(
          const RelayMovePlan(reach: OldRelayReach.writable, preview: counted),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('relay-move-planning')), findsNothing);
        expect(
          find.text(
            'old.example answers, and this device is up to date with '
            'it.',
          ),
          findsOneWidget,
        );
        expect(
          find.textContaining('4 notes go to new.example, 1 of them shared.'),
          findsOneWidget,
        );
        expect(
          find.textContaining(
            '2 photos and recordings in your notes are not on this device '
            '(3.0 MB).',
          ),
          findsOneWidget,
        );
        await tester.scrollUntilVisible(
          find.byKey(const Key('relay-move-fetch')),
          200,
          scrollable: find.byType(Scrollable).last,
        );
        expect(find.text('Download first (3.0 MB)'), findsOneWidget);
        expect(relayMoves, isEmpty);
      });

      testWidgets('what is missing can be downloaded first, with progress, '
          'and the move then goes ahead', (tester) async {
        final done = Completer<RelayMovePreview>();
        void Function(RelayMovePreview)? progress;
        await pump(
          tester,
          mode: RelaySetupMode.moveCollection,
          profile: inUse,
          moveSteps: steps(
            fetch: ({onProgress, stop}) {
              events.add('fetch');
              progress = onProgress;
              return done.future;
            },
          ),
        );
        await enterUrl(tester, 'https://new.example');
        await enterAccess(tester);
        final fetch = find.byKey(const Key('relay-move-fetch'));
        await tester.scrollUntilVisible(
          fetch,
          200,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.tap(fetch);
        await tester.pump();
        progress!(
          const RelayMovePreview(
            notes: 4,
            missingAttachments: 1,
            missingBytes: 1024 * 1024,
          ),
        );
        await tester.pump();

        expect(
          find.text(
            'Downloading from old.example: 1 photo or recording left '
            '(1.0 MB).',
          ),
          findsOneWidget,
        );
        expect(
          tester
              .widget<FilledButton>(find.byKey(const Key('relay-move-confirm')))
              .onPressed,
          isNull,
          reason: 'nothing moves while attachments are still arriving',
        );

        done.complete(const RelayMovePreview(notes: 4));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('relay-move-fetched')), findsOneWidget);
        expect(find.byKey(const Key('relay-move-fetch')), findsNothing);

        await tapKey(tester, 'relay-move-confirm');
        expect(events, ['verify', 'plan', 'fetch', 'move to relay']);
      });

      testWidgets('downloading can be stopped, and what did not arrive is '
          'said', (tester) async {
        bool Function()? stopped;
        final done = Completer<RelayMovePreview>();
        await pump(
          tester,
          mode: RelaySetupMode.moveCollection,
          profile: inUse,
          moveSteps: steps(
            fetch: ({onProgress, stop}) {
              stopped = stop;
              return done.future;
            },
          ),
        );
        await enterUrl(tester, 'https://new.example');
        await enterAccess(tester);
        final fetch = find.byKey(const Key('relay-move-fetch'));
        await tester.scrollUntilVisible(
          fetch,
          200,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.tap(fetch);
        await tester.pump();
        expect(stopped!(), isFalse);
        final stop = find.byKey(const Key('relay-move-fetch-stop'));
        await tester.ensureVisible(stop);
        await tester.tap(stop);
        await tester.pump();
        expect(stopped!(), isTrue);

        done.complete(
          const RelayMovePreview(
            notes: 4,
            missingAttachments: 1,
            missingBytes: 2048,
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.textContaining(
            '1 photo or recording could not be downloaded '
            '(2 KB).',
          ),
          findsOneWidget,
        );
        expect(find.text('Try again'), findsOneWidget);
      });

      testWidgets('an old server that does not answer offers no download, and '
          'the move still goes', (tester) async {
        await pump(
          tester,
          mode: RelaySetupMode.moveCollection,
          profile: inUse,
          moveSteps: steps(reach: OldRelayReach.unreachable),
        );
        await enterUrl(tester, 'https://new.example');
        await enterAccess(tester);

        expect(
          find.textContaining('old.example does not answer.'),
          findsOneWidget,
        );
        expect(
          find.textContaining(
            'They stay behind unless another of your '
            'devices has them.',
          ),
          findsOneWidget,
        );
        expect(find.byKey(const Key('relay-move-fetch')), findsNothing);
        await tapKey(tester, 'relay-move-confirm');
        expect(relayMoves, ['https://new.example']);
      });

      testWidgets('a read-only old server is said so, and nothing is missing '
          'to download', (tester) async {
        await pump(
          tester,
          mode: RelaySetupMode.moveCollection,
          profile: inUse,
          moveSteps: steps(
            reach: OldRelayReach.readOnly,
            preview: const RelayMovePreview(notes: 1, unreachable: 2),
          ),
        );
        await enterUrl(tester, 'https://new.example');
        await enterAccess(tester);

        expect(
          find.textContaining('old.example answers but is read-only.'),
          findsOneWidget,
        );
        expect(
          find.text(
            '1 note goes to new.example. 2 notes shared with you '
            'cannot be opened on this device. Another of your devices that '
            'has them brings them.',
          ),
          findsOneWidget,
        );
        expect(
          find.textContaining('2 notes shared with you cannot be opened'),
          findsOneWidget,
        );
        expect(find.byKey(const Key('relay-move-missing')), findsNothing);
      });
    });

    testWidgets('a backup can be saved first, and the move then goes ahead', (
      tester,
    ) async {
      await toConfirm(tester);
      expect(find.text('Save a backup first'), findsOneWidget);
      await tapKey(tester, 'relay-move-backup');
      expect(backups, 1);
      expect(relayMoves, isEmpty);

      await tapKey(tester, 'relay-move-confirm');
      expect(events, ['verify', 'backup', 'move to relay']);
      expect(relayMoves, ['https://new.example']);
    });

    testWidgets('a copy can be exported first, and the move then goes ahead', (
      tester,
    ) async {
      await toConfirm(tester);
      await tapKey(tester, 'relay-move-export');
      expect(exports, 1);
      expect(relayMoves, isEmpty);

      await tapKey(tester, 'relay-move-confirm');
      expect(events, ['verify', 'export', 'move to relay']);
      expect(relayMoves, ['https://new.example']);
      expect(find.text('Your notes are moving to new.example'), findsOneWidget);
      expect(find.textContaining('move your other devices'), findsOneWidget);

      await tapKey(tester, 'relay-move-close');
      expect(result, isTrue);
    });

    testWidgets('says which notes this device could not bring', (tester) async {
      relayMoveReport = const RelayMoveReport(
        notes: 4,
        unreachable: 1,
        tooLarge: 2,
      );
      await toConfirm(tester);
      await tapKey(tester, 'relay-move-confirm');
      expect(
        find.textContaining('1 note shared with you could not be opened'),
        findsOneWidget,
      );
      expect(
        find.textContaining('2 notes are too large to send in one piece'),
        findsOneWidget,
      );
    });

    testWidgets('the server in use is refused', (tester) async {
      await pump(tester, mode: RelaySetupMode.moveCollection, profile: inUse);
      await enterUrl(tester, 'wss://old.example');
      expect(
        find.text('You are already using this sync server.'),
        findsOneWidget,
      );
      expect(verified, isEmpty);
    });

    testWidgets('a server with notes here is moved into, and the old '
        'collection can then be removed (ADR 0040 §9)', (tester) async {
      const taken = RelayProfile(id: 'other', url: 'https://taken.example');
      relayMoveReport = const RelayMoveReport(notes: 2).asMerged();
      final removed = <String>[];
      await pump(
        tester,
        mode: RelaySetupMode.moveCollection,
        profile: inUse,
        profiles: const [inUse, taken],
        onRemoveCollection: (profile) async => removed.add(profile.id),
      );
      // A server this device has notes on needs no key typed: it has one.
      await enterUrl(tester, 'https://taken.example');
      expect(find.byKey(const Key('relay-setup-access')), findsNothing);
      expect(verified, ['https://taken.example']);
      expect(
        find.textContaining('already has notes on taken.example'),
        findsOneWidget,
      );

      await tapKey(tester, 'relay-move-confirm');
      expect(find.text('Your notes are on taken.example'), findsOneWidget);
      expect(find.textContaining('still on this device'), findsOneWidget);

      await tapKey(tester, 'relay-move-remove-old');
      expect(
        find.byKey(const Key('relay-move-remove-old-confirm')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('relay-move-remove-old-yes')));
      await tester.pumpAndSettle();
      expect(removed, ['relay']);
      expect(find.byKey(const Key('relay-move-removed-old')), findsOneWidget);
    });

    testWidgets('a move that fails before it is written can be tried again', (
      tester,
    ) async {
      relayMoveFails = StateError('Sync did not stop. Nothing has moved.');
      await toConfirm(tester);
      await tapKey(tester, 'relay-move-confirm');
      expect(find.text('Could not move your notes'), findsOneWidget);
      expect(find.textContaining('Nothing has moved'), findsOneWidget);
      expect(find.byKey(const Key('relay-setup-retry')), findsOneWidget);
      expect(find.byKey(const Key('relay-setup-close')), findsNothing);
      expect(result, isNull);
    });

    testWidgets('a move that fails after it was written is reported, not '
        'retried', (tester) async {
      relayMoveFails = const SyncNotStartedAfterMove(
        'Your notes have moved to https://new.example and are available '
        'offline. Sync could not start: no network',
      );
      await toConfirm(tester);
      await tapKey(tester, 'relay-move-confirm');
      expect(find.textContaining('have moved'), findsOneWidget);
      expect(find.byKey(const Key('relay-setup-retry')), findsNothing);
      await tapKey(tester, 'relay-setup-close');
      expect(result, isTrue);
    });

    group('deleting the copy on the old server (ADR 0040 §6)', () {
      const withKey = RelayProfile(
        id: 'relay',
        url: 'https://old.example',
        access: 'old-key',
      );

      Future<void> moved(WidgetTester tester) async {
        await pump(
          tester,
          mode: RelaySetupMode.moveCollection,
          profile: withKey,
        );
        await enterUrl(tester, 'https://new.example');
        await enterAccess(tester, null);
        await tapKey(tester, 'relay-move-confirm');
      }

      testWidgets('is offered once the move is done, and asks first', (
        tester,
      ) async {
        relayMoveReport = const RelayMoveReport(notes: 3, caughtUp: true);
        await moved(tester);
        expect(find.text('The copy on old.example'), findsOneWidget);

        await tapKey(tester, 'relay-clear-old');
        expect(
          find.byKey(const Key('relay-clear-old-confirm')),
          findsOneWidget,
        );
        expect(
          find.textContaining('once all your devices have moved'),
          findsOneWidget,
        );
        expect(
          find.textContaining('cannot be moved back to old.example'),
          findsOneWidget,
        );
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(clears, isEmpty, reason: 'nothing goes without a yes');

        clearReport = const OldRelayReport(
          deleted: 2,
          account: true,
          shared: 1,
          copied: 3,
        );
        await tapKey(tester, 'relay-clear-old');
        await tester.tap(find.byKey(const Key('relay-clear-old-delete')));
        await tester.pumpAndSettle();
        expect(clears, ['https://old.example with old-key']);
        final report = tester
            .widget<Text>(find.byKey(const Key('relay-clear-old-report')))
            .data!;
        expect(
          report,
          contains('Deleted from old.example: 2 notes and your account.'),
        );
        expect(report, contains('3 attachment files the new server'));
        expect(report, contains('1 shared list stays on old.example'));
        expect(find.byKey(const Key('relay-clear-old')), findsNothing);

        await tapKey(tester, 'relay-move-close');
        expect(result, isTrue);
      });

      testWidgets('is not offered by a device that was behind when it left', (
        tester,
      ) async {
        relayMoveReport = const RelayMoveReport(notes: 3);
        await moved(tester);
        expect(find.byKey(const Key('relay-clear-old')), findsNothing);
        expect(find.text('The copy on old.example'), findsNothing);
      });

      testWidgets('a refusal is shown and can be tried again', (tester) async {
        relayMoveReport = const RelayMoveReport(notes: 3, caughtUp: true);
        clearFails = 'The new sync server does not have all your notes yet';
        await moved(tester);
        await tapKey(tester, 'relay-clear-old');
        await tester.tap(find.byKey(const Key('relay-clear-old-delete')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('relay-clear-old-error')), findsOneWidget);
        expect(
          find.textContaining('does not have all your notes'),
          findsOneWidget,
        );

        clearFails = null;
        await tapKey(tester, 'relay-clear-old');
        await tester.tap(find.byKey(const Key('relay-clear-old-delete')));
        await tester.pumpAndSettle();
        expect(clears, hasLength(2));
        expect(find.byKey(const Key('relay-clear-old-error')), findsNothing);
        expect(find.byKey(const Key('relay-clear-old-report')), findsOneWidget);
      });
    });

    testWidgets('back from the question leaves nothing moved', (tester) async {
      await toConfirm(tester);
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('relay-setup-url')), findsOneWidget);
      expect(relayMoves, isEmpty);
    });

    group('to a server this device already knows', () {
      const other = RelayProfile(
        id: 'other',
        url: 'https://other.example',
        access: 'otherkey',
      );
      late DefaultRelay builtIn;
      setUp(() {
        builtIn = DefaultRelay.parse(
          relay: 'https://sync.example.com',
          access: key,
        )!;
      });

      testWidgets('offers the built-in server and saved ones, not the one '
          'in use', (tester) async {
        await pump(
          tester,
          mode: RelaySetupMode.moveCollection,
          profile: inUse,
          profiles: const [inUse, other],
          defaultRelay: builtIn,
        );
        expect(
          find.byKey(const Key('relay-move-known-https://other.example')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('relay-move-known-https://sync.example.com')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('relay-move-known-https://old.example')),
          findsNothing,
        );
        expect(find.textContaining(key), findsNothing);
      });

      testWidgets('picking the built-in server moves with its key, never '
          'shown or typed', (tester) async {
        await pump(
          tester,
          mode: RelaySetupMode.moveCollection,
          profile: inUse,
          profiles: const [inUse],
          defaultRelay: builtIn,
        );
        await tapKey(tester, 'relay-move-known-https://sync.example.com');
        expect(find.byKey(const Key('relay-setup-access')), findsNothing);
        expect(verified, ['https://sync.example.com with $key']);
        expect(find.text('Move to sync.example.com?'), findsOneWidget);
        await tapKey(tester, 'relay-move-confirm');
        expect(relayMoves, ['https://sync.example.com with $key']);
        expect(find.textContaining(key), findsNothing);
      });

      testWidgets('picking a saved server uses its own key', (tester) async {
        await pump(
          tester,
          mode: RelaySetupMode.moveCollection,
          profile: inUse,
          profiles: const [inUse, other],
        );
        await tapKey(tester, 'relay-move-known-https://other.example');
        expect(verified, ['https://other.example with otherkey']);
        expect(
          find.textContaining('This device already has notes on other.example'),
          findsOneWidget,
        );
      });

      testWidgets('typing a known address skips the key step', (tester) async {
        await pump(
          tester,
          mode: RelaySetupMode.moveCollection,
          profile: inUse,
          profiles: const [inUse],
          defaultRelay: builtIn,
        );
        await enterUrl(tester, 'https://sync.example.com');
        expect(find.byKey(const Key('relay-setup-access')), findsNothing);
        expect(verified, ['https://sync.example.com with $key']);
      });

      testWidgets('the built-in server in use is not offered', (tester) async {
        final onBuiltIn = RelayProfile(id: 'b', url: builtIn.url);
        await pump(
          tester,
          mode: RelaySetupMode.moveCollection,
          profile: onBuiltIn,
          profiles: [onBuiltIn],
          defaultRelay: builtIn,
        );
        expect(find.byKey(const Key('relay-move-known-title')), findsNothing);
      });
    });
  });
}
