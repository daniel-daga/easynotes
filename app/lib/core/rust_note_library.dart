/// [NoteLibrary] backed by the real Rust core through flutter_rust_bridge.
///
/// This and [RustNoteCore] are the whole of the bridge's surface in the app.
/// Nothing above them imports anything generated, so regenerating the bindings
/// cannot ripple into the UI.
library;

import 'dart:async';
import 'dart:typed_data';

import '../src/rust/api/notes.dart' as rust;
import 'attachments.dart';
import 'browser_store.dart';
import 'note_colour_map.dart';
import 'note_core.dart';
import 'note_library.dart';
import 'page_visibility_stub.dart'
    if (dart.library.js_interop) 'page_visibility.dart'
    as page;
import 'rust_note_core.dart';
import 'sync_status.dart';

/// Process-local observations from the sync coordinator. These stay on device.
class SyncDiagnostics {
  const SyncDiagnostics({
    required this.typingBatches,
    required this.connectionAttempts,
    required this.pauseResumeEvents,
    required this.acknowledgementLatency,
  });

  final int typingBatches;
  final int connectionAttempts;
  final int pauseResumeEvents;
  final Duration? acknowledgementLatency;
}

class RustNoteLibrary implements NoteLibrary, AccountTransfers {
  RustNoteLibrary._(this._library, {required this.canJoin, BrowserStore? db})
    : _db = db {
    // One Rust watcher per stream, fanned out to however many widgets want it —
    // for the reason [RustNoteCore] gives: a Rust watcher parks on a channel, so
    // cancelling its subscription has to wait for the Rust side to wake, and a
    // widget disposing would hang. [dispose] is the one place that talks to Rust
    // about stopping.
    _upstream = _library.watchNotes().listen((notes) {
      final converted = notes.map(_toSummary).toList();
      _lastNotes = converted;
      _notes.add(converted);
    }, onError: _notes.addError);
    _syncUpstream = _library.watchSync().listen((status) {
      final converted = RustNoteCore.toStatus(status);
      if (converted.state == SyncState.connecting &&
          _lastObservedSyncState != SyncState.connecting) {
        _connectionAttempts++;
      }
      _lastObservedSyncState = converted.state;
      _typingBatches = status.typingBatches.toInt();
      final published = _withPause(converted);
      // Caught up with nothing of our own left to send: the moment a footer
      // saying "last synced" can point at. `paused` never reaches this branch,
      // because a suspended device is offline.
      if (published.state == SyncState.synced && published.pending == 0) {
        _lastSyncedAt = DateTime.now();
        _lastSynced.add(_lastSyncedAt);
      }
      _sync.add(published);
    }, onError: _sync.addError);
    _transfersUpstream = _library.watchTransfers().listen((transfers) {
      _lastTransfers = [for (final t in transfers) _toTransfer(t)];
      _transfers.add(_lastTransfers);
    }, onError: _transfers.addError);
    if (_db != null) {
      _storageWatch = _library.watchStorage().listen(
        (_) => _writeOut(),
        // A watcher that dies stops the drain, not the edits: the queue is
        // still emptied when the page is hidden or the library is closed.
        onError: (Object _) {},
      );
      // And once more the moment the tab goes away: a tick that arrives just
      // after it is a write left in memory.
      _stopWatchingPage = page.whenPageHidden(_writeOut);
    }
  }

  /// Open the notes stored under [directory], unlocked by [masterKey].
  ///
  /// The key comes from [MasterKeyStore], which is to say from the OS keychain.
  /// It is a parameter rather than something this reads for itself so that a
  /// test can open a library without a keychain to put a key in — and because
  /// the one place that decides where the key lives should be easy to find.
  static Future<RustNoteLibrary> open(
    String directory,
    Uint8List masterKey,
  ) async {
    await RustNoteCore.ensureInitialized();
    return RustNoteLibrary._(
      rust.Library.open(dir: directory, masterKey: masterKey),
      canJoin: true,
    )._loaded();
  }

