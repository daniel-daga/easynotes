import 'package:web/web.dart' as web;

Future<bool> openExternal(Uri link) async {
  // `noopener` makes the browser answer null even when it opened the page, so
  // there is nothing to read back.
  web.window.open('$link', '_blank', 'noopener');
  return true;
}

Future<bool> installedFromPlay() async => false;

Future<bool> openPlayListing() async => false;
