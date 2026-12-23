/// The one library the app is using, and moving it to another relay.
///
/// Each relay has a profile of its own — its own store, keys, account and
/// sync state — so moving to another relay is not reconnecting a library: it is
/// closing this profile's library and opening that one's.
/// This is the order that has to happen in, kept out of the widget tree so a
/// test can hold it to it without a device.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'attachment_files.dart' show PickedFile;
import 'note_library.dart';
import 'relay_profiles.dart';
import 'sync_status.dart';

/// Opens [profile]'s library, connected to its relay when [connect] is true.
///
/// [allowEphemeral] is whether a browser that refuses the app a database may
/// have its notes in memory instead. A switch never allows it: an empty tab in
/// place of a profile that has notes elsewhere would look like the notes had
/// gone.
typedef LibraryOpener =
    Future<NoteLibrary> Function(
      RelayProfile profile, {
      bool connect,
      bool allowEphemeral,
    });

/// Thrown when a person backs out of the account step before an account
/// exists. Nothing has been committed at that point: no profile was selected
/// and no note was uploaded. The setup screen catches it to return to the
/// address step without treating the choice as an error.
class SyncSetupCancelled implements Exception {
  const SyncSetupCancelled();

  @override
  String toString() => 'Sync setup was cancelled.';
}

/// Thrown when the notes have already moved to the relay but sync could not
/// start. The move is durable and cannot be repeated, so the setup screen
/// reports it and closes instead of offering the move again.
class SyncNotStartedAfterMove implements Exception {
  const SyncNotStartedAfterMove(this.message);

  final String message;

  @override
  String toString() => message;
}

/// How the relay a move leaves answered when it was last asked (ADR 0040 §1).
enum OldRelayReach {
  /// It answered and takes writes: this device caught up with it.
  writable,

  /// It answered and is read-only until its plan is renewed: this device
  /// caught up with it, and nothing is written there.
  readOnly,

  /// It did not answer. What this device never received from it stays
  /// behind, unless another device brings it.
  unreachable,
}

/// What a move would take and how the relay it leaves answered, for the move
/// to say before it is made (ADR 0040 §7).
@immutable
class RelayMovePlan {
  const RelayMovePlan({required this.reach, required this.preview});

  final OldRelayReach reach;
  final RelayMovePreview preview;
}

/// The steps of a move the move screen runs before the move itself:
/// [RelaySession.planMove] and [RelaySession.fetchAttachmentsForMove].
@immutable
class RelayMoveSteps {
  const RelayMoveSteps({required this.plan, required this.fetchAttachments});

  final Future<RelayMovePlan> Function() plan;
  final Future<RelayMovePreview> Function({
    void Function(RelayMovePreview left)? onProgress,
    bool Function()? stop,
  })
  fetchAttachments;
}

/// Remove the local collections this device has too many of, as far as that
/// loses nothing.
///
/// There is meant to be one. Deleting a server's account used to leave a
/// second, because the server's collection became a local one beside the one
/// already there, and only the first of them could be opened again. An empty
/// one is dropped from the list; one with notes or an account in it never is,
/// so a device where both have some keeps both. One that cannot be opened
/// counts as having some.
///
/// Opens each of them to look, so none may be open already.
Future<void> dropEmptyLocals(RelayProfiles profiles, LibraryOpener open) async {
  final locals = profiles.profiles.where((p) => p.url == null).toList();
  if (locals.length < 2) return;
  final empty = <RelayProfile>[];
  for (final local in locals) {
    try {
      final library = await open(local, connect: false, allowEphemeral: false);
      try {
        if (library.notes.isEmpty && !library.hasAccount) empty.add(local);
      } finally {
        await library.dispose();
      }
    } on Object catch (error) {
      debugPrint('could not look into a local collection: $error');
    }
  }
  if (empty.length == locals.length) {
    final selected = profiles.selected.id;
    final keep = locals.where((p) => p.id == selected).firstOrNull;
    empty.remove(keep ?? locals.first);
  }
  for (final local in empty) {
    try {
      await profiles.remove(local);
    } on Object catch (error) {
      // Still listed, and looked at again on the next launch.
      debugPrint('could not forget an empty local collection: $error');
    }
  }
}

class RelaySession extends ChangeNotifier {
  RelaySession({
    required this.profiles,
    required NoteLibrary library,
    required RelayProfile profile,
    required LibraryOpener open,
  }) : _library = library,
       _profile = profile,
       _open = open;

