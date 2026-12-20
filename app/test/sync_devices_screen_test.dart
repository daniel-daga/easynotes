import 'dart:convert';

import 'support/fake_note_library.dart';
import 'package:easynotes/core/default_relay.dart';
import 'package:easynotes/core/invites.dart';
import 'package:easynotes/core/note_library.dart' show RelayMoveReport;
import 'package:easynotes/core/relay_profiles.dart';
import 'package:easynotes/core/sync_status.dart';
import 'package:easynotes/ui/account_screen.dart';
import 'package:easynotes/ui/account_transfer_screen.dart';
import 'package:easynotes/ui/note_list_screen.dart';
import 'package:easynotes/ui/relay_setup_wizard.dart';
import 'package:easynotes/ui/setup_widgets.dart';
import 'package:easynotes/ui/sync_devices_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const relay = RelayProfile(id: 'relay', url: 'https://relay.example');
const local = RelayProfile(id: 'local', url: null);

void main() {
  final key = base64Url.encode(List<int>.filled(32, 3)).replaceAll('=', '');

  /// The screen on its own, which is where a settings screen starts.
  Future<void> pump(
    WidgetTester tester,
    FakeNoteLibrary library, {
    RelayProfile profile = relay,
    List<RelayProfile> profiles = const [local, relay],
    Future<void> Function(String?)? onSetAccess,
    Future<RelayMoveReport> Function(String, {String? access})? onMoveToRelay,
    DefaultRelay? defaultRelay,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: SyncDevicesScreen(
          library: library,
          profile: profile,
          profiles: profiles,
          onSetAccess: onSetAccess,
          onMoveToRelay: onMoveToRelay,
          onSwitchRelay: (url, {access}) async {},
          defaultRelay: defaultRelay,
        ),
      ),
    );
  }

  group('a build that comes with a sync server', () {
    late DefaultRelay builtIn;
    setUp(() {
      builtIn = DefaultRelay.parse(
        relay: 'https://sync.example.com',
        access: key,
      )!;
    });

    testWidgets('setting sync up later starts at the built-in server', (
      tester,
    ) async {
      final library = FakeNoteLibrary();
      await pump(tester, library, profile: local, defaultRelay: builtIn);

      await tester.tap(find.byKey(const Key('sync-setup-step')));
      await tester.pumpAndSettle();
      expect(
        library.calls,
        contains('verifyRelay(https://sync.example.com, $key)'),
      );
      expect(find.byKey(const Key('relay-setup-url')), findsNothing);
      expect(find.textContaining(key), findsNothing);
    });

    testWidgets('your own server is still one tap away', (tester) async {
      final library = FakeNoteLibrary();
      await pump(tester, library, profile: local, defaultRelay: builtIn);

      await tester.tap(find.byKey(const Key('sync-own-server')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('relay-setup-url')), findsOneWidget);
      expect(library.calls, isNot(contains(startsWith('verifyRelay('))));
    });

    testWidgets('the built-in key is never offered as a server link', (
      tester,
    ) async {
      final library = FakeNoteLibrary()..setUpSharing();
      final profile = RelayProfile(
        id: 'beta',
        url: 'https://sync.example.com',
        access: key,
      );
      await pump(
        tester,
        library,
        profile: profile,
        profiles: [profile],
        defaultRelay: builtIn,
      );

      expect(find.byKey(const Key('relay-access-change')), findsOneWidget);
      expect(find.byKey(const Key('relay-link-copy')), findsNothing);
      expect(find.textContaining(key), findsNothing);
    });

    testWidgets('a key of your own can still be shared as before', (
      tester,
    ) async {
      final library = FakeNoteLibrary()..setUpSharing();
      final own = base64Url.encode(List<int>.filled(32, 8)).replaceAll('=', '');
      final profile = RelayProfile(
        id: 'mine',
        url: 'https://relay.example',
        access: own,
      );
      await pump(
        tester,
        library,
        profile: profile,
        profiles: [profile],
        defaultRelay: builtIn,
      );

      expect(find.byKey(const Key('relay-link-copy')), findsOneWidget);
    });
  });

  testWidgets('a server without an account is one unfinished setup', (
    tester,
  ) async {
    final library = FakeNoteLibrary()
      ..pushStatus(const SyncStatus(state: SyncState.synced));
    await pump(tester, library);

    expect(find.byKey(const Key('sync-setup-step')), findsOneWidget);
    expect(find.text('Finish sync setup'), findsOneWidget);
    expect(
      find.textContaining('The account step is still open'),
      findsOneWidget,
    );
    expect(find.text('Fully set up'), findsNothing);
    expect(find.byKey(const Key('account-settings')), findsNothing);

    await tester.tap(find.byKey(const Key('sync-setup-step')));
    await tester.pumpAndSettle();
    expect(find.byType(AccountScreen), findsOneWidget);
    expect(find.byKey(const Key('create-account-button')), findsOneWidget);
  });

  testWidgets('without a server the one setup card starts the server flow', (
    tester,
  ) async {
    final library = FakeNoteLibrary();
    await pump(tester, library, profile: local);

    expect(find.text('Sync not set up'), findsOneWidget);
    expect(find.text('Your notes are saved on this device.'), findsOneWidget);
    expect(find.byKey(const Key('sync-setup-step')), findsOneWidget);
    expect(find.text('Sync server & account'), findsOneWidget);
    expect(
      find.textContaining('Sync between your devices and share notes'),
      findsOneWidget,
    );
    expect(
      tester.widget<TextButton>(find.byKey(const Key('sync-now'))).onPressed,
      isNull,
    );

    await tester.tap(find.byKey(const Key('sync-setup-step')));
    await tester.pumpAndSettle();
    expect(find.byType(RelaySetupWizard), findsOneWidget);
  });

  testWidgets('a finished setup is one line, not a checklist', (tester) async {
    final library = FakeNoteLibrary();
    await library.createAccount();
    await pump(tester, library);

    expect(find.byKey(const Key('sync-fully-set-up')), findsOneWidget);
    expect(find.byType(SetupStep), findsNothing);
    expect(find.byKey(const Key('sync-setup-step')), findsNothing);
    expect(find.byKey(const Key('account-settings')), findsOneWidget);
    expect(find.byKey(const Key('switch-server')), findsOneWidget);
  });

  testWidgets('the status card holds the last sync and the sync button', (
    tester,
  ) async {
    final library = FakeNoteLibrary();
    await library.createAccount();
    library.pushStatus(const SyncStatus(state: SyncState.synced));
    await pump(tester, library);

    final card = find.byType(Card);
    expect(card, findsOneWidget);
    expect(
      find.descendant(of: card, matching: find.byKey(const Key('last-synced'))),
      findsOneWidget,
    );
    expect(
      find.descendant(of: card, matching: find.byKey(const Key('sync-now'))),
      findsOneWidget,
    );
    expect(find.textContaining('Last synced'), findsOneWidget);
  });

  testWidgets('manual refresh is available only for relay profiles', (
    tester,
  ) async {
    final library = FakeNoteLibrary();
    await library.createAccount();
    await pump(tester, library);
    await tester.tap(find.byKey(const Key('sync-now')));
    await tester.pumpAndSettle();
    expect(library.calls, contains('syncNow()'));

    await pump(tester, library, profile: local);
    expect(
      tester.widget<TextButton>(find.byKey(const Key('sync-now'))).onPressed,
      isNull,
    );
  });

  testWidgets('a relay error is shown where sync stands', (tester) async {
    final library = FakeNoteLibrary();
    await library.createAccount();
    await pump(tester, library);
    library.pushStatus(
      const SyncStatus(
        state: SyncState.offline,
        pending: 2,
        lastError: 'Relay unavailable',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Not syncing, 2 edits waiting'), findsOneWidget);
    expect(find.byKey(const Key('sync-error')), findsOneWidget);
    expect(find.text('Relay unavailable'), findsOneWidget);
  });

  testWidgets('a key the server refuses is never kept', (tester) async {
    final library = FakeNoteLibrary();
    await library.createAccount();
    final saved = <String?>[];
    await pump(
      tester,
      library,
      onSetAccess: (access) async => saved.add(access),
    );
    expect(find.text('No access key'), findsOneWidget);

    library.verifyRelayFails = 'the server refused this key';
    final access = find.byKey(const Key('relay-access-change'));
    await tester.scrollUntilVisible(
      access,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(access);
    await tester.pumpAndSettle();
    expect(find.byType(RelaySetupWizard), findsOneWidget);

    await tester.enterText(find.byKey(const Key('relay-setup-access')), key);
    await tester.tap(find.byKey(const Key('relay-setup-access-continue')));
    await tester.pumpAndSettle();

    expect(saved, isEmpty);
    expect(find.byKey(const Key('relay-setup-failed')), findsOneWidget);
    expect(find.textContaining('refused this key'), findsOneWidget);

    // The same key is fine once the server accepts it.
    library.verifyRelayFails = null;
    await tester.tap(find.byKey(const Key('relay-setup-retry')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('relay-setup-access-continue')));
    await tester.pumpAndSettle();

    expect(saved, [key]);
    expect(find.byType(RelaySetupWizard), findsNothing);
    expect(find.text('Access key saved'), findsOneWidget);
  });

  testWidgets(
    'how sync works explains the one decision and the local warning',
    (tester) async {
      final library = FakeNoteLibrary();
      await pump(tester, library, profile: local);

      final more = find.byKey(const Key('how-sync-works'));
      await tester.scrollUntilVisible(
        more,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(more);
      await tester.pumpAndSettle();

      expect(find.text('On this device'), findsWidgets);
      expect(find.textContaining('not backed up'), findsWidgets);
      expect(find.text('Sync server & account'), findsWidgets);
      expect(find.textContaining('twelve words'), findsOneWidget);
    },
  );

  testWidgets('Settings in the note list drawer opens the new screen', (
    tester,
  ) async {
    final library = FakeNoteLibrary();
    await library.createAccount();
    library.pushStatus(const SyncStatus(state: SyncState.synced));
    await tester.pumpWidget(
      MaterialApp(
        home: NoteListScreen(library: library, profile: relay),
      ),
    );
    await tester.tap(find.byTooltip('Open navigation menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-entry')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sync-status')));
    await tester.pumpAndSettle();

    expect(find.text('Up to date'), findsOneWidget);
    expect(find.byKey(const Key('switch-server')), findsOneWidget);
  });

  testWidgets('a device without an account can add itself with a QR code', (
    tester,
  ) async {
    final library = _TransferLibrary();
    await pump(tester, library, profile: local);

    final add = find.byKey(const Key('account-transfer'));
    expect(add, findsOneWidget);
    expect(find.text('Add this device'), findsOneWidget);

    await tester.tap(add);
    await tester.pumpAndSettle();

    expect(find.byType(AccountTransferScreen), findsOneWidget);
    expect(find.text('Add this device'), findsOneWidget);
    expect(find.byKey(const Key('scan-account-transfer')), findsOneWidget);
    expect(find.text('Add another device'), findsNothing);
  });

  testWidgets('a device with an account is not offered "Add this device"', (
    tester,
  ) async {
    final library = _TransferLibrary();
    await library.createAccount();
    await pump(tester, library);

    expect(find.text('Add this device'), findsNothing);

    await tester.scrollUntilVisible(
      find.byKey(const Key('account-settings')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('account-transfer')), findsOneWidget);
    expect(find.text('Add another device'), findsOneWidget);
  });

  testWidgets('a transfer that moved the library leaves the closed screen', (
    tester,
  ) async {
    final library = _TransferLibrary()..offerTransfer = true;
    final moved = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                key: const Key('open-sync'),
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute<void>(
                    builder: (_) => SyncDevicesScreen(
                      library: library,
                      profile: local,
                      profiles: const [local, relay],
                      onMoveLocalToRelay: (url, {access}) async =>
                          moved.add(url),
                      onSwitchRelay: (url, {access}) async {},
                    ),
                  ),
                ),
                child: const Text('Open sync'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open-sync')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('account-transfer')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('scan-account-transfer')));
    tester.state<NavigatorState>(find.byType(Navigator)).pop('{"version":1}');
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    expect(moved, [relay.url]);
    expect(find.textContaining('Account added'), findsOneWidget);
    expect(find.byType(SyncDevicesScreen, skipOffstage: false), findsNothing);
  });

  testWidgets('an account with no server is not offered a transfer it cannot '
      'finish', (tester) async {
    final library = _TransferLibrary();
    await library.createAccount();
    await pump(tester, library, profile: local);

    // The account was adopted, but the notes have not reached a relay, so a
    // QR code would have nowhere to take them and no scan would be offered.
    expect(find.text('Add this device'), findsNothing);
    expect(find.byKey(const Key('sync-setup-step')), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const Key('how-sync-works')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('Add another device'), findsNothing);
    expect(find.byKey(const Key('account-transfer')), findsNothing);
  });

  group('moving to another server (ADR 0040)', () {
    Future<RelayMoveReport> move(String url, {String? access}) async =>
        const RelayMoveReport(notes: 1);

    testWidgets('a set-up collection is offered the move, which opens at the '
        'address', (tester) async {
      final library = FakeNoteLibrary();
      await library.createAccount();
      await pump(tester, library, onMoveToRelay: move);

      await tester.tap(find.byKey(const Key('move-server')));
      await tester.pumpAndSettle();
      expect(find.text('Move to another server'), findsOneWidget);
      expect(find.byKey(const Key('relay-setup-url')), findsOneWidget);
    });

    testWidgets('notes with no server, or a server with no account, are not '
        'offered it', (tester) async {
      final library = FakeNoteLibrary();
      await pump(tester, library, onMoveToRelay: move);
      expect(find.byKey(const Key('move-server')), findsNothing);

      await library.createAccount();
      await pump(tester, library, profile: local, onMoveToRelay: move);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('move-server')), findsNothing);
    });

    testWidgets('a set-up device can follow another of its devices, by '
        'scanning that one\'s QR code (ADR 0040 §9)', (tester) async {
      final library = _TransferLibrary();
      await library.createAccount();
      await pump(tester, library, onMoveToRelay: move);

      await tester.scrollUntilVisible(
        find.byKey(const Key('follow-device')),
        200,
      );
      await tester.tap(find.byKey(const Key('follow-device')));
      await tester.pumpAndSettle();
      expect(find.byType(AccountTransferScreen), findsOneWidget);
      expect(find.text('Follow another device'), findsOneWidget);
      expect(find.byKey(const Key('scan-account-transfer')), findsOneWidget);
      expect(find.byKey(const Key('begin-account-transfer')), findsNothing);
    });

    testWidgets('following is not offered without an account, a server, or '
        'a way to move', (tester) async {
      final library = _TransferLibrary();
      await pump(tester, library, onMoveToRelay: move);
      expect(find.byKey(const Key('follow-device')), findsNothing);

      await library.createAccount();
      await pump(tester, library);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('follow-device')), findsNothing);
    });

    testWidgets('a device left behind is told where the notes went, and the '
        'move opens with that address (ADR 0040 §5)', (tester) async {
      final library = FakeNoteLibrary();
      await library.createAccount();
      library.relayMovedTo = 'https://new.example';
      await pump(tester, library, onMoveToRelay: move);

      expect(find.text('Your notes moved to new.example'), findsOneWidget);
      await tester.tap(find.byKey(const Key('follow-move')));
      await tester.pumpAndSettle();
      expect(find.text('Move to another server'), findsOneWidget);
      expect(
        tester
            .widget<EditableText>(
              find.descendant(
                of: find.byKey(const Key('relay-setup-url')),
                matching: find.byType(EditableText),
              ),
            )
            .controller
            .text,
        'https://new.example',
      );
    });

    testWidgets('a device already on that server is told nothing', (
      tester,
    ) async {
      final library = FakeNoteLibrary();
      await library.createAccount();
      library.relayMovedTo = 'wss://relay.example/';
      await pump(tester, library, onMoveToRelay: move);
      expect(find.byKey(const Key('follow-move')), findsNothing);
    });
  });
}

/// A library that can pair, so the settings screen has something to open on a
/// device that does not belong to an account yet.
class _TransferLibrary extends FakeNoteLibrary implements AccountTransfers {
  /// Whether the other device has approved a transfer to offer.
  bool offerTransfer = false;

  @override
  Future<String?> accountTransferRequestCode() async => null;

  @override
  Future<void> adoptAccountTransfer() async => setUpSharing();

  @override
  Future<void> approveAccountTransfer() async {}

  @override
  Future<String> beginAccountTransfer(
    String relayUrl,
    String? relayAccess,
  ) async => '{"version":1}';

  @override
  Future<String> beginAccountTransferFromQr(String qr) async => '123456';

  @override
  Future<void> cancelAccountTransfer() async {}

  @override
  bool accountTransferIsOurs() => false;

  @override
  Future<({String relayUrl, String? relayAccess})?>
  pollAccountTransferResult() async =>
      offerTransfer ? (relayUrl: relay.url!, relayAccess: null) : null;
}
