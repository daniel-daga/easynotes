/// Relay addresses and the locally selected notes profile.
library;

import 'dart:convert';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'default_relay.dart';

class RelayProfile {
  const RelayProfile({required this.id, required this.url, this.access});

  final String id;
  final String? url;

  /// The relay's access key or device token, base64url, if its operator gave
  /// this device one ([ADR 0028](../../../docs/decisions.md#adr-0028)). Kept
  /// in the keychain beside the profile rather than in its settings: it is
  /// not part of the relay's address, and changing it is the same profile.
  final String? access;

  String get label => url ?? 'On this device';

  /// A link that gives someone this relay and its key at once, or null for a
  /// relay with no key, whose address is all anyone needs. A device token is
  /// bound to this device, so it has no link to hand on.
  String? get relayLink {
    final url = this.url, access = this.access;
    if (url == null || access == null || isDeviceToken(access)) return null;
    return relayLinkFor(url, access);
  }

  RelayProfile withAccess(String? access) =>
      RelayProfile(id: id, url: url, access: access);
}

class RelayProfiles {
  RelayProfiles({FlutterSecureStorage? storage, this.defaultRelay})
    : _storage = storage ?? const FlutterSecureStorage();

  /// The relay this build comes with, if any. Its key is not saved with a
  /// profile: a profile on that relay with no key of its own uses whatever
  /// key the running build has, so rotating the key and shipping a new build
  /// carries every install over without anyone entering anything.
  final DefaultRelay? defaultRelay;

  static const _key = 'easynotes.relay-profiles';
  static const _onboardingKey = 'easynotes.onboarding';

  /// Where a profile's access key is kept: one keychain entry per profile, so
  /// that the settings above stay free of secrets and an older build that
  /// rewrites them cannot drop a key it does not know about.
  static String _accessKey(String profileId) =>
      'easynotes.relay-access.$profileId';

  /// The layout [_write] stores, as its `version` field says (ADR 0029).
  /// One more than the number of [_steps].
  static const version = 1;

  /// Each step takes the stored settings one version on: `_steps[0]` from 1
  /// to 2, and so on. None yet. Never edit one a release has shipped; a
  /// change is a new step at the end, with a test that loads the old layout.
  static final List<Map<String, dynamic> Function(Map<String, dynamic>)>
  _steps = [];
  final FlutterSecureStorage _storage;
  List<RelayProfile> _profiles = const [];
  String? _selectedId;
  bool _shouldShowOnboarding = false;

  List<RelayProfile> get profiles => List.unmodifiable(_profiles);
  bool get shouldShowOnboarding => _shouldShowOnboarding;
  RelayProfile get selected =>
      _profiles.singleWhere((p) => p.id == _selectedId);

  Future<void> load() async {
    final value = await _storage.read(key: _key);
    final onboarding = await _storage.read(key: _onboardingKey);
    _shouldShowOnboarding =
        onboarding == 'pending' || (value == null && onboarding != 'complete');
    if (_shouldShowOnboarding && onboarding != 'pending') {
      await _storage.write(key: _onboardingKey, value: 'pending');
    }
    var upgraded = false;
    if (value != null) {
      var json = jsonDecode(value) as Map<String, dynamic>;
      final stored = json['version'] as int? ?? 1;
      if (stored > version) {
        // Downgrading is not supported, and writing this back in the older
        // layout would drop whatever the newer one added: every profile
        // listed has a store and a key, so losing one hides its notes.
        throw StateError(
          'Sync server settings were saved by a newer version of EasyNotes '
          '(settings version $stored, this build understands $version). '
          'Update the app to open them.',
        );
      }
      for (final step in _steps.skip(stored - 1)) {
        json = step(json);
      }
      upgraded = stored < version;
      _profiles = [
        for (final item in json['profiles'] as List<dynamic>)
          RelayProfile(
            id: item['id'] as String,
            url: item['url'] as String?,
            access:
                await _storage.read(key: _accessKey(item['id'] as String)) ??
                _builtInAccess(item['url'] as String?),
          ),
      ];
      _selectedId = json['selected'] as String?;
    }
    if (_profiles.isEmpty) {
      final local = RelayProfile(id: _newId(), url: null);
      _profiles = [local];
      _selectedId = local.id;
      await _save();
    } else if (upgraded && _profiles.any((p) => p.id == _selectedId)) {
      await _save();
    } else if (!_profiles.any((p) => p.id == _selectedId)) {
      // A selection that names no profile is repaired by choosing one that
      // exists, never by starting over: every profile listed here has a store
      // and a key, and forgetting the list would hide them all.
      _selectedId =
          (_profiles.where((p) => p.url == null).firstOrNull ?? _profiles.first)
              .id;
      await _save();
    }
  }