  /// Open the notes [db] is holding, unlocked by [masterKey].
  ///
  /// What a browser gets. The rows are read here and handed to the core in one
  /// go, because that read is the one thing about a browser's storage that has
  /// to be waited for and this is where the app is already waiting. From then
  /// on the core answers from memory and leaves its writes in a queue that
  /// [_writeOut] empties — see `browser_store.dart` for why they come back
  /// through Dart rather than being written by Rust.
  ///
  /// [db] is a parameter for the same reason [masterKey] is: so a test can
  /// drive the whole of this over a map, on a machine with no browser on it.
  static Future<RustNoteLibrary> openInBrowser(
    BrowserStore db,
    Uint8List masterKey,
  ) async {
    await RustNoteCore.ensureInitialized();
    final library = RustNoteLibrary._(
      rust.Library.openInBrowser(
        notes: await db.rows(rust.StorageArea.notes),
        keys: await db.rows(rust.StorageArea.keys),
        masterKey: masterKey,
        mediaDatabase: db.mediaDatabase,
      ),
      canJoin: true,
      db: db,
    );
    // Opening a device for the first time writes its identity, and nothing has
    // asked for those bytes to be kept yet.
    try {
      await library._loaded();
      await library.flush();
      return library;
    } on Object {
      // Stop watchers and queued writes before releasing database ownership.
      await library.dispose();
      rethrow;
    }
  }

  /// Open notes that live only in memory and are gone when the tab closes.
  ///
  /// What the widget tests use, and what a browser falls back to when it will
  /// not give the app a database — some private-browsing modes will not, and it
  /// can be switched off outright. Everything above the store is the same Rust
  /// the native build runs.
  ///
  /// [storageError] is why there is no store. The tab is not keeping anything,
  /// and the "Not saved" banner has to say so from the first edit rather than
  /// let a reload be the thing that tells someone.
  ///
  /// [canJoin] is false here and nowhere else: a tab like this can reach a
  /// relay perfectly well, but a list joined into it would be gone on the next
  /// reload, and a share that evaporates is worse than a button that is not
  /// there.
  static Future<RustNoteLibrary> openEphemeral({String? storageError}) async {
    await RustNoteCore.ensureInitialized();
    final library = RustNoteLibrary._(
      rust.Library.openEphemeral(),
      canJoin: false,
    ).._storageError = storageError;
    return library._loaded();
  }

  /// Read in every note the core has not read yet, so that [notes] has the
  /// whole list from the first frame. On a Web Worker in a browser, for the
  /// reason [openNote] is asynchronous; [notes] after this only reads.
  Future<RustNoteLibrary> _loaded() async {
    final notes = await _library.notes();
    _lastNotes = notes.map(_toSummary).toList();
    return this;
  }

  final rust.Library _library;

  /// Where this browser keeps the notes, or null on a device with a disk and in
  /// a tab whose notes are only in memory.
  final BrowserStore? _db;

  /// Told by the core when a write is queued. The queue is still emptied when
  /// the page is hidden or the library closes, not only on a tick.
  StreamSubscription<int>? _storageWatch;

  /// Stops the `visibilitychange` listener, and does nothing off the web.
  void Function()? _stopWatchingPage;

  /// The write in progress, so that two ticks cannot apply batches out of order.
  Future<void> _writing = Future.value();
  String? _storageError;
  final _storage = StreamController<String?>.broadcast();
  final _notes = StreamController<List<NoteSummary>>.broadcast();
  late final StreamSubscription<List<rust.NoteSummaryView>> _upstream;
  List<NoteSummary> _lastNotes = const [];
  final _sync = StreamController<SyncStatus>.broadcast();
  late final StreamSubscription<rust.SyncStatus> _syncUpstream;

  /// When this session last reached a fully synced state. See
  /// [NoteLibrary.lastSyncedAt].
  DateTime? _lastSyncedAt;
  final _lastSynced = StreamController<DateTime?>.broadcast();
  final _transfers = StreamController<List<AttachmentTransfer>>.broadcast();
  late final StreamSubscription<List<rust.TransferView>> _transfersUpstream;
  List<AttachmentTransfer> _lastTransfers = const [];

  @override
  final bool canJoin;

  /// Read through to Rust. A cached copy would be stale for a caller that
  /// mutates and then reads, which is a contract several tests and screens rely
  /// on; the screens cache their opening list once instead.
  @override
  List<NoteSummary> get notes => _library.listed().map(_toSummary).toList();

  @override
  Stream<List<NoteSummary>> watchNotes() async* {
    yield _lastNotes;
    yield* _notes.stream;
  }

  @override
  List<Reminder> get reminders => [
    for (final reminder in _library.reminders()) _toReminder(reminder),
  ];

  @override
  Stream<List<Reminder>> watchReminders() => watchReminderChanges(this);

