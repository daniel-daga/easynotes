import 'package:flutter/services.dart';

const _channel = MethodChannel('eu.fraisl.easynotes/external_links');

Future<bool> openExternal(Uri link) => _ask('open', {'link': '$link'});

Future<bool> installedFromPlay() => _ask('installedFromPlay');

Future<bool> openPlayListing() => _ask('openPlayListing');

/// Only Android has a host for this channel; everywhere else the answer is no.
Future<bool> _ask(String method, [Map<String, String>? arguments]) async {
  try {
    return await _channel.invokeMethod<bool>(method, arguments) ?? false;
  } on MissingPluginException {
    return false;
  } on PlatformException {
    return false;
  }
}