  /// Remember that this installation has chosen how to start. A pending first
  /// run survives an app restart before the person makes that choice.
  Future<void> completeOnboarding() async {
    await _storage.write(key: _onboardingKey, value: 'complete');
    _shouldShowOnboarding = false;
  }

  Future<RelayProfile> select(String? address) async {
    final target = await prepare(address);
    await activate(target);
    return target;
  }

  /// The profile for [address], made if there is none. [access], when
  /// given, becomes its access key only if it has none saved.
  Future<RelayProfile> prepare(String? address, {String? access}) async {
    final url = address == null ? null : canonicalRelayUrl(address);
    var target =
        _profiles.where((p) => p.url == url).firstOrNull ??
        RelayProfile(id: _newId(), url: url);
    if (access != null && url != null && target.access == null) {
      target = await setAccess(target, access);
    }
    final next = [target, ..._profiles.where((p) => p.id != target.id)];
    if (!_profiles.any((p) => p.id == target.id)) {
      await _write(next, _selectedId!);
    }
    return target;
  }

  /// Keep [access] as [profile]'s access key, or forget its key when null.
  /// Returns the profile as it now is.
  Future<RelayProfile> setAccess(RelayProfile profile, String? access) async {
    final key = access == null ? null : normalizeAccessKey(access);
    if (access != null && key == null) {
      throw const FormatException('That is not an access key or device token.');
    }
    await _keepAccess(profile.id, profile.url, key);
    final updated = profile.withAccess(key);
    _profiles = [
      for (final p in _profiles)
        if (p.id == profile.id) updated else p,
    ];
    return updated;
  }

  Future<void> activate(RelayProfile profile) => _write(_profiles, profile.id);

  /// Forget [profile]'s server, keeping its notes and its place in the list as
  /// the local collection. Deleting an account ends the server relationship
  /// too (ADR 0031): a profile with a URL and no account is not a state the
  /// app may leave behind.
  Future<RelayProfile> clearRelay(RelayProfile profile) async {
    await _storage.delete(key: _accessKey(profile.id));
    final cleared = RelayProfile(id: profile.id, url: null);
    _profiles = [
      for (final p in _profiles)
        if (p.id == profile.id) cleared else p,
    ];
    await _save();
    return cleared;
  }

  /// Remove a profile that was created for a setup the person then cancelled.
  /// Never removes the last one: a device always has somewhere to keep notes.
  Future<void> remove(RelayProfile profile) async {
    if (_profiles.length <= 1) return;
    _profiles = [
      for (final p in _profiles)
        if (p.id != profile.id) p,
    ];
    await _storage.delete(key: _accessKey(profile.id));
    if (_selectedId == profile.id) {
      _selectedId =
          (_profiles.where((p) => p.url == null).firstOrNull ?? _profiles.first)
              .id;
    }
    await _save();
  }

  /// Give the selected local collection its first relay, preserving its store
  /// ID and keys. The single settings write is the move: before it succeeds
  /// the collection is local; afterwards it belongs to this relay. A fresh
  /// local profile keeps "On this device" separate, with no copied identities.
  /// Existing relay collections are never replaced or merged.
  Future<RelayProfile> moveLocalToRelay(
    String address, {
    String? access,
  }) async {
    final local = selected;
    final url = canonicalRelayUrl(address);
    if (local.url != null || _profiles.any((p) => p.url == url)) {
      throw StateError(
        'Only a local collection can move to a new sync server.',
      );
    }
    final key = access == null ? null : normalizeAccessKey(access);
    if (access != null && key == null) {
      throw const FormatException('That is not an access key or device token.');
    }
    // Save the key first without mutating the in-memory profile list. If
    // settings refuse the move, both the live and stored selection stay local.
    await _keepAccess(local.id, url, key);
    final target = RelayProfile(id: local.id, url: url, access: key);
    await _write([
      for (final profile in _profiles)
        if (profile.id == local.id) target else profile,
      RelayProfile(id: _newId(), url: null),
    ], target.id);
    return target;
  }