  @override
  Future<String> createReminder({
    required String noteId,
    required DateTime fireAt,
    required ReminderRepeat repeat,
    required String timezone,
  }) => _library.createReminder(
    note: noteId,
    fireAt: fireAt.millisecondsSinceEpoch.toString(),
    repeat: _toRustRepeat(repeat),
    timezone: timezone,
  );

  @override
  Future<void> setReminder(Reminder reminder) => _library.setReminder(
    reminder: reminder.id,
    note: reminder.noteId,
    fireAt: reminder.fireAt.millisecondsSinceEpoch.toString(),
    repeat: _toRustRepeat(reminder.repeat),
    timezone: reminder.timezone,
  );

  @override
  Future<void> forgetReminder(String reminderId) =>
      _library.forgetReminder(reminder: reminderId);

  @override
  Future<String> createNote({NoteKind kind = NoteKind.checklist}) =>
      _library.createNote(kind: RustNoteCore.toRustKind(kind));

  @override
  Future<void> beginBatch() => _library.beginBatch();

  @override
  Future<void> endBatch() => _library.endBatch();

  // -- invites --------------------------------------------------------------

  @override
  People people(String noteId) {
    final view = _library.people(id: noteId);
    return People(
      shared: view.shared,
      canManage: view.canManage,
      people: [
        for (final p in view.people)
          Person(
            member: p.member,
            invite: p.invite,
            name: p.name,
            owner: p.owner,
            me: p.me,
            removing: p.removing,
          ),
      ],
      adding: view.adding,
    );
  }

  static Invite _toInvite(rust.InviteView invite) => Invite(
    id: invite.id,
    noteId: invite.note,
    link: invite.link,
    expiresIn: Duration(seconds: invite.expiresInSecs),
  );

  @override
  Future<Invite> createInvite(String noteId) async =>
      _toInvite(await _library.createInvite(note: noteId));

  @override
  List<Invite> invitesFor(String noteId) =>
      _library.invites(note: noteId).map(_toInvite).toList();

  @override
  List<Invite> get allInvites => _library.allInvites().map(_toInvite).toList();

  /// Checks of invites, by invite ID. The collaborators screen and the
  /// owner's background watcher both poll, and the check that lets someone in
  /// also forgets the invite. So one caller can finish a join the other is
  /// still asking about: two checks at once would answer the relay twice, and a
  /// check after the join would find no invite to report it from. A check
  /// that starts while another is out gets that one's result.
  final _checks = <String, Future<InviteStatus>>{};

  /// Joins already reported, for whoever asks again after the core forgot the
  /// invite. Bounded: a device joins a handful of notes in a tab's life, and
  /// keeping every one of them for ever is a leak.
  ///
  /// shortcut: the oldest answer is forgotten after [maxRememberedJoins],
  /// raise it if a caller can still ask about an older join.
  static const maxRememberedJoins = 8;
  final _joined = <String, InviteStatus>{};

  @override
  Future<InviteStatus> checkInvite(String inviteId) {
    final joined = _joined[inviteId];
    if (joined != null) return Future.value(joined);
    final known = _checks[inviteId];
    if (known != null) return known;
    final check = _checks[inviteId] = _checkInvite(inviteId);
    check.then(
      (status) {
        _checks.remove(inviteId);
        if (status.joined == null) return;
        _joined[inviteId] = status;
        while (_joined.length > maxRememberedJoins) {
          _joined.remove(_joined.keys.first);
        }
      },
      onError: (Object _) {
        _checks.remove(inviteId);
      },
    );
    return check;
  }

  Future<InviteStatus> _checkInvite(String inviteId) async {
    final status = await _library.checkInvite(invite: inviteId);
    return InviteStatus(
      open: status.open,
      expiresIn: Duration(seconds: status.expiresInSecs),
      lettingIn: status.lettingIn,
      joined: status.joined,
    );
  }

  @override
  Future<void> withdrawInvite(String inviteId) =>
      _library.withdrawInvite(invite: inviteId);

  @override
  Future<void> removePerson(String noteId, Person person) => _library
      .removePerson(id: noteId, member: person.member, invite: person.invite);

  @override
  Future<void> stopSharing(String noteId) => _library.stopSharing(id: noteId);

  @override
  List<Removal> takeRemovals() => [
    for (final r in _library.takeRemovals())
      Removal(noteId: r.note, title: r.title),
  ];

  static PendingJoin _toJoin(rust.PendingJoinView join) =>
      PendingJoin(inviteId: join.invite, name: join.name, noteId: join.note);

