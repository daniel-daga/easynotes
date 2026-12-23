/// Moving from one relay's profile to another's, against fakes.
///
/// `relay_sync_test.dart` switches between two real relays; this holds the
/// order the switch happens in, and what it does when a step fails, which a
/// real store cannot be made to fail on cue.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'support/fake_note_library.dart';
import 'package:easynotes/core/note_library.dart';
import 'package:easynotes/core/relay_profiles.dart';
import 'package:easynotes/core/attachment_files.dart' show PickedFile;
import 'package:easynotes/core/relay_session.dart';
import 'package:easynotes/core/sync_status.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

/// A library whose dispose is recorded, and can be told to lose a write on
/// the way out.
/// A library whose relay never answers a catch-up.
class _SlowLibrary extends _Library {
  _SlowLibrary(super.name);

  @override
  Future<void> syncNow() => Completer<void>().future;
}

class _Library extends FakeNoteLibrary {
  _Library(this.name, {super.canJoin});

  final String name;
  bool disposed = false;
  String? refuseOnDispose;
  bool refuseConnection = false;

  @override
  Future<void> connect(String url, {String? access}) async {
    await super.connect(url, access: access);
    if (refuseConnection) throw StateError('sync worker unavailable');
  }

  @override
  Future<void> dispose() async {
    calls.add('dispose()');
    disposed = true;
    if (refuseOnDispose != null) pushStorageError(refuseOnDispose!);
    await super.dispose();
  }
}

/// Profiles whose writes can be made to fail.
class _Profiles extends RelayProfiles {
  bool failActivate = false;
  bool failMove = false;
  bool failMoveRelay = false;

  @override
  Future<RelayProfile> moveRelay(
    RelayProfile profile,
    String address, {
    String? access,
  }) async {
    if (failMoveRelay) throw StateError('keychain refused');
    return super.moveRelay(profile, address, access: access);
  }

  @override
  Future<RelayProfile> moveLocalToRelay(
    String address, {
    String? access,
  }) async {
    if (failMove) throw StateError('keychain refused');
    return super.moveLocalToRelay(address, access: access);
  }

  @override
  Future<void> activate(RelayProfile profile) async {
    if (failActivate) {
      failActivate = false;
      throw StateError('keychain refused');
    }
    await super.activate(profile);
  }
}