  /// Give [profile], which syncs with one relay, another one (ADR 0040).
  /// Same ID, so the same store, keys, account and attachments; only the
  /// address and its key change, and the single settings write is the move.
  /// The library must have been made ready for it first
  /// ([NoteLibrary.prepareRelayMove]).
  ///
  /// Refused when another profile already uses [address]: two collections
  /// are not merged here.
  Future<RelayProfile> moveRelay(
    RelayProfile profile,
    String address, {
    String? access,
  }) async {
    final url = canonicalRelayUrl(address);
    if (profile.url == null) {
      throw StateError('Only notes that sync can move to another server.');
    }
    if (profile.url == url) {
      throw StateError('These notes are already on that server.');
    }
    if (_profiles.any((p) => p.url == url)) {
      throw StateError(
        'This device already has notes on that server. Moving into them is '
        'not possible yet.',
      );
    }
    final key = access == null ? null : normalizeAccessKey(access);
    if (access != null && key == null) {
      throw const FormatException('That is not an access key or device token.');
    }
    await _keepAccess(profile.id, url, key);
    final moved = RelayProfile(
      id: profile.id,
      url: url,
      access: key ?? _builtInAccess(url),
    );
    try {
      await _write([
        for (final p in _profiles)
          if (p.id == profile.id) moved else p,
      ], _selectedId!);
    } on Object {
      // Not moved: the old relay keeps the key it had.
      await _keepAccess(profile.id, profile.url, profile.access);
      rethrow;
    }
    return moved;
  }

  Future<void> _save() => _write(_profiles, _selectedId!);

  /// The build's own key for a profile on its relay, or null.
  String? _builtInAccess(String? url) {
    final builtIn = defaultRelay;
    return builtIn != null && url == builtIn.url ? builtIn.access : null;
  }

  /// Save [key] as the key of profile [id] on [url], or forget it when null.
  /// The build's own key for its own relay is not saved, only remembered by
  /// the build ([defaultRelay]).
  Future<void> _keepAccess(String id, String? url, String? key) async {
    if (key == null || (key == _builtInAccess(url) && url != null)) {
      await _storage.delete(key: _accessKey(id));
    } else {
      await _storage.write(key: _accessKey(id), value: key);
    }
  }

  Future<void> _write(List<RelayProfile> profiles, String selected) async {
    final value = jsonEncode({
      'version': version,
      'selected': selected,
      'profiles': [
        for (final profile in profiles) {'id': profile.id, 'url': profile.url},
      ],
    });
    await _storage.write(key: _key, value: value);
    _profiles = profiles;
    _selectedId = selected;
  }

  static String _newId() {
    final random = Random.secure();
    return base64UrlEncode(
      List<int>.generate(18, (_) => random.nextInt(256)),
    ).replaceAll('=', '');
  }
}

/// What a relay link carries its access key in: `https://relay.example/#access=…`.
/// The fragment, because a browser never sends it to a server, so the link
/// can be pasted into an address bar or a chat without the key landing in
/// anyone's access log.
const _accessFragment = 'access=';

/// A relay link for [url] and [access]: what an operator hands out, and what
/// a person passes on to someone they share a list with.
String relayLinkFor(String url, String access) =>
    '${url.replaceFirst(RegExp(r'/+$'), '')}/#$_accessFragment$access';