  @override
  Future<PendingJoin> requestJoin(String link) async =>
      _toJoin(await _library.requestJoin(link: link));

  @override
  List<PendingJoin> get pendingJoins =>
      _library.pendingJoins().map(_toJoin).toList();

  @override
  Future<JoinCheck> checkJoin(String inviteId) async {
    final check = await _library.checkJoin(invite: inviteId);
    return JoinCheck(
      switch (check.state) {
        rust.JoinStateView.waiting => JoinState.waiting,
        rust.JoinStateView.opening => JoinState.opening,
        rust.JoinStateView.joined => JoinState.joined,
        rust.JoinStateView.declined => JoinState.declined,
        rust.JoinStateView.gone => JoinState.gone,
      },
      noteId: check.note,
      message: check.message,
    );
  }

  @override
  Future<void> cancelJoin(String inviteId) =>
      _library.cancelJoin(invite: inviteId);

  @override
  Future<List<SearchHit>> search(String query) async {
    final hits = await _library.search(query: query);
    return [
      for (final hit in hits)
        SearchHit(note: _toSummary(hit.note), matched: hit.matched),
    ];
  }

  @override
  Future<NoteCore> openNote(String noteId) async =>
      RustNoteCore(await _library.note(id: noteId));

  @override
  Future<void> setColour(String noteId, NoteColour? colour) =>
      _library.setColour(id: noteId, colour: colourToRust(colour));

  @override
  Future<void> setPinned(String noteId, bool pinned) =>
      _library.setPinned(id: noteId, pinned: pinned);

  @override
  Future<void> moveNoteTo(String noteId, String targetId) =>
      _library.moveNoteTo(id: noteId, target: targetId);

  /// Read straight through to Rust, like [notes]: the account document is the
  /// only copy of this.
  @override
  List<Tag> get tags => [
    for (final tag in _library.tags())
      Tag(id: tag.id, name: tag.name, notes: tag.notes),
  ];

  @override
  Future<String?> addTag(String noteId, String name) =>
      _library.addTag(id: noteId, tag: name);

  @override
  Future<String> makeTag(String name) => _library.makeTag(name: name);

  @override
  Future<void> removeTag(String noteId, String labelId) =>
      _library.removeTag(id: noteId, label: labelId);

  @override
  Future<String?> renameTag(String labelId, String name) =>
      _library.renameTag(label: labelId, name: name);

  @override
  Future<void> forgetTag(String labelId) => _library.forgetTag(label: labelId);

  @override
  Future<void> setArchived(String noteId, bool archived) =>
      _library.setArchived(id: noteId, archived: archived);

  @override
  Future<void> setTrashed(String noteId, bool trashed) =>
      _library.setTrashed(id: noteId, trashed: trashed);

  @override
  Future<void> forgetNote(String noteId) async {
    await _library.forgetNote(id: noteId);
    await flush();
    // A tab with no store has no write to lose: this is memory, and the deletion
    // is as good as its notes. Only a store that refused one is worth throwing.
    if (_db != null && _storageError != null) throw StateError(_storageError!);
  }

  @override
  Future<int> emptyTrash() async {
    final count = await _library.emptyTrash();
    await flush();
    if (_db != null && _storageError != null) throw StateError(_storageError!);
    return count;
  }

  @override
  Future<void> setColourMany(List<String> noteIds, NoteColour? colour) =>
      _library.setColourMany(ids: noteIds, colour: colourToRust(colour));

  @override
  Future<void> setPinnedMany(List<String> noteIds, bool pinned) =>
      _library.setPinnedMany(ids: noteIds, pinned: pinned);

  @override
  Future<void> setArchivedMany(List<String> noteIds, bool archived) =>
      _library.setArchivedMany(ids: noteIds, archived: archived);

  @override
  Future<void> setTrashedMany(List<String> noteIds, bool trashed) =>
      _library.setTrashedMany(ids: noteIds, trashed: trashed);

  @override
  Future<String?> addTagMany(List<String> noteIds, String name) =>
      _library.addTagMany(ids: noteIds, tag: name);

  @override
  Future<void> removeTagMany(List<String> noteIds, String labelId) =>
      _library.removeTagMany(ids: noteIds, label: labelId);

  @override
  Future<int> forgetNotes(List<String> noteIds) async {
    final count = await _library.forgetNotes(ids: noteIds);
    await flush();
    if (_db != null && _storageError != null) throw StateError(_storageError!);
    return count;
  }