  final RelayProfiles profiles;
  final LibraryOpener _open;
  NoteLibrary _library;
  RelayProfile _profile;
  Future<void>? _switching;

  /// What the app stops using a library for before it is closed: reminders,
  /// alerts, lifecycle callbacks. Run on the way out of every library this
  /// session replaces, before the library is disposed.
  Future<void> Function(NoteLibrary library)? onRelease;

  /// The other half of [onRelease], run on the library that replaced it.
  void Function(NoteLibrary library)? onInstall;

  NoteLibrary get library => _library;
  RelayProfile get profile => _profile;

  /// How many times this profile's library has been opened again in place,
  /// so that whatever shows it can tell a fresh library from the one before.
  int get generation => _generation;
  int _generation = 0;
  bool get switching => _switching != null;

  /// Close this profile's library and open the one for [address] — a relay
  /// URL, or null for the profile that stays on this device.
  ///
  /// The same relay again, however it is spelled, is no switch at all, and a
  /// second call while one is under way waits for that one rather than
  /// starting another. Asking for a different relay then is refused once that
  /// one finishes, rather than quietly handing back its result. Refused, with
  /// this profile still open and untouched,
  /// if its notes cannot be kept: a tab with no storage, or a store that has
  /// refused a write. Once this profile's library is closed, a failure
  /// reopens it, so a switch either completes or leaves the app where it was.
  ///
  /// [access] is the relay's access key, from a relay link or typed in; it is
  /// kept with the target's profile only if it has none saved. Use [setAccess]
  /// to explicitly replace or forget a saved key.
  ///
  /// [connect] is false only while sync is being set up: the profile is
  /// selected, but nothing is uploaded until the account step that goes with
  /// it has finished (ADR 0031). A switch after setup connects normally.
  Future<void> switchTo(
    String? address, {
    String? access,
    bool connect = true,
  }) {
    final url = address == null ? null : canonicalRelayUrl(address);
    final running = _switching;
    if (running != null) {
      return running.then((_) {
        if (_profile.url != url) {
          throw StateError(
            'Another server is being selected. Wait for that to finish, then '
            'switch again.',
          );
        }
      });
    }
    if (url == _profile.url) {
      if (access != null && url != null && _profile.access == null) {
        return setAccess(access);
      }
      return Future.value();
    }
    final done = _switch(url, access, connect: connect).whenComplete(() {
      _switching = null;
      notifyListeners();
    });
    _switching = done;
    notifyListeners();
    return done;
  }

  Future<void> _switch(
    String? url,
    String? access, {
    required bool connect,
  }) async {
    final target = await profiles.prepare(url, access: access);
    await _select(target, connect: connect);
  }

  /// Select an already-known profile, or put a previous one back after a
  /// setup was abandoned. The order is the same as [switchTo]'s: open the
  /// target before anything is closed, and reopen the old profile if a step
  /// after the close fails.
  Future<void> select(RelayProfile target, {bool connect = true}) {
    final running = _switching;
    if (running != null) return running;
    final done = _select(target, connect: connect).whenComplete(() {
      _switching = null;
      notifyListeners();
    });
    _switching = done;
    notifyListeners();
    return done;
  }

  Future<void> _select(RelayProfile target, {required bool connect}) async {
    final old = _library;
    final previous = _profile;
    if (!old.canJoin) {
      throw StateError(
        'This tab has no storage, so its notes would be lost. Keep it open, '
        'and switch sync servers in a tab that has storage.',
      );
    }
    await old.flush();
    if (old.storageError != null) {
      throw StateError(
        'Some changes here could not be saved. Switching would lose them.',
      );
    }
    // Opened before anything is closed: a store that cannot be opened is
    // found out while the old one is still there to go back to.
    final next = await _open(target, connect: false, allowEphemeral: false);
    var closed = false;
    try {
      await onRelease?.call(old);
      // From here the old library may be half shut, so a failure reopens it
      // rather than carrying on with it.
      closed = true;
      await old.dispose();
      // Dispose writes out whatever was still queued. A refusal then means
      // an edit made during the switch was lost, and this profile is where
      // the person has to see that, not the next one.
      if (old.storageError != null) {
        throw StateError(
          'Some changes here could not be saved. Switching would lose them.',
        );
      }
      await profiles.activate(target);
      if (target.url != null && connect) {
        await next.connect(target.url!, access: target.access);
      }
    } on Object catch (error, stack) {
      await next.dispose();
      if (closed) {
        await _restore(previous);
      } else {
        // Still open: give it back what was released from it.
        onInstall?.call(old);
      }
      Error.throwWithStackTrace(error, stack);
    }
    _library = next;
    _profile = target;
    onInstall?.call(next);
  }

