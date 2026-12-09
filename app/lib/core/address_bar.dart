/// The address bar, for the one thing the app changes in it.
///
/// The app reads nothing from its query. An install whose browser still has an
/// earlier manifest's share target cached can arrive with shared text there
/// (`shared_text.dart`), so the query is dropped rather than left in the
/// address bar and the history.
library;

import 'package:web/web.dart' as web;

/// Replace the current history entry with the same address minus its query,
/// keeping the fragment an invite link lives in.
void dropQuery() {
  final here = Uri.parse(web.window.location.href);
  if (here.query.isEmpty) return;
  final fragment = here.hasFragment ? '#${here.fragment}' : '';
  web.window.history.replaceState(
    null,
    '',
    '${here.origin}${here.path}$fragment',
  );
}
