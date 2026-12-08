/// Relay profiles: what counts as one relay, and what is kept about each.
///
/// Every relay has a profile of its own and finds it again by its canonical
/// address, so the address rules are the isolation boundary: a relay spelt two
/// ways must not get two profiles, and two relays must never share one.
library;

import 'dart:convert';
import 'dart:io';

import 'package:easynotes/core/default_relay.dart';
import 'package:easynotes/core/relay_profiles.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

const _key = 'easynotes.relay-profiles';

void main() {
  group('canonicalRelayUrl', () {
    // The core's half of this is `core/tests/relay_address.rs`, over the same
    // file. `flutter test` runs from `app/`.
    final cases =
        (jsonDecode(
                  File(
                    '../core/tests/fixtures/relay_addresses.json',
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>)['cases']
            as List<dynamic>;

    test('agrees with the core about every case', () {
      expect(cases, isNotEmpty);
      for (final item in cases.cast<Map<String, dynamic>>()) {
        final input = item['input'] as String;
        final expected = item['canonical'] as String?;
        String? actual;
        try {
          actual = canonicalRelayUrl(input);
        } on FormatException {
          actual = null;
        }
        expect(actual, expected, reason: jsonEncode(input));
      }
    });
  });

  group('relay links', () {
    final key = base64Url.encode(List<int>.filled(32, 1)).replaceAll('=', '');
    final id = base64Url.encode(List<int>.filled(16, 2)).replaceAll('=', '');
    final token = '$id.$key';

    test('an address alone has no key', () {
      final read = parseRelayLink('wss://Relay.Example/');
      expect(read.url, 'https://relay.example');
      expect(read.access, isNull);
    });

    test('a link carries the key in its fragment, and round-trips', () {
      final link = relayLinkFor('https://relay.example', key);
      expect(link, 'https://relay.example/#access=$key');
      final read = parseRelayLink(link);
      expect(read.url, 'https://relay.example');
      expect(read.access, key);
    });

    test('a link with anything else after the # is not a relay link', () {
      expect(
        () => parseRelayLink('https://relay.example/#join#abc'),
        throwsFormatException,
      );
      expect(
        () => parseRelayLink('https://relay.example/#access=short'),
        throwsFormatException,
      );
    });

    test('a key is 32 bytes of base64url, padding forgiven', () {
      expect(normalizeAccessKey(' $key= '), key);
      expect(normalizeAccessKey(key.substring(1)), isNull);
      expect(normalizeAccessKey('${key.substring(1)}!'), isNull);
    });

    test('a device token is an id and a secret around a dot', () {
      expect(token, matches(RegExp(r'^[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{43}$')));
      expect(normalizeAccessKey(token), token);
      expect(normalizeAccessKey(' $token= '), token);
      expect(normalizeAccessKey(key), key);

      final link = relayLinkFor('https://relay.example', token);
      expect(link, 'https://relay.example/#access=$token');
      final read = parseRelayLink(link);
      expect(read.url, 'https://relay.example');
      expect(read.access, token);
    });

    test('a bare key has a server link, a device token does not', () {
      const url = 'https://relay.example';
      expect(
        RelayProfile(id: 'shared', url: url, access: key).relayLink,
        '$url/#access=$key',
      );
      // Bound to this device: there is nobody to hand it to.
      expect(
        RelayProfile(id: 'mine', url: url, access: token).relayLink,
        isNull,
      );
    });

    test('a token that is not an id and a secret is refused', () {
      final shortId = base64Url
          .encode(List<int>.filled(15, 2))
          .replaceAll('=', '');
      final shortSecret = base64Url
          .encode(List<int>.filled(31, 1))
          .replaceAll('=', '');
      expect(normalizeAccessKey('$shortId.$key'), isNull);
      expect(normalizeAccessKey('$id.$shortSecret'), isNull);
      expect(normalizeAccessKey('.$key'), isNull);
      expect(normalizeAccessKey('$id.'), isNull);
      expect(normalizeAccessKey('$id.$key.$id'), isNull);
    });

    test('a non-canonical final character is not the same id', () {
      // A 16-byte value's last base64url character carries 2 significant bits
      // and 4 padding bits. Another character with those same top 2 bits and
      // non-zero padding spells the bytes but is not the ID the core writes.
      const alphabet =
          'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
      final last = alphabet.indexOf(id[id.length - 1]);
      final variant = '${id.substring(0, id.length - 1)}${alphabet[last | 1]}';
      expect(variant, isNot(id));
      expect(normalizeAccessKey(token), token);
      expect(normalizeAccessKey('$variant.$key'), isNull);
    });
  });

  group('RelayProfiles', () {
    setUp(() => FlutterSecureStorage.setMockInitialValues({}));

    Future<Map<String, dynamic>> stored() async =>
        jsonDecode((await const FlutterSecureStorage().read(key: _key))!)
            as Map<String, dynamic>;

    test("a relay's access key is kept apart from the settings, per "
        "profile", () async {
      final key = base64Url.encode(List<int>.filled(32, 2)).replaceAll('=', '');
      final profiles = RelayProfiles();
      await profiles.load();
      final relay = await profiles.prepare(
        'https://relay.example',
        access: key,
      );
      expect(relay.access, key);
      expect(relay.relayLink, 'https://relay.example/#access=$key');
      // Not in the settings, which an older build could rewrite without it.
      expect(jsonEncode(await stored()), isNot(contains(key)));

      final again = RelayProfiles();
      await again.load();
      final found = again.profiles.singleWhere((p) => p.id == relay.id);
      expect(found.access, key);

      final forgotten = await again.setAccess(found, null);
      expect(forgotten.access, isNull);
      final third = RelayProfiles();
      await third.load();
      expect(
        third.profiles.singleWhere((p) => p.id == relay.id).access,
        isNull,
      );
    });

    test(
      'preparing a saved relay keeps its key regardless of supplied access',
      () async {
        final key = base64Url
            .encode(List<int>.filled(32, 2))
            .replaceAll('=', '');
        final other = base64Url
            .encode(List<int>.filled(32, 3))
            .replaceAll('=', '');
        final storage = const FlutterSecureStorage();
        final profiles = RelayProfiles(storage: storage);
        await profiles.load();
        final relay = await profiles.prepare(
          'https://relay.example',
          access: key,
        );
        final changes = <String?>[];
        storage.registerListener(
          key: 'easynotes.relay-access.${relay.id}',
          listener: changes.add,
        );
        addTearDown(storage.unregisterAllListeners);

        for (final supplied in [other, 'bad', '', null]) {
          final prepared = await profiles.prepare(
            'wss://Relay.Example:443/',
            access: supplied,
          );
          expect(prepared.id, relay.id);
          expect(prepared.access, key);
        }
        expect(changes, isEmpty);
        final again = RelayProfiles();
        await again.load();
        expect(again.profiles.singleWhere((p) => p.id == relay.id).access, key);
      },
    );

    test(
      'invalid access is rejected without changing credentials or settings',
      () async {
        final key = base64Url
            .encode(List<int>.filled(32, 2))
            .replaceAll('=', '');
        final storage = const FlutterSecureStorage();
        final profiles = RelayProfiles(storage: storage);
        await profiles.load();
        final relay = await profiles.prepare(
          'https://relay.example',
          access: key,
        );
        final before = await storage.readAll();
        final changes = <String?>[];
        for (final entry in before.keys) {
          storage.registerListener(key: entry, listener: changes.add);
        }
        addTearDown(storage.unregisterAllListeners);

        for (final invalid in ['', ' ', 'bad', '$key.bad', '$key!']) {
          await expectLater(
            profiles.setAccess(relay, invalid),
            throwsFormatException,
          );
          await expectLater(
            profiles.prepare('https://new.example', access: invalid),
            throwsFormatException,
          );
          expect(
            profiles.profiles.singleWhere((p) => p.id == relay.id).access,
            key,
          );
          expect(await storage.readAll(), before);
        }
        expect(changes, isEmpty);
        expect(profiles.profiles, hasLength(2));
      },
    );

    test(
      'preparing a relay with no access accepts and normalizes a key or token',
      () async {
        final key = base64Url
            .encode(List<int>.filled(32, 2))
            .replaceAll('=', '');
        final id = base64Url
            .encode(List<int>.filled(16, 3))
            .replaceAll('=', '');
        final profiles = RelayProfiles();
        await profiles.load();
        for (final access in [key, '$id.$key']) {
          final relay = await profiles.prepare(
            'https://${access == key ? 'key' : 'token'}.example',
          );
          expect(relay.access, isNull);
          final prepared = await profiles.prepare(
            relay.url,
            access: ' $access= ',
          );
          expect(prepared.id, relay.id);
          expect(prepared.access, access);
          final again = RelayProfiles();
          await again.load();
          expect(
            again.profiles.singleWhere((p) => p.id == relay.id).access,
            access,
          );
        }
      },
    );

    test('a fresh install starts on this device, and remembers it', () async {
      final profiles = RelayProfiles();
      await profiles.load();
      expect(profiles.profiles, hasLength(1));
      expect(profiles.selected.url, isNull);

      final again = RelayProfiles();
      await again.load();
      expect(again.selected.id, profiles.selected.id);
    });

    test('one relay spelt two ways is one profile', () async {
      final profiles = RelayProfiles();
      await profiles.load();
      final first = await profiles.prepare('wss://Relay.Example/');
      final second = await profiles.prepare('https://relay.example:443');
      expect(second.id, first.id);
      expect(first.url, 'https://relay.example');
      expect(profiles.profiles, hasLength(2));
    });

    test(
      'moving local notes keeps their store and creates a separate local collection',
      () async {
        final profiles = RelayProfiles();
        await profiles.load();
        final original = profiles.selected;
        final key = base64Url
            .encode(List<int>.filled(32, 4))
            .replaceAll('=', '');
        final moved = await profiles.moveLocalToRelay(
          'wss://Relay.Example/',
          access: key,
        );
        expect(moved.id, original.id);
        expect(moved.url, 'https://relay.example');
        expect(moved.access, key);
        expect(profiles.selected, moved);
        final local = profiles.profiles.singleWhere((p) => p.url == null);
        expect(local.id, isNot(original.id));
        expect(local.access, isNull);

        final again = RelayProfiles();
        await again.load();
        expect(again.selected.id, original.id);
        expect(again.selected.access, key);
        expect(again.selected.url, moved.url);
        expect((await again.select(null)).id, local.id);
        expect((await again.select(moved.url)).id, original.id);
      },
    );

    test(
      'moving cannot replace a saved relay collection or move a relay again',
      () async {
        final profiles = RelayProfiles();
        await profiles.load();
        final local = profiles.selected;
        final saved = await profiles.prepare('https://relay.example');
        await expectLater(
          profiles.moveLocalToRelay('https://relay.example'),
          throwsStateError,
        );
        expect(profiles.selected.id, local.id);
        await profiles.activate(saved);
        await expectLater(
          profiles.moveLocalToRelay('https://other.example'),
          throwsStateError,
        );
        expect(profiles.selected.id, saved.id);
        expect(profiles.profiles, hasLength(2));
      },
    );

    test('an invalid access key does not move the local collection', () async {
      final profiles = RelayProfiles();
      await profiles.load();
      final local = profiles.selected;
      await expectLater(
        profiles.moveLocalToRelay('https://relay.example', access: 'bad'),
        throwsFormatException,
      );
      expect(profiles.selected, local);
      final again = RelayProfiles();
      await again.load();
      expect(again.selected.url, isNull);
      expect(again.profiles, hasLength(1));
    });

    test('different relays get different profiles', () async {
      final profiles = RelayProfiles();
      await profiles.load();
      final ids = {
        for (final url in [
          'https://relay.example',
          'http://relay.example',
          'https://relay.example:8443',
          'https://relay.example/team',
        ])
          (await profiles.prepare(url)).id,
      };
      expect(ids, hasLength(4));
      expect(ids, isNot(contains(profiles.selected.id)));
    });

    test('preparing a profile does not select it', () async {
      final profiles = RelayProfiles();
      await profiles.load();
      final local = profiles.selected;
      final target = await profiles.prepare('https://relay.example');
      expect(profiles.selected.id, local.id);
      expect((await stored())['selected'], local.id);

      // Only activating does, and it survives a restart.
      await profiles.activate(target);
      final again = RelayProfiles();
      await again.load();
      expect(again.selected.id, target.id);
      expect(again.selected.url, 'https://relay.example');
    });

    test('an address that is not a relay is refused before anything is '
        'kept', () async {
      final profiles = RelayProfiles();
      await profiles.load();
      await expectLater(
        profiles.prepare('https://relay.example?x=1'),
        throwsFormatException,
      );
      expect(profiles.profiles, hasLength(1));
    });

    test('a selection that names no profile keeps every profile', () async {
      // Every profile listed has a store and a key; a broken selection must
      // not make the app forget them and start empty.
      FlutterSecureStorage.setMockInitialValues({
        _key: jsonEncode({
          'version': 1,
          'selected': 'gone',
          'profiles': [
            {'id': 'relay', 'url': 'https://relay.example'},
            {'id': 'local', 'url': null},
          ],
        }),
      });
      final profiles = RelayProfiles();
      await profiles.load();
      expect(profiles.profiles.map((p) => p.id), ['relay', 'local']);
      expect(profiles.selected.id, 'local');
      expect((await stored())['selected'], 'local');
    });

    test(
      'settings from a newer build are refused and left as they are',
      () async {
        // ADR 0029: downgrading is not supported, and rewriting the newer
        // layout in this one would lose whatever it added.
        final newer = jsonEncode({
          'version': RelayProfiles.version + 1,
          'selected': 'relay',
          'profiles': [
            {'id': 'relay', 'url': 'https://relay.example', 'added': 'later'},
          ],
        });
        FlutterSecureStorage.setMockInitialValues({_key: newer});
        await expectLater(RelayProfiles().load(), throwsStateError);
        expect(await const FlutterSecureStorage().read(key: _key), newer);
      },
    );

    test('settings saved before they had a version are version 1', () async {
      FlutterSecureStorage.setMockInitialValues({
        _key: jsonEncode({
          'selected': 'local',
          'profiles': [
            {'id': 'local', 'url': null},
          ],
        }),
      });
      final profiles = RelayProfiles();
      await profiles.load();
      expect(profiles.selected.id, 'local');
    });
  });

  group('the key a preconfigured build comes with', () {
    String keyOf(int byte) =>
        base64Url.encode(List<int>.filled(32, byte)).replaceAll('=', '');
    DefaultRelay builtIn(String key) =>
        DefaultRelay.parse(relay: 'https://sync.example.com', access: key)!;

    setUp(() => FlutterSecureStorage.setMockInitialValues({}));

    test('is used but not saved, so a new build carries a new key', () async {
      final old = keyOf(4), rotated = keyOf(5);
      final storage = const FlutterSecureStorage();
      final profiles = RelayProfiles(defaultRelay: builtIn(old));
      await profiles.load();
      final moved = await profiles.moveLocalToRelay(
        'https://sync.example.com',
        access: old,
      );
      expect(moved.access, old);
      expect(
        await storage.read(key: 'easynotes.relay-access.${moved.id}'),
        isNull,
      );

      final same = RelayProfiles(defaultRelay: builtIn(old));
      await same.load();
      expect(same.selected.access, old);

      final updated = RelayProfiles(defaultRelay: builtIn(rotated));
      await updated.load();
      expect(updated.selected.id, moved.id);
      expect(updated.selected.access, rotated);
    });

    test('a key of your own for that relay is saved and wins', () async {
      final own = keyOf(6);
      final profiles = RelayProfiles(defaultRelay: builtIn(keyOf(4)));
      await profiles.load();
      final moved = await profiles.moveLocalToRelay(
        'https://sync.example.com',
        access: own,
      );
      final again = RelayProfiles(defaultRelay: builtIn(keyOf(5)));
      await again.load();
      expect(again.profiles.singleWhere((p) => p.id == moved.id).access, own);
    });

    test('a build without one keeps saving keys as before', () async {
      final key = keyOf(4);
      final storage = const FlutterSecureStorage();
      final profiles = RelayProfiles();
      await profiles.load();
      final moved = await profiles.moveLocalToRelay(
        'https://sync.example.com',
        access: key,
      );
      expect(
        await storage.read(key: 'easynotes.relay-access.${moved.id}'),
        key,
      );
    });
  });
}