  /// Connect the profile in use after its account step has finished. This is
  /// the only place a newly set-up profile starts uploading; the account
  /// already exists by then.
  Future<void> connectCurrent() async {
    final url = _profile.url;
    if (url == null) return;
    await _library.connect(url, access: _profile.access);
  }

  /// Set up sync for [address] as one decision: server, then account, then
  /// connection (ADR 0031).
  ///
  /// [moveNotes] is the first server's "take my notes along" answer. When it
  /// is false and the collection already has notes of its own, the new server
  /// gets a fresh empty profile rather than a copy; the old one stays where
  /// it is. [setUpAccount] shows the account screens for [library] and returns
  /// whether an account now exists. Returning false before one does leaves
  /// everything as it was and throws [SyncSetupCancelled].
  Future<void> connectNewServer(
    String address, {
    String? access,
    required bool moveNotes,
    required Future<bool> Function(NoteLibrary library, RelayProfile profile)
    setUpAccount,
  }) async {
    final url = canonicalRelayUrl(address);
    final saved = profiles.profiles.where((p) => p.url == url).firstOrNull;
    if (saved != null) {
      await switchTo(url, access: access, connect: false);
      if (!_library.hasAccount) {
        final ready = await setUpAccount(_library, _profile);
        if (!ready && !_library.hasAccount) throw const SyncSetupCancelled();
      }
      await connectCurrent();
      return;
    }

    // Reuse the local collection when its notes are coming along, and also
    // when it is empty: a fresh profile for it would only leave an unused
    // "On this device" entry behind.
    final useCurrent =
        moveNotes ||
        (_profile.url == null &&
            _library.notes.isEmpty &&
            !_library.hasAccount);
    if (useCurrent) {
      if (_profile.url != null) {
        throw StateError('Only a local collection can move to a sync server.');
      }
      if (!_library.hasAccount) {
        // The collection has not moved yet, but this is the server it is
        // about to: the account screens should name it, not "no server".
        final about = RelayProfile(id: _profile.id, url: url, access: access);
        final ready = await setUpAccount(_library, about);
        if (!ready && !_library.hasAccount) throw const SyncSetupCancelled();
      }
      await moveLocalToRelay(url, access: access);
      return;
    }

    final previous = _profile;
    await switchTo(url, access: access, connect: false);
    final target = _profile;
    try {
      if (!_library.hasAccount) {
        final ready = await setUpAccount(_library, _profile);
        if (!ready && !_library.hasAccount) throw const SyncSetupCancelled();
      }
    } on Object {
      // Nothing was uploaded: the target is empty and was never connected.
      // Put the previous collection back and forget the cancelled profile.
      await select(previous, connect: previous.url != null);
      await profiles.remove(target);
      rethrow;
    }
    await connectCurrent();
  }

  /// End this profile's server relationship after its account was deleted:
  /// the same collection stays, as the local one, and the address is
  /// forgotten (ADR 0031). A profile with a URL and no account must not be
  /// left behind. A device keeps one local collection where it can: if it had
  /// one already, whichever of the two is empty goes ([dropEmptyLocals]), and
  /// the one that is left opens.
  Future<void> reopenAsLocal() async {
    if (_profile.url != null) {
      _profile = await profiles.clearRelay(_profile);
    }
    await _reopen(tidy: true);
  }

  /// Move this device's local collection to an unused relay. No data or key
  /// is copied or deleted: the profile keeps its ID, so native and browser
  /// storage, attachments and any account all stay together. Persist the
  /// selection before connecting, so a restart cannot treat uploaded notes
  /// as a local-only collection. A failed connection leaves this relay
  /// selected and the collection available offline, ready to retry.
  Future<void> moveLocalToRelay(
    String address, {
    String? access,
    bool connect = true,
  }) {
    final running = _switching;
    if (running != null) return running;
    final done = _moveLocalToRelay(address, access, connect: connect)
        .whenComplete(() {
          _switching = null;
          notifyListeners();
        });
    _switching = done;
    notifyListeners();
    return done;
  }

