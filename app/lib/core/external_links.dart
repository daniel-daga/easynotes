/// The two places outside the app it can send a person: their mail app or
/// browser, and this app's page in Google Play.
library;

import 'external_links_stub.dart'
    if (dart.library.io) 'external_links_native.dart'
    if (dart.library.js_interop) 'external_links_web.dart'
    as platform;

/// Opens an `https:` or `mailto:` address. Returns false where nothing can,
/// so that a caller can show the address instead.
Future<bool> openExternal(Uri link) => platform.openExternal(link);

/// Whether this copy came from Google Play, and so can be rated there. A copy
/// from F-Droid or an APK is signed differently and has no rating to give.
Future<bool> installedFromPlay() => platform.installedFromPlay();

/// Opens this app's page in Google Play, where a rating is given.
///
/// The page rather than Play's in-app review sheet: that needs a proprietary
/// Google library, which the F-Droid build of the same source cannot carry.
Future<bool> openPlayListing() => platform.openPlayListing();
