/// The relay a preconfigured build comes with, read from its two defines.
///
/// What these hold: a build with neither define has no default, which is what
/// keeps self-hosted builds and forks exactly as they were; and a define this
/// build cannot use safely is no default rather than a crash.
library;

import 'dart:convert';

import 'package:easynotes/core/default_relay.dart';
import 'package:easynotes/core/relay_profiles.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final key = base64Url.encode(List<int>.filled(32, 7)).replaceAll('=', '');
  final id = base64Url.encode(List<int>.filled(16, 1)).replaceAll('=', '');

  test('a build without the defines has no default relay', () {
    // `flutter test` passes no dart-defines, so this is the ordinary build.
    expect(buildDefaultRelay, isNull);
    expect(DefaultRelay.parse(relay: '', access: ''), isNull);
    expect(DefaultRelay.parse(relay: '  ', access: ' '), isNull);
  });

  test('an https address and a key are the default, canonical', () {
    final relay = DefaultRelay.parse(
      relay: ' https://Sync.Example.com:443/ ',
      access: ' $key ',
    )!;
    expect(relay.url, 'https://sync.example.com');
    expect(relay.access, key);
    expect(relay.host, 'sync.example.com');
  });

  test('wss is the same relay as https', () {
    expect(
      DefaultRelay.parse(relay: 'wss://sync.example.com', access: key)!.url,
      'https://sync.example.com',
    );
  });

  test('an address with no key is an open relay', () {
    final relay = DefaultRelay.parse(
      relay: 'https://sync.example.com',
      access: '',
    )!;
    expect(relay.access, isNull);
  });

  test('plain http is only a default on this machine', () {
    expect(
      DefaultRelay.parse(relay: 'http://sync.example.com', access: key),
      isNull,
    );
    expect(
      DefaultRelay.parse(relay: 'ws://10.0.2.2:8080', access: key),
      isNull,
    );
    for (final dev in [
      'http://127.0.0.1:8080',
      'http://localhost:8080',
      'http://[::1]:8080',
    ]) {
      expect(
        DefaultRelay.parse(relay: dev, access: key),
        isNotNull,
        reason: dev,
      );
    }
  });

  test('anything that is not a usable relay or key is no default', () {
    for (final (relay, access) in [
      ('sync.example.com', key),
      ('ftp://sync.example.com', key),
      ('https://sync.example.com/#access=$key', ''),
      ('https://sync.example.com?x=1', key),
      ('https://user@sync.example.com', key),
      ('https://sync.example.com', 'not-a-key'),
      ('https://sync.example.com', '${key}AA'),
      // A device token belongs to one device; every install cannot share it.
      ('https://sync.example.com', '$id.$key'),
      // A key with nowhere to use it.
      ('', key),
    ]) {
      expect(
        DefaultRelay.parse(relay: relay, access: access),
        isNull,
        reason: '$relay / $access',
      );
    }
  });

  test('the key never appears in its description', () {
    final relay = DefaultRelay.parse(
      relay: 'https://sync.example.com',
      access: key,
    )!;
    expect('$relay', isNot(contains(key)));
    expect('$relay', contains('sync.example.com'));
  });

  group('sharing', () {
    final relay = DefaultRelay.parse(
      relay: 'https://sync.example.com',
      access: key,
    )!;
    final other = base64Url.encode(List<int>.filled(32, 9)).replaceAll('=', '');

    test('the built-in key is never handed on', () {
      expect(
        relay.shareableAccess(
          RelayProfile(id: 'a', url: 'https://sync.example.com', access: key),
        ),
        isNull,
      );
    });

    test('any other key is the profile’s own, as before', () {
      expect(
        relay.shareableAccess(
          RelayProfile(id: 'a', url: 'https://sync.example.com', access: other),
        ),
        other,
      );
      expect(
        relay.shareableAccess(
          RelayProfile(id: 'b', url: 'https://mine.example', access: other),
        ),
        other,
      );
    });

    test('a link to the built-in relay without a key gets it back', () {
      expect(relay.accessFor('wss://SYNC.example.com/', null), key);
      expect(relay.accessFor('https://sync.example.com', other), other);
      expect(relay.accessFor('https://mine.example', null), isNull);
      expect(relay.accessFor('not an address', null), isNull);
    });
  });
}