void main() {
  late _Profiles profiles;
  late List<String> events;
  late List<_Library> opened;
  Object? failOpen;
  bool autoAccount = true;
  String? Function(RelayProfile)? accountOf;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    profiles = _Profiles();
    await profiles.load();
    events = [];
    opened = [];
    failOpen = null;
    autoAccount = true;
    accountOf = null;
  });

  Future<NoteLibrary> open(
    RelayProfile profile, {
    bool connect = true,
    bool allowEphemeral = true,
  }) async {
    events.add('open(${profile.url}, connect: $connect)');
    if (failOpen != null) throw failOpen!;
    final library = _Library(profile.url ?? 'local');
    if (profile.url != null && autoAccount) {
      // A server profile always has the account that belongs to it (ADR 0031).
      await library.createAccount();
      library.calls.clear();
    }
    library.accountIdOverride = accountOf?.call(profile);
    if (connect && profile.url != null) await library.connect(profile.url!);
    opened.add(library);
    return library;
  }

  RelaySession session(_Library library) {
    final session = RelaySession(
      profiles: profiles,
      library: library,
      profile: profiles.selected,
      open: open,
    );
    session.onRelease = (l) async =>
        events.add('release(${(l as _Library).name})');
    session.onInstall = (l) => events.add('install(${(l as _Library).name})');
    return session;
  }

  test('a switch opens the target, retires the old library, then connects '
      'the new one', () async {
    final local = _Library('local');
    final s = session(local);
    await s.switchTo('wss://Relay.Example/');

    expect(s.profile.url, 'https://relay.example');
    expect(s.library, same(opened.single));
    expect(events, [
      'open(https://relay.example, connect: false)',
      'release(local)',
      'install(https://relay.example)',
    ]);
    // Kept before it was closed; closed before the next one connected.
    expect(local.calls, containsAllInOrder(['flush()', 'dispose()']));
    expect(opened.single.calls, ['connect(https://relay.example)']);
    expect(local.calls.where((c) => c.startsWith('connect')), isEmpty);

    final again = RelayProfiles();
    await again.load();
    expect(again.selected.url, 'https://relay.example');
  });

  test('switching back reopens the same profile', () async {
    final s = session(_Library('local'));
    final local = s.profile;
    await s.switchTo('https://relay.example');
    await s.switchTo(null);
    expect(s.profile.id, local.id);
    expect(profiles.profiles, hasLength(2));
  });

  test(
    'moving a local collection preserves the open library and account',
    () async {
      final local = _Library('local');
      await local.createAccount();
      final id = await local.createNote();
      local.calls.clear();
      final s = session(local);
      final originalId = s.profile.id;
      await s.moveLocalToRelay('wss://Relay.Example/');
      expect(s.profile.id, originalId);
      expect(s.profile.url, 'https://relay.example');
      expect(s.library, same(local));
      expect(local.notes.single.id, id);
      expect(local.hasAccount, isTrue);
      expect(local.disposed, isFalse);
      expect(local.calls, ['flush()', 'connect(https://relay.example)']);
      expect(events, isEmpty);
      final again = RelayProfiles();
      await again.load();
      expect(again.selected.id, originalId);
      expect(again.selected.url, s.profile.url);
    },
  );

  test(
    'a move refused by storage leaves notes local and never connects',
    () async {
      final local = _Library('local');
      final s = session(local);
      profiles.failMove = true;
      await expectLater(
        s.moveLocalToRelay('https://relay.example'),
        throwsStateError,
      );
      expect(s.profile.url, isNull);
      expect(s.library, same(local));
      expect(local.disposed, isFalse);
      expect(local.calls, ['flush()']);
      final again = RelayProfiles();
      await again.load();
      expect(again.selected.url, isNull);
    },
  );

  test('a move refuses unsaved notes and ephemeral tabs', () async {
    for (final local in [
      _Library('local', canJoin: false),
      _Library('local')..pushStorageError('QuotaExceededError'),
    ]) {
      final s = session(local);
      await expectLater(
        s.moveLocalToRelay('https://relay.example'),
        throwsStateError,
      );
      expect(s.profile.url, isNull);
      expect(local.disposed, isFalse);
      expect(local.calls.where((c) => c.startsWith('connect')), isEmpty);
    }
  });

  test(
    'a connection failure after a move keeps the collection durable and offline',
    () async {
      final local = _Library('local')..refuseConnection = true;
      final s = session(local);
      final id = await local.createNote();
      await expectLater(
        s.moveLocalToRelay('https://relay.example'),
        throwsA(isA<SyncNotStartedAfterMove>()),
      );
      expect(s.profile.url, 'https://relay.example');
      expect(local.notes.single.id, id);
      expect(local.disposed, isFalse);
      final again = RelayProfiles();
      await again.load();
      expect(again.selected.id, s.profile.id);
      expect(again.selected.url, s.profile.url);
    },
  );

  test(
    'the relay already selected is not a switch, however it is spelt',
    () async {
      final s = session(_Library('local'));
      await s.switchTo('https://relay.example');
      events.clear();
      await s.switchTo('wss://relay.example:443/');
      expect(events, isEmpty);
    },
  );

  test(
    'supplied access never replaces a saved key when switching or already selected',
    () async {
      final key = base64Url.encode(List<int>.filled(32, 2)).replaceAll('=', '');
      final other = base64Url
          .encode(List<int>.filled(32, 3))
          .replaceAll('=', '');
      final relay = await profiles.prepare(
        'https://relay.example',
        access: key,
      );
      final s = session(_Library('local'));
      for (final supplied in [other, 'bad']) {
        await s.switchTo('wss://Relay.Example:443/', access: supplied);
        expect(s.profile.id, relay.id);
        expect(s.profile.access, key);
        expect((s.library as _Library).calls, [
          'connect(https://relay.example, $key)',
        ]);
        await s.switchTo('https://relay.example', access: supplied);
        expect(s.profile.access, key);
        expect((s.library as _Library).calls, [
          'connect(https://relay.example, $key)',
        ]);
        final again = RelayProfiles();
        await again.load();
        expect(again.selected.access, key);
        await s.switchTo(null);
      }
    },
  );

  test(
    'an empty access slot accepts a key; explicit changes and forgetting still work',
    () async {
      final key = base64Url.encode(List<int>.filled(32, 2)).replaceAll('=', '');
      final other = base64Url
          .encode(List<int>.filled(32, 3))
          .replaceAll('=', '');
      final s = session(_Library('local'));
      await s.switchTo('https://relay.example');
      final library = s.library as _Library;
      library.calls.clear();
      await s.switchTo('https://relay.example', access: ' $key= ');
      expect(s.profile.access, key);
      expect(library.calls, ['connect(https://relay.example, $key)']);
      library.calls.clear();
      final before = await const FlutterSecureStorage().readAll();
      await expectLater(s.setAccess('bad'), throwsFormatException);
      expect(s.profile.access, key);
      expect(library.calls, isEmpty);
      expect(await const FlutterSecureStorage().readAll(), before);
      await s.setAccess(' $other= ');
      expect(s.profile.access, other);
      await s.setAccess(null);
      expect(s.profile.access, isNull);
      expect(library.calls, [
        'connect(https://relay.example, $other)',
        'connect(https://relay.example)',
      ]);
      final again = RelayProfiles();
      await again.load();
      expect(again.selected.access, isNull);
    },
  );

  test(
    'a second tap for the same relay waits for the switch under way',
    () async {
      final s = session(_Library('local'));
      final first = s.switchTo('https://a.example');
      final second = s.switchTo('wss://A.example:443/');
      expect(s.switching, isTrue);
      await Future.wait([first, second]);
      expect(s.switching, isFalse);
      expect(s.profile.url, 'https://a.example');
      expect(events.where((e) => e.startsWith('open')), hasLength(1));
    },
  );

  test('a second tap for another relay is refused, not answered with the '
      'first one', () async {
    final s = session(_Library('local'));
    final first = s.switchTo('https://a.example');
    final second = s.switchTo('https://b.example');
    expect(s.switching, isTrue);
    await expectLater(second, throwsStateError);
    await first;
    expect(s.switching, isFalse);
    expect(s.profile.url, 'https://a.example');
    expect(opened, hasLength(1));
    expect(events.where((e) => e.startsWith('open')), hasLength(1));
  });

  test('a tab with no storage is refused before anything is opened', () async {
    final tab = _Library('local', canJoin: false);
    final s = session(tab);
    await expectLater(s.switchTo('https://relay.example'), throwsStateError);
    expect(events, isEmpty);
    expect(tab.disposed, isFalse);
    expect(s.library, same(tab));
  });

  test('unsaved changes are refused before anything is opened', () async {
    final local = _Library('local')..pushStorageError('QuotaExceededError');
    final s = session(local);
    await expectLater(s.switchTo('https://relay.example'), throwsStateError);
    expect(events, isEmpty);
    expect(local.disposed, isFalse);
    expect(s.library, same(local));
  });

  test(
    'a target that will not open leaves the current library as it was',
    () async {
      final local = _Library('local');
      final s = session(local);
      failOpen = StateError('database is locked');
      await expectLater(s.switchTo('https://relay.example'), throwsStateError);
      expect(local.disposed, isFalse);
      expect(s.library, same(local));
      expect(events, ['open(https://relay.example, connect: false)']);
      final again = RelayProfiles();
      await again.load();
      expect(again.selected.url, isNull);
    },
  );

  test(
    'a selection that cannot be saved reopens the previous profile',
    () async {
      final local = _Library('local');
      final s = session(local);
      final previous = s.profile;
      profiles.failActivate = true;
      await expectLater(s.switchTo('https://relay.example'), throwsStateError);

      final target = opened.first;
      expect(target.disposed, isTrue);
      expect(target.calls.where((c) => c.startsWith('connect')), isEmpty);
      expect(local.disposed, isTrue);
      expect(s.profile.id, previous.id);
      expect(s.library, same(opened.last));
      expect(s.library, isNot(same(local)));
      expect(events.last, 'install(local)');
      final again = RelayProfiles();
      await again.load();
      expect(again.selected.id, previous.id);
    },
  );

  test('a release that fails keeps the library it was releasing', () async {
    final local = _Library('local');
    final s = session(local);
    s.onRelease = (_) async => throw StateError('alarm service refused');
    await expectLater(s.switchTo('https://relay.example'), throwsStateError);
    expect(local.disposed, isFalse);
    expect(s.library, same(local));
    expect(opened.single.disposed, isTrue);
    // Its reminders and alerts are handed back to it, and nothing was
    // opened a second time on its store.
    expect(events.last, 'install(local)');
    expect(events.where((e) => e.startsWith('open')), hasLength(1));
  });

  test('a write lost while closing keeps the person on that profile', () async {
    final local = _Library('local')..refuseOnDispose = 'QuotaExceededError';
    final s = session(local);
    final previous = s.profile;
    await expectLater(s.switchTo('https://relay.example'), throwsStateError);
    expect(s.profile.id, previous.id);
    final again = RelayProfiles();
    await again.load();
    expect(again.selected.id, previous.id);
    expect(opened.first.disposed, isTrue);
  });

  test('reopening after an account is deleted replaces the library in place, '
      'on the same profile', () async {
    final first = _Library('local');
    final s = session(first);
    final profile = s.profile;
    await s.reopen();
    expect(s.profile.id, profile.id);
    expect(first.disposed, isTrue);
    expect(s.library, same(opened.single));
    expect(s.generation, 1);
    expect(events, [
      'release(local)',
      'open(null, connect: true)',
      'install(local)',
    ]);
  });

  test(
    'a new server and its account are set up together before connecting',
    () async {
      final local = _Library('local');
      final id = await local.createNote();
      local.calls.clear();
      final s = session(local);

      await s.connectNewServer(
        'wss://Relay.Example/',
        moveNotes: true,
        setUpAccount: (library, profile) async {
          expect(profile.url, 'https://relay.example');
          await library.createAccount();
          return library.hasAccount;
        },
      );

      expect(s.profile.url, 'https://relay.example');
      expect(s.library, same(local));
      expect(local.hasAccount, isTrue);
      expect(local.notes.single.id, id);
      expect(
        local.calls,
        containsAllInOrder([
          'createAccount()',
          'flush()',
          'connect(https://relay.example)',
        ]),
      );
    },
  );

  test('cancelling an account before it exists writes nothing', () async {
    final local = _Library('local');
    final id = await local.createNote();
    final s = session(local);

    await expectLater(
      s.connectNewServer(
        'https://relay.example',
        moveNotes: true,
        setUpAccount: (_, _) async => false,
      ),
      throwsA(isA<SyncSetupCancelled>()),
    );

    expect(s.profile.url, isNull);
    expect(s.library, same(local));
    expect(local.hasAccount, isFalse);
    expect(local.notes.single.id, id);
    expect(local.calls.where((c) => c.startsWith('connect')), isEmpty);
  });

  test('starting empty keeps the local notes and gives the server a fresh '
      'profile', () async {
    autoAccount = false;
    final local = _Library('local');
    await local.createNote();
    final s = session(local);

    await s.connectNewServer(
      'https://relay.example',
      moveNotes: false,
      setUpAccount: (library, profile) async {
        expect(profile.url, 'https://relay.example');
        await library.createAccount();
        return library.hasAccount;
      },
    );

    expect(s.profile.url, 'https://relay.example');
    expect(s.library, isNot(same(local)));
    expect(s.library.hasAccount, isTrue);
    expect(profiles.profiles.where((p) => p.url == null), isNotEmpty);
    expect(events, [
      'open(https://relay.example, connect: false)',
      'release(local)',
      'install(https://relay.example)',
    ]);
  });

  test('a new server from a server profile opens a fresh collection', () async {
    final s = session(_Library('local'));
    await s.switchTo('https://a.example');
    autoAccount = false;
    events.clear();

    await s.connectNewServer(
      'https://b.example',
      moveNotes: false,
      setUpAccount: (library, _) async {
        await library.createAccount();
        return library.hasAccount;
      },
    );

    expect(s.profile.url, 'https://b.example');
    expect(
      profiles.profiles.where((p) => p.url == 'https://a.example'),
      hasLength(1),
    );
    expect(
      profiles.profiles.where((p) => p.url == 'https://b.example'),
      hasLength(1),
    );
  });

  test('ending a server relationship keeps the collection and forgets the '
      'address', () async {
    final s = session(_Library('local'));
    await s.switchTo('https://relay.example');
    final serverId = s.profile.id;

    await s.reopenAsLocal();

    expect(s.profile.id, serverId);
    expect(s.profile.url, isNull);
    final again = RelayProfiles();
    await again.load();
    expect(again.selected.id, serverId);
    expect(again.selected.url, isNull);
    expect(
      again.profiles.where((p) => p.url == 'https://relay.example'),
      isEmpty,
    );
  });

  group('two local collections', () {
    /// Settings as a deleted account used to leave them.
    Future<void> store(String selected) async {
      FlutterSecureStorage.setMockInitialValues({
        'easynotes.onboarding': 'complete',
        'easynotes.relay-profiles': jsonEncode({
          'version': 1,
          'selected': selected,
          'profiles': [
            {'id': 'one', 'url': null},
            {'id': 'two', 'url': null},
            {'id': 'relay', 'url': 'https://relay.example'},
          ],
        }),
      });
      profiles = _Profiles();
      await profiles.load();
    }

    Future<void> drop({
      Set<String> withNotes = const {},
      Set<String> withAccount = const {},
      Set<String> broken = const {},
    }) => dropEmptyLocals(profiles, (
      profile, {
      connect = true,
      allowEphemeral = true,
    }) async {
      expect(connect, isFalse);
      expect(allowEphemeral, isFalse);
      if (broken.contains(profile.id)) throw StateError('cannot be opened');
      final library = _Library(profile.id);
      opened.add(library);
      if (withNotes.contains(profile.id)) await library.createNote();
      if (withAccount.contains(profile.id)) await library.createAccount();
      return library;
    });

    Future<(List<String>, String)> stored() async {
      final again = RelayProfiles();
      await again.load();
      return ([for (final p in again.profiles) p.id], again.selected.id);
    }

    test('an empty one is dropped, and the one with notes opens', () async {
      await store('one');
      await drop(withNotes: {'two'});
      final (ids, selected) = await stored();
      expect(ids, ['two', 'relay']);
      expect(selected, 'two');
      expect(opened.every((library) => library.disposed), isTrue);
    });

    test('both empty: the one in use stays', () async {
      await store('two');
      await drop();
      final (ids, selected) = await stored();
      expect(ids, ['two', 'relay']);
      expect(selected, 'two');
    });

    test('a server in use stays selected', () async {
      await store('relay');
      await drop();
      final (ids, selected) = await stored();
      expect(ids, ['one', 'relay']);
      expect(selected, 'relay');
    });

    test('nothing with notes or an account, and nothing unreadable, is ever '
        'dropped', () async {
      await store('one');
      await drop(withNotes: {'one'}, withAccount: {'two'});
      expect((await stored()).$1, ['one', 'two', 'relay']);
      await drop(withNotes: {'one'}, broken: {'two'});
      expect((await stored()).$1, ['one', 'two', 'relay']);
    });

    test('one local collection is not even opened', () async {
      profiles = _Profiles();
      FlutterSecureStorage.setMockInitialValues({});
      await profiles.load();
      await drop();
      expect(opened, isEmpty);
    });
  });

  test('a library with no account refuses to connect', () async {
    final local = FakeNoteLibrary();
    await expectLater(local.connect('https://relay.example'), throwsStateError);
    expect(local.hasAccount, isFalse);
  });

  group('moving to another relay (ADR 0040)', () {
    /// A session on the old relay, with an account and one note.
    Future<(RelaySession, _Library)> onOldRelay() async {
      final s = session(_Library('local'));
      await s.switchTo('https://old.example');
      final library = s.library as _Library;
      await library.createNote();
      library.calls.clear();
      events.clear();
      return (s, library);
    }

    test('the library is made ready, then the address changes, then it '
        'connects to the new relay; nothing is closed', () async {
      final (s, library) = await onOldRelay();
      final id = s.profile.id;

      final report = await s.moveToRelay('wss://New.Example/');

      expect(report.notes, 1);
      expect(s.profile.id, id);
      expect(s.profile.url, 'https://new.example');
      expect(s.library, same(library));
      expect(library.disposed, isFalse);
      expect(library.calls, [
        'flush()',
        'prepareRelayMove()',
        'connect(https://new.example)',
      ]);
      expect(events, isEmpty);
      final again = RelayProfiles();
      await again.load();
      expect(again.selected.id, id);
      expect(again.selected.url, 'https://new.example');
      expect(
        again.profiles.where((p) => p.url == 'https://old.example'),
        isEmpty,
        reason: 'the old address is gone, not left as a second profile',
      );
    });

    test(
      'catching up on the old relay first comes before anything changes',
      () async {
        final (s, library) = await onOldRelay();
        await s.moveToRelay('https://new.example', catchUpFirst: true);
        expect(library.calls, [
          'flush()',
          'syncNow()',
          'prepareRelayMove()',
          'connect(https://new.example)',
        ]);
      },
    );

    test('deleting the copy on the old relay waits for the new one first, '
        'and is refused for the relay in use', () async {
      final (s, library) = await onOldRelay();
      await s.moveToRelay('https://new.example');
      library.calls.clear();

      final report = await s.clearOldRelay(
        'https://old.example',
        access: 'old-key',
      );
      expect(report.deleted, 1);
      expect(library.calls, [
        'syncNow()',
        'clearOldRelay(https://old.example, access: old-key)',
      ]);

      library.calls.clear();
      await expectLater(
        s.clearOldRelay('wss://new.example/'),
        throwsStateError,
      );
      expect(library.calls, isEmpty);
    });

    test('deleting the copy on the old relay asks again while the new one '
        'catches up, and gives up without deleting', () async {
      final (s, library) = await onOldRelay();
      await s.moveToRelay('https://new.example');
      library.calls.clear();

      library.clearOldRelayWaiting = 2;
      final report = await s.clearOldRelay('https://old.example');
      expect(report.deleted, 1);
      expect(
        library.calls.where((c) => c.startsWith('clearOldRelay(')),
        hasLength(3),
      );

      library.clearOldRelayWaiting = 1000;
      await expectLater(
        s.clearOldRelay('https://old.example', patience: Duration.zero),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('Nothing was deleted'),
          ),
        ),
      );
    });

    test('a connected device tells the old relay where the notes are going '
        'before it leaves (ADR 0040 §5)', () async {
      final (s, library) = await onOldRelay();
      library.pushStatus(const SyncStatus(state: SyncState.synced));
      await s.moveToRelay('https://new.example');
      expect(library.calls, [
        'flush()',
        'markRelayMoved(https://new.example)',
        'prepareRelayMove()',
        'connect(https://new.example)',
      ]);
    });

    test(
      'an old relay that does not take the marker does not stop the move',
      () async {
        final (s, library) = await onOldRelay();
        library.pushStatus(const SyncStatus(state: SyncState.synced));
        library.markRelayMovedError = StateError('no answer');
        await s.moveToRelay('https://new.example');
        expect(s.profile.url, 'https://new.example');
        expect(library.calls, contains('prepareRelayMove()'));
      },
    );

    group('into a collection this device already has there (ADR 0040 §9)', () {
      test(
        'of the same account: everything goes up first, then that '
        'collection is opened, and the old one stays until removed',
        () async {
          final (s, library) = await onOldRelay();
          final old = s.profile;
          library.accountIdOverride = 'the account';
          accountOf = (_) => 'the account';
          final there = await profiles.prepare('https://new.example');
          library.leftToUploadAnswers = [2, 0];

          final report = await s.moveToRelay('https://new.example');

          expect(report.merged, isTrue);
          expect(s.profile.id, there.id);
          expect(s.profile.url, 'https://new.example');
          expect(library.disposed, isTrue);
          expect(library.calls.where((c) => c != 'syncNow()'), [
            'flush()',
            'prepareRelayMove()',
            'connect(https://new.example)',
            'leftToUpload()',
            'leftToUpload()',
            'prepareRelayMove()',
            'flush()',
            'dispose()',
          ]);
          expect(
            profiles.profiles.where((p) => p.id == old.id).single.url,
            'https://old.example',
            reason: 'the old collection keeps its own server',
          );

          await s.removeCollection(old);
          expect(opened.last.wiped, isTrue);
          expect(opened.last.disposed, isTrue);
          expect(profiles.profiles.where((p) => p.id == old.id), isEmpty);
          await expectLater(s.removeCollection(s.profile), throwsStateError);
        },
      );

      test('of another account: refused before anything changes', () async {
        final (s, library) = await onOldRelay();
        library.accountIdOverride = 'mine';
        accountOf = (_) => 'someone else';
        await profiles.prepare('https://new.example');

        await expectLater(
          s.moveToRelay('https://new.example'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('another account'),
            ),
          ),
        );
        expect(library.calls, isEmpty);
        expect(s.profile.url, 'https://old.example');
      });

      test('that never takes everything: the notes go back to their own '
          'server', () async {
        final (s, library) = await onOldRelay();
        library.accountIdOverride = 'the account';
        accountOf = (_) => 'the account';
        await profiles.prepare('https://new.example');
        library.leftToUploadAnswers = [3];
        s.bringIntoPatience = Duration.zero;

        await expectLater(
          s.moveToRelay('https://new.example'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('still here'),
            ),
          ),
        );
        expect(s.profile.url, 'https://old.example');
        expect(s.library, same(library));
        expect(library.disposed, isFalse);
        expect(library.calls.skip(library.calls.length - 2), [
          'prepareRelayMove()',
          'connect(https://old.example)',
        ]);
      });
    });

    test("the new relay's key is kept with the profile", () async {
      final (s, library) = await onOldRelay();
      final key = base64Url.encode(List.filled(32, 7)).replaceAll('=', '');
      await s.moveToRelay('https://new.example', access: key);
      expect(s.profile.access, key);
      expect(library.calls.last, 'connect(https://new.example, $key)');
      final again = RelayProfiles();
      await again.load();
      expect(again.selected.access, key);
    });

    test('refusals change nothing', () async {
      final (s, library) = await onOldRelay();
      await profiles.prepare('https://taken.example');
      for (final address in ['https://old.example', 'https://taken.example']) {
        await expectLater(s.moveToRelay(address), throwsStateError);
      }
      library.pushStorageError('QuotaExceededError');
      await expectLater(s.moveToRelay('https://new.example'), throwsStateError);
      expect(s.profile.url, 'https://old.example');
      expect(library.calls.where((c) => c != 'flush()'), isEmpty);
    });

    test(
      'local notes are given a server by setting up sync, not by a move',
      () async {
        final local = _Library('local');
        await local.createAccount();
        final s = session(local);
        await expectLater(
          s.moveToRelay('https://new.example'),
          throwsStateError,
        );
        expect(s.profile.url, isNull);
      },
    );

    test(
      'a library that could not be made ready stays on the old relay',
      () async {
        final (s, library) = await onOldRelay();
        library.prepareRelayMoveError = StateError('sync did not stop');
        await expectLater(
          s.moveToRelay('https://new.example'),
          throwsStateError,
        );
        expect(s.profile.url, 'https://old.example');
        final again = RelayProfiles();
        await again.load();
        expect(again.selected.url, 'https://old.example');
      },
    );

    test('settings that refuse the address leave the old one, and moving '
        'again finishes the job', () async {
      final (s, library) = await onOldRelay();
      profiles.failMoveRelay = true;
      await expectLater(s.moveToRelay('https://new.example'), throwsStateError);
      expect(s.profile.url, 'https://old.example');
      expect(library.calls.where((c) => c.startsWith('connect')), isEmpty);

      profiles.failMoveRelay = false;
      await s.moveToRelay('https://new.example');
      expect(s.profile.url, 'https://new.example');
      expect(
        library.calls.where((c) => c == 'prepareRelayMove()'),
        hasLength(2),
      );
    });

    test('a connection that fails after the move keeps the notes, moved and '
        'offline', () async {
      final (s, library) = await onOldRelay();
      library.refuseConnection = true;
      await expectLater(
        s.moveToRelay('https://new.example'),
        throwsA(isA<SyncNotStartedAfterMove>()),
      );
      expect(s.profile.url, 'https://new.example');
      final again = RelayProfiles();
      await again.load();
      expect(again.selected.url, 'https://new.example');
    });

    test('planning a move catches up with the old relay and says how it '
        'answered, changing nothing', () async {
      final (s, library) = await onOldRelay();
      library.preview = const RelayMovePreview(
        notes: 3,
        shared: 1,
        missingAttachments: 2,
        missingBytes: 2048,
      );
      library.pushStatus(const SyncStatus(state: SyncState.synced));

      final plan = await s.planMove();

      expect(plan.reach, OldRelayReach.writable);
      expect(plan.preview, library.preview);
      expect(library.calls, ['syncNow()', 'movePreview()']);
      expect(s.profile.url, 'https://old.example');
    });

    test('an old relay that is offline or read-only is said so', () async {
      final (s, library) = await onOldRelay();
      library.pushStatus(const SyncStatus.offline());
      expect((await s.planMove()).reach, OldRelayReach.unreachable);

      library.pushStatus(
        const SyncStatus(
          state: SyncState.synced,
          lastError: 'This relay is read-only until the plan is renewed.',
        ),
      );
      expect((await s.planMove()).reach, OldRelayReach.readOnly);
    });

    test('an old relay that never answers is unreachable after the patience '
        'runs out', () async {
      final s = session(_SlowLibrary('local'));
      await s.switchTo('https://old.example');
      final plan = await s.planMove(patience: const Duration(milliseconds: 10));
      expect(plan.reach, OldRelayReach.unreachable);
    });

    test('fetching attachments before a move reports progress until none is '
        'missing', () async {
      final (s, library) = await onOldRelay();
      library.preview = const RelayMovePreview(
        notes: 1,
        missingAttachments: 3,
        missingBytes: 3000,
      );
      final seen = <int>[];

      final left = await s.fetchAttachmentsForMove(
        onProgress: (now) => seen.add(now.missingAttachments),
        poll: Duration.zero,
      );

      expect(left.missingAttachments, 0);
      expect(seen, [3, 2, 1, 0]);
      expect(library.calls.first, 'fetchMissingAttachments()');
    });

    test('fetching gives up when nothing arrives, or when asked to', () async {
      final (s, library) = await onOldRelay();
      library.preview = const RelayMovePreview(
        notes: 1,
        missingAttachments: 2,
        missingBytes: 10,
      );
      library.fetchStalls = true;
      final stalled = await s.fetchAttachmentsForMove(
        stall: const Duration(milliseconds: 20),
        poll: const Duration(milliseconds: 5),
      );
      expect(stalled.missingAttachments, 2);

      library.fetchStalls = false;
      var looks = 0;
      final stopped = await s.fetchAttachmentsForMove(
        onProgress: (_) => looks++,
        stop: () => looks >= 2,
        poll: Duration.zero,
      );
      expect(stopped.missingAttachments, 1);
    });

    test('fetching while not connected fails, and nothing moves', () async {
      final (s, library) = await onOldRelay();
      library.fetchMissingError = StateError('Not connected to the server.');
      await expectLater(s.fetchAttachmentsForMove(), throwsStateError);
      expect(s.profile.url, 'https://old.example');
    });
  });

  group('restoring a backup file (ADR 0041)', () {
    test('restores, then connects again so the server gets it', () async {
      final s = session(_Library('local'));
      await s.switchTo('https://relay.example');
      final library = s.library as _Library;
      library.setUpSharing();
      library.calls.clear();

      final report = await s.restoreBackup(
        const PickedFile(name: 'x', path: '/backups/x'),
      );

      expect(report.notes, 2);
      expect(library.calls, [
        'restoreBackupFile(/backups/x)',
        'connect(https://relay.example)',
      ]);
    });

    test('a refused file still leaves sync connected, and says why', () async {
      final s = session(_Library('local'));
      await s.switchTo('https://relay.example');
      final library = s.library as _Library;
      library.setUpSharing();
      library.restoreError = StateError('another account');
      library.calls.clear();

      await expectLater(
        s.restoreBackup(PickedFile(name: 'x', bytes: Uint8List(1))),
        throwsA(isA<StateError>()),
      );
      expect(library.calls, [
        'restoreBackup(1)',
        'connect(https://relay.example)',
      ]);
    });

    test('without an account nothing is restored', () async {
      final s = session(_Library('local'));
      final library = s.library as _Library;
      await expectLater(
        s.restoreBackup(PickedFile(name: 'x', bytes: Uint8List(1))),
        throwsA(isA<StateError>()),
      );
      expect(library.calls, isNot(contains('restoreBackup(1)')));
    });
  });
}