  Future<void> _moveLocalToRelay(
    String address,
    String? access, {
    required bool connect,
  }) async {
    if (_profile.url != null ||
        profiles.profiles.any((p) => p.url == canonicalRelayUrl(address))) {
      throw StateError(
        'Only a local collection can move to a new sync server.',
      );
    }
    if (!_library.canJoin) {
      throw StateError(
        'This tab has no storage. Keep it open and save its notes first.',
      );
    }
    await _library.flush();
    if (_library.storageError != null) {
      throw StateError(
        'Some changes could not be saved. Your notes have not moved.',
      );
    }
    _profile = await profiles.moveLocalToRelay(address, access: access);
    // Tell the app about the durable move even if starting sync throws.
    notifyListeners();
    if (!connect) return;
    try {
      await _library.connect(_profile.url!, access: _profile.access);
    } on Object catch (error) {
      throw SyncNotStartedAfterMove(
        'Your collection has moved to ${_profile.url} and is '
        'available offline. Sync could not start: $error',
      );
    }
  }

  /// Move this profile to another relay (ADR 0040): the same notes,
  /// account, keys and attachments, on [address] from now on.
  ///
  /// Works when the old relay is gone, which is the case this is for: nothing
  /// here needs it. With [catchUpFirst], it is asked for whatever this device
  /// has not received yet before anything changes, and a failure then leaves
  /// everything as it was.
  ///
  /// The order makes an interruption at any point safe. The library is made
  /// ready ([NoteLibrary.prepareRelayMove]) before the profile's address
  /// changes, so a crash before that change leaves a profile on the old relay
  /// with everything queued to be sent again, which that relay already has,
  /// and moving again finishes the job. The address change is one settings
  /// write; after it, the next launch connects to [address] and sends
  /// everything. A failure to connect after it is reported as
  /// [SyncNotStartedAfterMove]: the notes have moved and are here offline.
  Future<RelayMoveReport> moveToRelay(
    String address, {
    String? access,
    bool catchUpFirst = false,
  }) {
    final running = _switching;
    if (running != null) {
      return running.then(
        (_) => throw StateError(
          'Another server is being selected. Wait for that to finish, then '
          'move again.',
        ),
      );
    }
    final done = _moveToRelay(address, access, catchUpFirst: catchUpFirst)
        .whenComplete(() {
          _switching = null;
          notifyListeners();
        });
    _switching = done;
    notifyListeners();
    return done;
  }

  Future<RelayMoveReport> _moveToRelay(
    String address,
    String? access, {
    required bool catchUpFirst,
  }) async {
    final url = canonicalRelayUrl(address);
    if (_profile.url == null) {
      throw StateError(
        'These notes do not sync yet. Set up sync to give them a server.',
      );
    }
    if (url == _profile.url) {
      throw StateError('These notes are already on that server.');
    }
    if (!_library.hasAccount) {
      throw StateError(
        'Only notes with an account can move to another server.',
      );
    }
    // A collection this device already has there is moved into, if it is the
    // same account's (ADR 0040 §9). Asked before anything changes.
    final into = profiles.profiles.where((p) => p.url == url).firstOrNull;
    if (into != null) await _checkSameAccount(into);
    if (!_library.canJoin) {
      throw StateError(
        'This tab has no storage. Keep it open and save its notes first.',
      );
    }
    await _library.flush();
    if (_library.storageError != null) {
      throw StateError(
        'Some changes could not be saved. Your notes have not moved.',
      );
    }
    if (catchUpFirst) await _library.syncNow();
    // Tell the devices still on the old relay where the notes are going,
    // while this one can still reach it (ADR 0040 §5). Best effort: a relay
    // that is gone or slow is the case the move exists for.
    if (_library.syncStatus.state == SyncState.synced) {
      try {
        await _library.markRelayMoved(url);
      } on Object catch (error) {
        debugPrint('could not tell the old relay about the move: $error');
      }
    }
    final report = await _library.prepareRelayMove();
    if (into != null) return _bringInto(into, report);
    _profile = await profiles.moveRelay(_profile, url, access: access);
    // Tell the app about the durable move even if starting sync throws.
    notifyListeners();
    try {
      await _library.connect(url, access: _profile.access);
    } on Object catch (error) {
      throw SyncNotStartedAfterMove(
        'Your notes have moved to $url and are available offline. Sync could '
        'not start: $error',
      );
    }
    return report;
  }