  /// Read straight through to Rust, like [notes]: the account document is the
  /// only copy of this, and a cached one would be stale the moment another
  /// screen changed it.
  @override
  NoteLayout get layout => switch (_library.layout()) {
    rust.NoteLayout.grid => NoteLayout.grid,
    rust.NoteLayout.list => NoteLayout.list,
  };

  @override
  Future<void> setLayout(NoteLayout layout) => _library.setLayout(
    layout: switch (layout) {
      NoteLayout.grid => rust.NoteLayout.grid,
      NoteLayout.list => rust.NoteLayout.list,
    },
  );

  @override
  bool get tickedShown => _library.tickedShown();

  @override
  Future<void> setTickedShown(bool shown) =>
      _library.setTickedShown(shown: shown);

  @override
  bool get suggestionsEnabled => _library.suggestionsEnabled();

  @override
  Future<void> setSuggestionsEnabled(bool enabled) =>
      _library.setSuggestionsEnabled(enabled: enabled);

  @override
  Future<int> forgetSuggestions() => _library.forgetSuggestions();

  @override
  bool get hasAccount => _library.hasAccount();

  @override
  Future<List<String>> createAccount() => _library.createAccount();

  @override
  Future<void> adoptAccount(String phrase) =>
      _library.adoptAccount(phrase: phrase);

  @override
  Future<String> beginAccountTransfer(String relayUrl, String? relayAccess) =>
      _library.beginAccountTransfer(
        relayUrl: relayUrl,
        relayAccess: relayAccess,
      );

  @override
  Future<String?> accountTransferRequestCode() =>
      _library.accountTransferRequestCode();

  @override
  Future<void> approveAccountTransfer() => _library.approveAccountTransfer();

  @override
  Future<void> cancelAccountTransfer() => _library.cancelAccountTransfer();

  @override
  Future<String> beginAccountTransferFromQr(String qr) =>
      _library.beginAccountTransferFromQr(qr: qr);

  @override
  Future<({String relayUrl, String? relayAccess})?>
  pollAccountTransferResult() async {
    final result = await _library.pollAccountTransferResult();
    return result == null
        ? null
        : (relayUrl: result.relayUrl, relayAccess: result.relayAccess);
  }

  @override
  Future<void> adoptAccountTransfer() => _library.adoptAccountTransfer();

  @override
  bool accountTransferIsOurs() {
    try {
      return _library.accountTransferIsOurs();
    } on Object {
      return false;
    }
  }

  @override
  String? get profileName => _library.profileName();

  @override
  Future<void> setProfileName(String name) =>
      _library.setProfileName(name: name);

  @override
  Future<void> deleteAccount() async {
    try {
      await _library.deleteAccount();
    } catch (_) {
      // Deleting disconnected first, so that nothing the relay said during the
      // purge was recorded; a deletion that did not happen reconnects.
      final relay = _relay;
      if (relay != null) await connect(relay, access: _access);
      rethrow;
    }
  }

  /// The relay this library was last connected to, for [deleteAccount] to
  /// reconnect to when it fails.
  String? _relay;
  String? _access;
  bool _foreground = true;
  bool _paused = false;
  bool _suspended = false;
  SyncState? _lastObservedSyncState;
  int _lifecycleGeneration = 0;
  Timer? _suspendTimer;
  Future<void>? _syncNow;
  int _typingBatches = 0;
  int _connectionAttempts = 0;
  int _pauseResumeEvents = 0;
  Duration? _acknowledgementLatency;

  /// Process-local counters only; these are never uploaded.
  SyncDiagnostics get diagnostics => SyncDiagnostics(
    typingBatches: _typingBatches,
    connectionAttempts: _connectionAttempts,
    pauseResumeEvents: _pauseResumeEvents,
    acknowledgementLatency: _acknowledgementLatency,
  );

  @override
  Future<void> connect(String url, {String? access}) async {
    // Sync is a server and an account, one decision (ADR 0031). Nothing is
    // uploaded before the account exists, because a relay copy whose note keys
    // never left this device is not a copy anyone can use.
    if (!hasAccount) {
      throw StateError('Sync needs an account. Set up sync first.');
    }
    // Remembered only once the bridge has taken it: the resume path reconnects
    // with these, and a relay that refused this device must not be retried
    // forever by a device that has forgotten how to reach the one that worked.
    await _library.connect(relay: url, access: access);
    _relay = url;
    _access = access;
  }

