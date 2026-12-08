/// A sync server this build offers ready to use, for a preconfigured build.
///
/// An operator who hands their own build to a known group can bake in the
/// relay's address and an access key, so the first run offers sync on that
/// relay without anyone typing or pasting an address or a key. A build without
/// both defines has no default and behaves exactly as a self-hosted build
/// always has. See docs/relay.md for what baking a key in means: it can be
/// read out of the build, and every install shares it.
library;

import 'relay_profiles.dart';

const _relayDefine = String.fromEnvironment('EASYNOTES_DEFAULT_RELAY');
const _accessDefine = String.fromEnvironment('EASYNOTES_DEFAULT_ACCESS_KEY');

/// The relay and key this build was given, or null when it has none — or
/// when what it was given is not a relay this build should use.
final DefaultRelay? buildDefaultRelay = DefaultRelay.parse(
  relay: _relayDefine,
  access: _accessDefine,
);

/// A preconfigured relay: its canonical address and its access key.
class DefaultRelay {
  const DefaultRelay._(this.url, this.access);

  /// The canonical address, as profiles store it.
  final String url;

  /// The relay's access key, or null for a relay anyone may use. Never
  /// shown, logged or put in a link.
  final String? access;

  /// The default [relay] and [access] describe, or null when there is none.
  ///
  /// Both empty is the ordinary build. Anything this build cannot use safely
  /// is treated the same way rather than failing a launch over a build
  /// setting: an address that is not https (plain http only on this machine,
  /// for development), a link with a fragment, a key the relay link parser
  /// would refuse, a key without an address, or a device token — which
  /// belongs to one device and cannot be shared by every install.
  static DefaultRelay? parse({required String relay, required String access}) {
    final rawRelay = relay.trim();
    final rawAccess = access.trim();
    if (rawRelay.isEmpty) return null;
    final String url;
    try {
      url = canonicalRelayUrl(rawRelay);
    } on FormatException {
      return null;
    }
    if (!_isTlsOrLoopback(url)) return null;
    if (rawAccess.isEmpty) return DefaultRelay._(url, null);
    final key = normalizeAccessKey(rawAccess);
    if (key == null || isDeviceToken(key)) return null;
    return DefaultRelay._(url, key);
  }

  /// The host, which is what a person recognises.
  String get host => Uri.parse(url).host;

  /// Whether [profile] is on this relay with this relay's own key.
  bool isProfile(RelayProfile profile) =>
      profile.url == url && profile.access == access;

  /// The key [profile] may hand on in a server link, an invite or a QR code.
  ///
  /// The built-in key is never handed on: every install of this build already
  /// has it, and anyone else should not get it from a link. Any other key is
  /// the profile's own, as before.
  String? shareableAccess(RelayProfile profile) =>
      isProfile(profile) ? null : profile.access;

  /// The key to use for [address] when a link brought none: the built-in one
  /// for this relay, so an invite stripped of it still opens.
  String? accessFor(String address, String? linkAccess) {
    if (linkAccess != null) return linkAccess;
    try {
      return canonicalRelayUrl(address) == url ? access : null;
    } on FormatException {
      return null;
    }
  }

  // The key stays out of any string that could end up in a log.
  @override
  String toString() => 'DefaultRelay($url)';
}

/// Whether [url] is https, or plain http on this machine only.
bool _isTlsOrLoopback(String url) {
  final uri = Uri.parse(url);
  if (uri.scheme == 'https') return true;
  return uri.scheme == 'http' &&
      (uri.host == '127.0.0.1' || uri.host == 'localhost' || uri.host == '::1');
}