  /// Ask the relay these notes are on whether it answers, catching up with it
  /// if it does, then count what a move would take (ADR 0040 §1, §7).
  /// Nothing changes; a relay that does not answer within [patience] is
  /// reported as [OldRelayReach.unreachable].
  Future<RelayMovePlan> planMove({
    Duration patience = const Duration(seconds: 10),
  }) async {
    try {
      await _library.syncNow().timeout(patience);
    } on Object catch (error) {
      // Slow, offline or gone: the status below says which, and a move does
      // not need the old relay.
      debugPrint('the old relay did not answer before a move: $error');
    }
    final status = _library.syncStatus;
    final OldRelayReach reach;
    if (status.lastError?.contains('read-only') ?? false) {
      reach = OldRelayReach.readOnly;
    } else if (status.state == SyncState.synced) {
      reach = OldRelayReach.writable;
    } else {
      reach = OldRelayReach.unreachable;
    }
    return RelayMovePlan(reach: reach, preview: await _library.movePreview());
  }

  /// Fetch every attachment the notes name and this device does not hold
  /// from the relay these notes are still on, so that a move takes them
  /// along (ADR 0040 §1). [onProgress] hears what is still missing after
  /// each look; it stops when nothing is, when [stop] says so, or when
  /// nothing has arrived for [stall]. Returns what is still missing then.
  Future<RelayMovePreview> fetchAttachmentsForMove({
    void Function(RelayMovePreview left)? onProgress,
    bool Function()? stop,
    Duration stall = const Duration(minutes: 2),
    Duration poll = const Duration(seconds: 1),
  }) async {
    await _library.fetchMissingAttachments();
    var left = await _library.movePreview();
    onProgress?.call(left);
    final quiet = Stopwatch()..start();
    while (left.missingAttachments > 0 &&
        !(stop?.call() ?? false) &&
        quiet.elapsed < stall) {
      await Future<void>.delayed(poll);
      final next = await _library.movePreview();
      if (next.missingAttachments < left.missingAttachments ||
          next.missingBytes < left.missingBytes) {
        quiet.reset();
      }
      left = next;
      onProgress?.call(left);
    }
    return left;
  }