  @override
  Future<void> verifyRelay(String url, {String? access}) =>
      _library.verifyRelay(relay: url, access: access);

  @override
  Future<void> disconnect() => _library.disconnect();

  @override
  Future<RelayMoveReport> prepareRelayMove() async {
    final report = await _library.prepareRelayMove();
    // Let go of the old relay here too: the resume path reconnects to
    // whatever is remembered, and that is no longer where the notes belong.
    _relay = null;
    _access = null;
    return RelayMoveReport(
      notes: report.notes,
      unreachable: report.unreachable,
      tooLarge: report.tooLarge,
      heldBack: report.heldBack,
      caughtUp: report.caughtUp,
    );
  }

  @override
  Future<RelayMovePreview> movePreview() async {
    final preview = await _library.movePreview();
    return RelayMovePreview(
      notes: preview.notes,
      shared: preview.shared,
      unreachable: preview.unreachable,
      missingAttachments: preview.missingAttachments,
      // A u64 is a BigInt on the web; no device holds 2^53 bytes.
      missingBytes: preview.missingBytes.toInt(),
    );
  }

  @override
  Future<int> fetchMissingAttachments() => _library.fetchMissingAttachments();

  @override
  String? get accountId => _library.accountId();

  @override
  Future<int> leftToUpload() => _library.leftToUpload();

  @override
  Future<void> wipeLocal() => _library.wipeLocal();

  @override
  Future<BackupFile> writeBackup() async {
    final file = await _library.writeBackup();
    return BackupFile(bytes: file.bytes, summary: _backupSummary(file.summary));
  }

  @override
  Future<BackupSummary> writeBackupToFile(String path) async =>
      _backupSummary(await _library.writeBackupFile(path: path));

  @override
  Future<BackupSummary> writeBackupToDescriptor(int fd) async =>
      _backupSummary(await _library.writeBackupDescriptor(fd: fd));

  static BackupSummary _backupSummary(rust.BackupSummary summary) =>
      BackupSummary(
        notes: summary.notes,
        media: summary.media,
        missingMedia: summary.missingMedia,
      );

  @override
  Future<BackupRestored> restoreBackup(Uint8List bytes) async =>
      _backupRestored(await _library.restoreBackup(bytes: bytes));

  @override
  Future<BackupRestored> restoreBackupFile(String path) async =>
      _backupRestored(await _library.restoreBackupFile(path: path));

  static BackupRestored _backupRestored(rust.BackupRestored report) =>
      BackupRestored(
        notes: report.notes,
        unchanged: report.unchanged,
        deleted: report.deleted,
        media: report.media,
      );

  @override
  String? get relayMovedTo => _library.relayMovedTo();

  @override
  Future<void> markRelayMoved(String url) =>
      _library.markRelayMoved(relay: url);

  @override
  Future<OldRelayReport> clearOldRelay(String url, {String? access}) async {
    final report = await _library.clearOldRelay(
      oldRelay: url,
      oldAccess: access,
    );
    return OldRelayReport(
      deleted: report.deleted,
      account: report.account,
      shared: report.shared,
      tooLarge: report.tooLarge,
      copied: report.copied,
      waiting: report.waiting,
    );
  }

  @override
  Future<void> setForeground(bool foreground) async {
    if (_foreground == foreground) return;
    // Advance before awaiting the bridge. A resume can arrive while a hide is
    // still flushing; that older hide must not install a stale suspension timer.
    final generation = ++_lifecycleGeneration;
    _foreground = foreground;
    _pauseResumeEvents++;
    _suspendTimer?.cancel();
    await _library.setForeground(foreground: foreground);
    if (generation != _lifecycleGeneration || _foreground != foreground) return;
    if (foreground) {
      // A grace timer may have started disconnect just before resume. Wait for
      // that cancellation to settle before opening the replacement socket.
      final stopping = _suspensionDisconnect;
      if (stopping != null) {
        try {
          await stopping;
        } catch (_) {
          // A failed close still leaves resume responsible for reconnecting.
        }
      }
      if (generation != _lifecycleGeneration || !_foreground) return;
      if (_suspended) {
        // A local-only profile has no relay, but it was still paused by the
        // hide, and nothing else will clear that: the Rust core has no sync
        // device to report from. Clear it here in every case, and reconnect
        // only when there is somewhere to reconnect to.
        _suspended = false;
        _paused = false;
        _sync.add(RustNoteCore.toStatus(_library.syncStatus()));
        if (_relay != null) {
          await _library.connect(relay: _relay!, access: _access);
        }
      }
      return;
    }
    _suspendTimer = Timer(const Duration(seconds: 15), () {
      if (_foreground || generation != _lifecycleGeneration) return;
      _suspended = true;
      _paused = true;
      _sync.add(syncStatus);
      final stopping = _disconnectForSuspension();
      unawaited(stopping);
    });
    // Start the grace period at hide time. Browser writes and held sync edits
    // are both asked to flush immediately while the socket remains available.
    await flush();
    if (generation != _lifecycleGeneration || _foreground) return;
    sendHeldEdits();
  }