/// A relay address or link, read apart: the canonical address, and the access
/// key if the link carried one. Throws [FormatException] for anything that is
/// neither, and for a link whose key is not a key.
({String url, String? access}) parseRelayLink(String input) {
  final raw = input.trim();
  final hash = raw.indexOf('#');
  if (hash < 0) return (url: canonicalRelayUrl(raw), access: null);
  final fragment = raw.substring(hash + 1);
  if (!fragment.startsWith(_accessFragment)) {
    throw FormatException(
      'Enter a server address such as https://sync.example.com.',
    );
  }
  final access = normalizeAccessKey(
    Uri.decodeComponent(fragment.substring(_accessFragment.length)),
  );
  if (access == null) {
    throw FormatException('The access key or token in that link is not valid.');
  }
  return (url: canonicalRelayUrl(raw.substring(0, hash)), access: access);
}

/// [input] as the core reads an access key or a device token — a 32-byte key
/// on its own, or a 16-byte ID and that key around a dot, base64url with no
/// padding — or null if it is neither.
String? normalizeAccessKey(String input) {
  final raw = input.trim().replaceAll('=', '');
  final parts = raw.split('.');
  if (parts.length == 2) {
    return _isBase64Url(parts[0], 16) && _isBase64Url(parts[1], 32)
        ? raw
        : null;
  }
  return _isBase64Url(raw, 32) ? raw : null;
}

/// Whether [input] is a device token (`<id>.<secret>`) rather than a bare
/// shared operator key. Only a device token can be minted from: billing would
/// not recognise a relay's own key.
bool isDeviceToken(String input) =>
    normalizeAccessKey(input)?.contains('.') ?? false;

/// Whether [value] is base64url for exactly [bytes] bytes. The decoder refuses
/// anything that does not spell whole bytes canonically, so no other check is
/// needed.
bool _isBase64Url(String value, int bytes) {
  try {
    final padded = value.padRight((value.length + 3) ~/ 4 * 4, '=');
    return base64Url.decode(padded).length == bytes;
  } on FormatException {
    return false;
  }
}

/// The address a relay's profile is stored and found under.
///
/// Two spellings of one relay give the same address and two relays never do:
/// the scheme and host are lowercased, `ws` and `wss` become `http` and
/// `https`, a default port and trailing slashes are dropped, and the rest of
/// the path is kept. What `Uri` would quietly rewrite — spaces, `%` escapes,
/// `.` and `..` segments — is refused instead, as are credentials, a query and
/// a fragment. The core's `RelayEndpoint::parse` must agree with this exactly,
/// and both are held to `core/tests/fixtures/relay_addresses.json`.
String canonicalRelayUrl(String input) {
  final raw = input.trim();
  final afterScheme = raw.indexOf('://');
  final rawPath = afterScheme < 0
      ? ''
      : raw.substring(afterScheme + 3).replaceFirst(RegExp(r'^[^/]*'), '');
  if (raw.contains(RegExp(r'[\s%]')) ||
      rawPath.split('/').any((segment) => segment == '.' || segment == '..')) {
    throw FormatException(
      'Enter a server address such as https://sync.example.com.',
    );
  }
  final uri = Uri.tryParse(raw);
  if (uri == null ||
      !const {
        'http',
        'https',
        'ws',
        'wss',
      }.contains(uri.scheme.toLowerCase()) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    throw FormatException(
      'Enter a server address such as https://sync.example.com.',
    );
  }
  final scheme = switch (uri.scheme.toLowerCase()) {
    'ws' => 'http',
    'wss' => 'https',
    final value => value,
  };
  final port = uri.hasPort ? uri.port : null;
  if (port != null && (port < 1 || port > 65535)) {
    throw FormatException('The server address has an invalid port.');
  }
  final normalizedPort =
      (scheme == 'http' && port == 80) || (scheme == 'https' && port == 443)
      ? null
      : port;
  final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
  return Uri(
    scheme: scheme,
    host: uri.host.toLowerCase(),
    port: normalizedPort,
    path: path,
  ).toString();
}

/// Where the notes of [profile] went, when the account says they moved to a
/// relay other than the one [profile] is on ([marker] is what the account
/// says, ADR 0040 §5); null when there is nothing to follow.
String? movedAwayTo(String? marker, RelayProfile profile) {
  final here = profile.url;
  if (marker == null || here == null) return null;
  try {
    final there = canonicalRelayUrl(marker);
    return there == here ? null : there;
  } on FormatException {
    return null;
  }
}