  /// Delete the copy of these notes on [url], the server they moved away
  /// from, with [access] as its key (ADR 0040 §6). Waits up to [patience]
  /// for this server to have everything first, and deletes nothing if it
  /// still does not.
  Future<OldRelayReport> clearOldRelay(
    String url, {
    String? access,
    Duration patience = const Duration(seconds: 30),
  }) async {
    if (canonicalRelayUrl(url) == _profile.url) {
      throw StateError('These notes are still on that server.');
    }
    final waited = Stopwatch()..start();
    try {
      await _library.syncNow();
    } on Object {
      // Slow or offline: the library's own answer below says which.
    }
    while (true) {
      final report = await _library.clearOldRelay(url, access: access);
      if (report.waiting == 0) return report;
      if (waited.elapsed >= patience) {
        throw StateError(
          'The new server does not have all your notes yet '
          '(${report.waiting} still to go). Nothing was deleted; wait until '
          'sync is up to date and try again.',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  /// Restore a backup file of this account into the collection in use, and
  /// connect again so that what it brought goes to the server (ADR 0041 §3).
  /// The library stops syncing for the restore; it is connected again whether
  /// the restore worked or not, and a failure is thrown after that.
  Future<BackupRestored> restoreBackup(PickedFile file) async {
    if (!_library.hasAccount) {
      throw StateError(
        'A backup is restored into its account. Set up sync with your '
        'twelve words first.',
      );
    }
    try {
      return await switch (file) {
        PickedFile(:final path?) => _library.restoreBackupFile(path),
        PickedFile(:final bytes?) => _library.restoreBackup(bytes),
        _ => throw StateError('The backup file could not be read.'),
      };
    } finally {
      try {
        await connectCurrent();
      } on Object catch (error) {
        debugPrint('reconnecting after a restore failed: $error');
      }
    }
  }

  /// How long [moveToRelay] waits for the relay to take everything when it
  /// moves into a collection already there, before it gives up and leaves
  /// the notes where they were.
  Duration bringIntoPatience = const Duration(minutes: 5);

  /// Refuse to move into [into] unless it is this account's too. Two
  /// accounts are never merged (ADR 0040 §9).
  Future<void> _checkSameAccount(RelayProfile into) async {
    final here = _library.accountId;
    final other = await _open(into, connect: false, allowEphemeral: false);
    final String? there;
    try {
      there = other.accountId;
    } finally {
      await other.dispose();
    }
    if (here == null || there != here) {
      throw StateError(
        'This device already has notes of another account on that server. '
        'Two accounts cannot be put together: choose another server, or '
        'switch to that one.',
      );
    }
  }

  /// Give the relay of [into], a collection of the same account, everything
  /// this one holds, then open [into] (ADR 0040 §9). This collection uploads
  /// as the device it is, and [into] receives it from the relay like any
  /// other device's notes. Until everything is there nothing is switched: a
  /// failure puts this collection back on its own server, as it was.
  Future<RelayMoveReport> _bringInto(
    RelayProfile into,
    RelayMoveReport report,
  ) async {
    final from = _profile;
    try {
      await _library.connect(into.url!, access: into.access);
      final deadline = DateTime.now().add(bringIntoPatience);
      while (true) {
        try {
          await _library.syncNow();
        } on Object {
          // Slow is not a failure yet; what is left says whether it is.
        }
        final left = await _library.leftToUpload();
        if (left == 0) break;
        if (DateTime.now().isAfter(deadline)) {
          throw StateError(
            '$left still to send, after ${bringIntoPatience.inMinutes} '
            'minutes',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    } on Object catch (error) {
      // Back on its own server, which receives again what it already has.
      try {
        await _library.prepareRelayMove();
        await _library.connect(from.url!, access: from.access);
      } on Object catch (back) {
        debugPrint('could not reconnect after a failed move: $back');
      }
      throw StateError(
        'Not everything reached ${into.url} ($error). Your notes are still '
        'here, on ${from.url}; try again.',
      );
    }
    // This collection stays under its own server until the person removes
    // it. Its cursors now count the other relay's sequence; rewound, a later
    // visit to its own server starts over there rather than skipping what
    // that relay has.
    await _library.prepareRelayMove();
    await _select(into, connect: true);
    notifyListeners();
    return report.asMerged();
  }

  /// Remove [profile], a collection this device no longer needs, and
  /// everything it holds here: after a move into another collection of the
  /// same account (ADR 0040 §9). Nothing on any server changes. Never the
  /// profile in use.
  Future<void> removeCollection(RelayProfile profile) async {
    if (profile.id == _profile.id) {
      throw StateError('These are the notes in use.');
    }
    final library = await _open(profile, connect: false, allowEphemeral: false);
    try {
      await library.wipeLocal();
    } finally {
      await library.dispose();
    }
    await profiles.remove(profile);
    notifyListeners();
  }

  /// Keep [access] as this relay's access key, or forget it when null, and
  /// reconnect with it: how a person enters the key a relay asked for, or the
  /// new one after its operator changed it. The same relay and the same
  /// notes; nothing is closed.
  Future<void> setAccess(String? access) async {
    final url = _profile.url;
    if (url == null) {
      throw StateError(
        'Notes on this device have no sync server to give a key to.',
      );
    }
    _profile = await profiles.setAccess(_profile, access);
    await _library.connect(url, access: _profile.access);
    notifyListeners();
  }

  /// Close this profile's library and open it again, as after deleting the
  /// account: the storage is empty, and opening it makes a new device.
  Future<void> reopen() => _reopen();

  Future<void> _reopen({bool tidy = false}) async {
    final old = _library;
    await onRelease?.call(old);
    await old.dispose();
    if (tidy) {
      await dropEmptyLocals(profiles, _open);
      _profile = profiles.selected;
    }
    final next = await _open(_profile);
    _library = next;
    _generation++;
    onInstall?.call(next);
    notifyListeners();
  }

  /// Put [previous] back after a switch failed part-way. Its library has been
  /// closed by then, so it is opened again, with its relay.
  Future<void> _restore(RelayProfile previous) async {
    try {
      await profiles.activate(previous);
    } on Object catch (error) {
      // The selection on disk may still name the target, and the next launch
      // opens that. Its store was opened and is intact, so nothing is lost;
      // this session carries on with the profile it had.
      debugPrint('could not restore the relay selection: $error');
    }
    final restored = await _open(previous);
    _library = restored;
    _profile = previous;
    // The same profile, but not the same library: a list that was not taken
    // away in between would go on listening to the closed one.
    _generation++;
    onInstall?.call(restored);
  }
}