  Future<void>? _suspensionDisconnect;

  Future<void> _disconnectForSuspension() async {
    final stopping = _library.disconnect();
    _suspensionDisconnect = stopping;
    try {
      await stopping;
    } finally {
      if (identical(_suspensionDisconnect, stopping)) {
        _suspensionDisconnect = null;
      }
    }
  }

  @override
  Future<void> syncNow() {
    final active = _syncNow;
    if (active != null) return active;
    final run = _runSyncNow();
    _syncNow = run;
    return run.whenComplete(() {
      if (identical(_syncNow, run)) _syncNow = null;
    });
  }

  Future<void> _runSyncNow() async {
    if (_relay == null) return;
    final started = Stopwatch()..start();
    await flush();
    try {
      await _library.syncNow();
    } finally {
      started.stop();
      _acknowledgementLatency = started.elapsed;
    }
  }

  @override
  void sendHeldEdits() {
    _library.sendHeldEdits();
  }

  @override
  Stream<List<AttachmentTransfer>> watchTransfers() async* {
    yield _lastTransfers;
    yield* _transfers.stream;
  }

  @override
  void retryTransfers() => _library.retryTransfers();

  @override
  Future<Uint8List?> readCover(String noteId) =>
      _library.readCover(note: noteId);

  static AttachmentTransfer _toTransfer(rust.TransferView t) =>
      AttachmentTransfer(
        note: t.note,
        attachment: t.attachment,
        upload: t.upload,
        thumbnail: t.thumbnail,
        state: switch (t.state) {
          rust.TransferStateView.waiting => TransferState.waiting,
          rust.TransferStateView.running => TransferState.running,
          rust.TransferStateView.retrying => TransferState.retrying,
          rust.TransferStateView.failed => TransferState.failed,
        },
        done: t.done,
        of: t.of,
        error: t.error,
      );

  SyncStatus _withPause(SyncStatus status) => _paused
      ? SyncStatus(
          state: SyncState.paused,
          pending: status.pending,
          lastSeq: status.lastSeq,
          lastError: null,
        )
      : status;

  @override
  SyncStatus get syncStatus =>
      _withPause(RustNoteCore.toStatus(_library.syncStatus()));

  @override
  Stream<SyncStatus> watchSync() async* {
    yield syncStatus;
    yield* _sync.stream;
  }

  @override
  DateTime? get lastSyncedAt => _lastSyncedAt;

  @override
  Stream<DateTime?> watchLastSyncedAt() async* {
    yield _lastSyncedAt;
    yield* _lastSynced.stream;
  }

  /// Hand every queued write to the browser and wait for it to land.
  ///
  /// Called on a timer, at open, when the page is hidden, and at close. A
  /// refusal goes to [storageError] rather than out of here: the timer is what
  /// calls this most of the time and there is nobody at the other end of that
  /// call to throw to.
  @override
  Future<void> flush() {
    _writeOut();
    return _writing;
  }

  @override
  String? get storageError => _storageError;

  @override
  Stream<String?> watchStorageError() async* {
    yield _storageError;
    yield* _storage.stream;
  }

  void _writeOut() {
    final db = _db;
    if (db == null) return;
    final batches = _library.takeStorageBatches();
    if (batches.isEmpty) return;
    // Chained rather than awaited in place: the batches are ordered, and a
    // second tick starting before the first finished would let a later write
    // overtake an earlier one.
    _writing = _writing
        .then((_) async {
          for (final batch in batches) {
            // Nothing after a refusal, in this tick or any later one. What the
            // database holds then stays a prefix of what the core wrote, which
            // is the only crash the core is written to recover from: a later
            // batch on top of a lost one is a hole. A deletion is where that
            // bites. Its marker and its purge are separate batches, and a tick
            // can fall between them. Writing the purge after a refused marker
            // would destroy the note with nothing left to say it was deleted.
            if (_storageError != null) return;
            await db.apply(batch);
          }
        })
        .catchError(_writeFailed);
  }

  /// The browser refused a batch, which means an edit is gone.
  ///
  /// The first one is the one reported, for the reason [storageError] latches:
  /// a database that has started refusing writes will refuse the next one too,
  /// and the tenth message says nothing the first did not. Nothing here retries
  /// — there is nothing left to retry, the batch was handed over and dropped —
  /// and nothing is written after it either: see [_writeOut].
  void _writeFailed(Object error) {
    if (_storageError != null) return;
    _storageError = '$error';
    _storage.add(_storageError);
  }

  /// Set by the first [dispose]. Disposing twice is ordinary — a caller that
  /// closes explicitly often has a teardown registered as well — and it used to
  /// be harmless because every step was idempotent on its own. Closing the store
  /// is not: the second pass would ask a shut library to stop watching and be
  /// told, correctly, that it is closed.
  bool _disposed = false;

  @override
  Future<void> dispose() async {
    _suspendTimer?.cancel();
    _lifecycleGeneration++;
    if (_disposed) return;
    _disposed = true;
    // The relay connections go first: their engines hold a reference to the
    // core and would otherwise keep applying updates to notes nothing is
    // watching.
    await _library.disconnect();
    _stopWatchingPage?.call();
    // Stop the watchers before the store goes, so no tick can try to write to a
    // closed database. Cancelling an upstream subscription waits for that
    // stream to close, and none closes on its own.
    await _library.stopWatching();
    await _storageWatch?.cancel();
    // Whatever is still queued, before anything stops: this is the last chance
    // those bytes have to reach the browser.
    await flush();
    await _db?.close();
    await _upstream.cancel();
    await _syncUpstream.cancel();
    await _transfersUpstream.cancel();
    await _notes.close();
    await _sync.close();
    await _lastSynced.close();
    await _transfers.close();
    await _storage.close();
    // And last, the store itself. This has to be asked for: the bridge frees
    // the Rust object when Dart collects it, which is not a moment this app
    // chooses, so until this call existed the database stayed open long after
    // `dispose()` returned. Last because everything above may still read.
    await _library.close();
  }

  static NoteSummary _toSummary(rust.NoteSummaryView s) => NoteSummary(
    collaborators: [
      for (final p in s.collaborators) Collaborator(id: p.id, name: p.name),
    ],
    id: s.id,
    kind: RustNoteCore.fromRustKind(s.kind),
    title: s.title,
    items: s.items,
    checked: s.checked,
    preview: s.preview,
    images: s.images,
    audio: s.audio,
    documents: s.documents,
    cover: s.cover,
    coverWidth: s.coverWidth,
    coverHeight: s.coverHeight,
    colour: colourFromRust(s.colour),
    pinned: s.pinned,
    archived: s.archived,
    trashed: s.trashed,
    tags: [for (final tag in s.tags) Label(id: tag.id, name: tag.name)],
  );

  static Reminder _toReminder(rust.ReminderView reminder) => Reminder(
    id: reminder.id,
    noteId: reminder.note,
    fireAt: DateTime.fromMillisecondsSinceEpoch(
      int.parse(reminder.fireAt),
      isUtc: true,
    ),
    repeat: switch (reminder.repeat) {
      rust.ReminderRepeat.never => ReminderRepeat.never,
      rust.ReminderRepeat.daily => ReminderRepeat.daily,
      rust.ReminderRepeat.weekly => ReminderRepeat.weekly,
      rust.ReminderRepeat.monthly => ReminderRepeat.monthly,
      rust.ReminderRepeat.yearly => ReminderRepeat.yearly,
    },
    timezone: reminder.timezone,
  );

  static rust.ReminderRepeat _toRustRepeat(ReminderRepeat repeat) =>
      switch (repeat) {
        ReminderRepeat.never => rust.ReminderRepeat.never,
        ReminderRepeat.daily => rust.ReminderRepeat.daily,
        ReminderRepeat.weekly => rust.ReminderRepeat.weekly,
        ReminderRepeat.monthly => rust.ReminderRepeat.monthly,
        ReminderRepeat.yearly => rust.ReminderRepeat.yearly,
      };
}
