/// Demo steps 1–3 from the app's own API, through a real relay.
///
/// `relay/tests/engine.rs` proves the sync engine in Rust, and the widget tests
/// prove the screen against a fake. This is the seam between them: two cores
/// opened the way the app opens them, connected the way the app connects them,
/// talking to a relay process over a real socket. It is what the initial implementation's third gap
/// asked for — the demo run from the app's side of the bridge rather than only
/// headlessly.
///
/// Skipped unless `EASYNOTES_NATIVE_LIB` and `EASYNOTES_RELAY_BIN` are set.
/// `just test-app` and CI set both.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easynotes/core/attachment_files.dart';
import 'package:easynotes/core/master_key.dart';
import 'package:easynotes/core/note_core.dart';
import 'package:easynotes/core/note_library.dart';
import 'package:easynotes/core/note_view.dart';
import 'package:easynotes/core/profile_library.dart';
import 'package:easynotes/core/relay_profiles.dart';
import 'package:easynotes/core/relay_session.dart';
import 'package:easynotes/core/rust_note_core.dart';
import 'package:easynotes/core/rust_note_library.dart';
import 'package:easynotes/core/sync_status.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'support/pdf.dart';

/// Long enough that a loaded machine is slow rather than red.
const patience = Duration(seconds: 20);

void main() {
  final libPath = Platform.environment['EASYNOTES_NATIVE_LIB'];
  final relayPath = Platform.environment['EASYNOTES_RELAY_BIN'];
  final skip = libPath == null || relayPath == null
      ? 'set EASYNOTES_NATIVE_LIB and EASYNOTES_RELAY_BIN to run these'
      : null;

  Process? relay;
  late String relayUrl;
  // A second relay, for the relay-profile tests: a person who switches relay
  // must find the first one's notes neither sent to it nor lost.
  Process? otherRelay;
  late String otherRelayUrl;
  // A relay that lets in only holders of its access key (ADR 0028).
  Process? gatedRelay;
  late String gatedRelayUrl;
  // A relay that lets in only holders of a per-device access token (ADR 0038),
  // and the private admin listener the token commands below use.
  Process? tokenRelay;
  late String tokenRelayUrl;
  late String tokenAdminAddr;

  setUpAll(() async {
    if (skip != null) return;
    await RustNoteCore.ensureInitialized(
      library: ExternalLibrary.open(libPath!),
    );
    (relay, relayUrl) = await _startRelay(relayPath!);
    (otherRelay, otherRelayUrl) = await _startRelay(relayPath);
    (gatedRelay, gatedRelayUrl) = await _startRelay(
      relayPath,
      access: _relayKey,
    );
    (tokenRelay, tokenRelayUrl, tokenAdminAddr) = await _startTokenRelay(
      relayPath,
      _adminSecret,
    );
  });

  tearDownAll(() {
    // Not guarded by `skip`: if `setUpAll` failed after starting a relay, this
    // is the only thing that will stop it.
    relay?.kill();
    otherRelay?.kill();
    gatedRelay?.kill();
    tokenRelay?.kill();
  });

  /// A device: its own directory, its own library, connected to the relay the
  /// way the app connects one — or to [relay] instead, when a test wants
  /// another.
  ///
  /// [account] is true for a device that is being set up for sync: the account
  /// is made before the connection, because the app never uploads without one
  /// (ADR 0031). A device that is about to be restored from a phrase passes
  /// false, adopts, and connects itself.
  Future<RustNoteLibrary> device({
    String? relay,
    String? access,
    bool account = true,
  }) async {
    final dir = await Directory.systemTemp.createTemp('easynotes-relay-test');
    final library = await RustNoteLibrary.open(
      dir.path,
      MasterKeyStore.newKey(),
    );
    addTearDown(() async {
      await library.dispose();
      await dir.delete(recursive: true);
    });
    if (account) {
      await library.createAccount();
      await library.connect(relay ?? relayUrl, access: access);
    }
    return library;
  }

  /// A device set up for sync, and the phrase that is its way back. The
  /// phrase exists only at creation, so a test that checks recovery takes it
  /// here rather than asking for it later.
  Future<(RustNoteLibrary, List<String>)> deviceWithPhrase({
    String? relay,
    String? access,
  }) async {
    final library = await device(relay: relay, access: access, account: false);
    final phrase = await library.createAccount();
    await library.connect(relay ?? relayUrl, access: access);
    return (library, phrase);
  }

  /// A device with one new note on it, which is what most of these want.
  Future<(RustNoteLibrary, NoteCore)> open({String? relay}) async {
    final library = await device(relay: relay);
    final core = await library.openNote(await library.createNote());
    addTearDown(core.dispose);
    return (library, core);
  }

  /// Connected and with nothing of this device's left unacknowledged.
  Future<void> synced(NoteCore core, String who) => _untilStatus(
    core.watchSync(),
    () => core.syncStatus,
    (status) => status.state == SyncState.synced && status.pending == 0,
    '$who never caught up',
  );

  /// Keep checking the invite until whoever opened the link is in — which
  /// is what the invite dialog's poll, and the grid's, does. Nobody approves
  /// anything. Returns the name of the person let in.
  Future<String> letIn(RustNoteLibrary owner, Invite invite) async {
    final deadline = DateTime.now().add(patience);
    while (true) {
      try {
        final status = await owner.checkInvite(invite.id);
        if (status.joined != null) return status.joined!;
      } catch (_) {}
      if (DateTime.now().isAfter(deadline)) fail('nobody was let in');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// Ask until the note has opened, which is a moment after being let in.
  Future<JoinCheck> joined(RustNoteLibrary guest, String inviteId) async {
    final deadline = DateTime.now().add(patience);
    while (true) {
      final check = await guest.checkJoin(inviteId);
      if (check.state != JoinState.opening &&
          check.state != JoinState.waiting) {
        return check;
      }
      if (DateTime.now().isAfter(deadline)) fail('the note never opened');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// A second person on `noteId`, let in the way the app lets one in: a link
  /// they open, and the owner's device noticing. The owner is given an account and a name first
  /// if it has none, since sharing needs both.
  Future<(RustNoteLibrary, NoteCore)> share(
    RustNoteLibrary owner,
    String noteId,
  ) async {
    if (!owner.hasAccount) await owner.createAccount();
    if (owner.profileName == null) await owner.setProfileName('Olga');
    final invite = await owner.createInvite(noteId);
    final guest = await device();
    await guest.setProfileName('Anna');
    final waiting = await guest.requestJoin(invite.link);
    await letIn(owner, invite);
    final check = await joined(guest, waiting.inviteId);
    expect(check.state, JoinState.joined);
    final core = await guest.openNote(check.noteId!);
    addTearDown(core.dispose);
    return (guest, core);
  }

  group('attachments', () {
    /// Ask for an attachment's bytes until they are here, as a screen asks
    /// again when the transfers say they arrived.
    Future<Uint8List> fetched(
      NoteCore core,
      String id, {
      bool thumbnail = false,
    }) async {
      final deadline = DateTime.now().add(patience);
      while (true) {
        final bytes = await core.readAttachment(id, thumbnail: thumbnail);
        if (bytes != null) return bytes;
        if (DateTime.now().isAfter(deadline)) {
          fail('the attachment never arrived');
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    test(
      'a photo on a device with no relay is attached at once and kept',
      () async {
        final dir = await Directory.systemTemp.createTemp('easynotes-media');
        addTearDown(() => dir.delete(recursive: true));
        final key = MasterKeyStore.newKey();
        // A real picture, and the preview the app makes of it: the core
        // holds a thumbnail to its own limits, so this is also the check
        // that what `makeThumbnail` makes is one it takes.
        final photo = img.encodePng(
          img.Image(width: 1600, height: 1200)
            ..clear(img.ColorRgb8(200, 120, 40)),
        );
        final thumb = (await makeThumbnail(photo))!;
        final preview = img.decodeJpg(thumb)!;
        expect([preview.width, preview.height], [512, 384]);

        var library = await RustNoteLibrary.open(dir.path, key);
        final id = await library.createNote();
        var core = await library.openNote(id);
        final added = await core.importAttachment(
          'kitchen.png',
          photo,
          thumbnail: thumb,
        );
        expect(added.pending, isTrue);
        expect(added.kind, AttachmentKind.image);
        expect(added.width, 1600);
        expect(added.thumbnailWidth, 512);
        // No relay to wait for: the queue publishes it straight away.
        await _until(
          core.watch(),
          (view) => view.attachments.any((a) => a.id == added.id),
          'the import was never published into the note',
        );
        expect(await core.pendingAttachments(), isEmpty);
        expect(await core.readAttachment(added.id), photo);
        expect(await core.readAttachment(added.id, thumbnail: true), thumb);
        await core.dispose();
        await library.dispose();

        library = await RustNoteLibrary.open(dir.path, key);
        core = await library.openNote(id);
        expect(core.current.attachments.single.name, 'kitchen.png');
        expect(await core.readAttachment(added.id), photo);

        // Anything that is not a picture, a sound file or a PDF is refused
        // before a byte of it is kept.
        await expectLater(
          core.importAttachment(
            'notes.txt',
            Uint8List.fromList(utf8.encode('plain words')),
          ),
          throwsA(anything),
        );
        expect(await core.pendingAttachments(), isEmpty);
        await core.removeAttachment(added.id);
        await _until(
          core.watch(),
          (view) => view.attachments.isEmpty,
          'the attachment was never removed',
        );
        await core.dispose();
        await library.dispose();
      },
      skip: skip,
    );

    test(
      'a photo reaches the other person once uploaded, and leaves with its removal',
      () async {
        final (aLibrary, a) = await open();
        final (bLibrary, b) = await share(aLibrary, aLibrary.notes.single.id);
        final photo = _png(1600, 1200, (2 << 20) + 5);
        final thumb = _png(320, 240, 4000);

        final uploads = <AttachmentTransfer>[];
        final watching = aLibrary.watchTransfers().listen(
          (transfers) => uploads.addAll(transfers.where((t) => t.upload)),
        );
        addTearDown(watching.cancel);

        final added = await a.importAttachment(
          'market.png',
          photo,
          thumbnail: thumb,
        );
        await _until(
          b.watch(),
          (view) => view.attachments.any((x) => x.id == added.id),
          'B never saw the photo',
        );
        await _until(
          a.watch(),
          (view) => view.attachments.any((x) => x.id == added.id),
          'A never published its own photo',
        );
        expect(await a.pendingAttachments(), isEmpty);
        expect(uploads, isNotEmpty, reason: 'the queue said nothing');

        // B has the descriptor and not the bytes; asking fetches them.
        expect(await fetched(b, added.id, thumbnail: true), thumb);
        expect(await fetched(b, added.id), photo);
        final shown = b.current.attachments.single;
        expect(shown.name, 'market.png');
        expect(shown.thumbnailWidth, 320);

        // The card's cover comes from the index, without opening the note.
        final card = bLibrary.notes.single;
        expect(card.cover, added.id);
        expect([card.coverWidth, card.coverHeight], [320, 240]);
        expect(await bLibrary.readCover(card.id), thumb);

        await a.removeAttachment(added.id);
        await _until(
          b.watch(),
          (view) => view.attachments.isEmpty,
          'B still shows a removed photo',
        );
        await bLibrary
            .watchTransfers()
            .firstWhere((transfers) => transfers.isEmpty)
            .timeout(patience);
      },
      skip: skip,
    );
    test('a PDF reaches the other person, pages and preview', () async {
      final (aLibrary, a) = await open();
      final (bLibrary, b) = await share(aLibrary, aLibrary.notes.single.id);
      final lease = pdf(pages: 3);
      final firstPage = _png(362, 512, 4000);
      final added = await a.importAttachment(
        'lease.pdf',
        lease,
        thumbnail: firstPage,
        pages: 3,
      );
      await _until(
        b.watch(),
        (view) => view.attachments.any((x) => x.id == added.id),
        'B never saw the PDF',
      );
      final shown = b.current.attachments.single;
      expect(shown.kind, AttachmentKind.document);
      expect(shown.mime, 'application/pdf');
      expect(shown.pages, 3);
      expect(await fetched(b, added.id, thumbnail: true), firstPage);
      expect(await fetched(b, added.id), lease);
      final card = bLibrary.notes.single;
      expect([card.documents, card.images, card.cover], [1, 0, null]);

      // And one that is read from its path.
      final path = '${Directory.systemTemp.createTempSync('pdf').path}/two.pdf';
      addTearDown(() => File(path).parent.deleteSync(recursive: true));
      File(path).writeAsBytesSync(lease);
      final second = await a.importAttachmentFile(path, 'two.pdf', pages: 3);
      expect((second.kind, second.pages), (AttachmentKind.document, 3));
      await _until(
        b.watch(),
        (view) => view.attachments.any((x) => x.id == second.id),
        'B never saw the PDF read from a path',
      );
      expect(await fetched(b, second.id), lease);
    }, skip: skip);

    test(
      'an import made offline waits for the relay rather than being published',
      () async {
        final (aLibrary, a) = await open();
        final (_, b) = await share(aLibrary, aLibrary.notes.single.id);
        await aLibrary.disconnect();

        final added = await a.importAttachment('later.png', _png(8, 8, 3000));
        // Long enough for a queue that wrongly treated this as a note with no
        // relay to have published it.
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(a.current.attachments, isEmpty);
        expect((await a.pendingAttachments()).single.id, added.id);

        await aLibrary.connect(relayUrl);
        await _until(
          b.watch(),
          (view) => view.attachments.any((x) => x.id == added.id),
          'B never saw the photo made offline',
        );
      },
      skip: skip,
    );
  });

  group('two devices through a relay', () {
    test(
      'a device that joins sees the list, and edits flow both ways',
      () async {
        final (aLibrary, a) = await open();
        await a.setTitle('Groceries');
        for (final item in ['milk', 'bread', 'eggs']) {
          await a.addItem(item);
        }

        // Demo step 2: B joins by invite, having never been connected when the
        // edits were made.
        final (_, b) = await share(aLibrary, aLibrary.notes.single.id);
        await _until(
          b.watch(),
          (view) =>
              view.items.map((i) => i.text).toList().join(',') ==
              'milk,bread,eggs',
          'B never received A\'s list',
        );
        expect(b.current.title, 'Groceries');

        // Demo step 3: B checks an item and A sees it, with nobody polling.
        final bread = b.current.items.firstWhere((i) => i.text == 'bread');
        await b.setChecked(bread.id, true);
        await _until(
          a.watch(),
          (view) => view.items.any((i) => i.text == 'bread' && i.checked),
          'A never saw B check an item',
        );
      },
    );

    test(
      'a title typed a letter at a time arrives whole, and a flush sends it',
      () async {
        final (aLibrary, a) = await open();
        final (_, b) = await share(aLibrary, aLibrary.notes.single.id);
        await synced(a, 'A');
        await synced(b, 'B');
        final before = b.syncStatus.lastSeq;

        // Typing is held back until it pauses (ADR 0016), so each of these
        // is logged at once and sent later, as one.
        const title = 'Groceries';
        for (var end = 1; end <= title.length; end++) {
          await a.setTitle(title.substring(0, end));
        }
        // What the app does going into the background: rather than wait for
        // the pause, send what is held now.
        aLibrary.sendHeldEdits();

        await _until(
          b.watch(),
          (view) => view.title == title,
          'B never received the title A typed',
        );
        await synced(b, 'B');
        expect(
          b.syncStatus.lastSeq - before,
          1,
          reason:
              'the title should be one entry on the relay, not one per letter',
        );
      },
    );

    test('a line typed into a list item is one relay entry', () async {
      final (aLibrary, a) = await open();
      final (_, b) = await share(aLibrary, aLibrary.notes.single.id);
      final itemId = await a.addItem('');
      await _until(
        b.watch(),
        (view) => view.items.any((i) => i.id == itemId),
        'B never received the item',
      );
      await synced(a, 'A');
      await synced(b, 'B');
      final before = b.syncStatus.lastSeq;

      const line = 'milk and honey';
      var from = '';
      for (final ch in line.split('')) {
        final to = '$from$ch';
        await a.editItemText(itemId, from, to);
        from = to;
      }
      aLibrary.sendHeldEdits();
      await _until(
        b.watch(),
        (view) => view.items.any((i) => i.text == line),
        'B never received the line',
      );
      await synced(b, 'B');
      expect(
        b.syncStatus.lastSeq - before,
        1,
        reason:
            'a typed line should be one entry on the relay, not one per '
            'letter',
      );
    });

    test('a line typed into a body is one relay entry', () async {
      final (aLibrary, a) = await open();
      final (_, b) = await share(aLibrary, aLibrary.notes.single.id);
      await a.setKind(NoteKind.text);
      await _until(
        b.watch(),
        (view) => view.kind == NoteKind.text,
        'B never saw the note become a text note',
      );
      await synced(a, 'A');
      await synced(b, 'B');
      final before = b.syncStatus.lastSeq;

      const line = 'milk and honey';
      var from = '';
      for (final ch in line.split('')) {
        final to = '$from$ch';
        await a.editBody(from, to);
        from = to;
      }
      aLibrary.sendHeldEdits();
      await _until(
        b.watch(),
        (view) => view.body == line,
        'B never received the body A typed',
      );
      await synced(b, 'B');
      expect(
        b.syncStatus.lastSeq - before,
        1,
        reason:
            'a typed body should be one entry on the relay, not one per '
            'letter',
      );
    });

    test(
      'the app reports itself synced once the relay has everything',
      () async {
        final (_, a) = await open();
        await a.addItem('milk');
        await _untilStatus(
          a.watchSync(),
          () => a.syncStatus,
          (status) => status.state == SyncState.synced && status.pending == 0,
          'A never reported itself synced',
        );
        expect(a.syncStatus.lastError, isNull);
      },
    );

    test('an unreachable relay leaves the app working and says so', () async {
      // Nothing listens on this port; the app must carry on regardless.
      final (_, a) = await open(relay: 'http://127.0.0.1:1');
      await a.addItem('milk');

      await _untilStatus(
        a.watchSync(),
        () => a.syncStatus,
        (status) => status.state == SyncState.offline && status.pending > 0,
        'A never noticed it could not reach the relay',
      );
      expect(a.current.items.single.text, 'milk');
      expect(a.syncStatus.lastError, isNotNull);
    });

    test('a device syncs every note it holds, not just the open one', () async {
      // The note list's half of sync: the library connects each note, including
      // one made after it connected, and its one status button is the sum of
      // them.
      final (library, groceries) = await open();
      await groceries.setTitle('Groceries');
      final hardwareId = await library.createNote();
      final hardware = await library.openNote(hardwareId);
      addTearDown(hardware.dispose);
      await hardware.addItem('screws');

      await _untilStatus(
        library.watchSync(),
        () => library.syncStatus,
        (status) => status.state == SyncState.synced && status.pending == 0,
        'the device never reported every note synced',
      );

      // Both notes really are on the relay: a second device joining each one
      // gets its content, and the first knows nothing about the second.
      final (_, joinedHardware) = await share(library, hardwareId);
      await _until(
        joinedHardware.watch(),
        (view) => view.items.any((i) => i.text == 'screws'),
        'the second note never reached the relay',
      );
      expect(joinedHardware.current.title, isEmpty);
    });
  }, skip: skip);

  group("one person's two devices", () {
    test('a device adopted from a recovery phrase gets the notes and the '
        'placements', () async {
      // The slice's definition of done, point 2, from the app's own API.
      // `relay/tests/account.rs` holds it over cores and engines; this is the
      // same claim with the bridge, the library and a real Keystore-shaped
      // master key in the way.
      final (a, phrase) = await deviceWithPhrase();
      expect(phrase, hasLength(12));
      expect(a.hasAccount, isTrue);

      final noteId = await a.createNote();
      final groceries = await a.openNote(noteId);
      addTearDown(groceries.dispose);
      await groceries.setTitle('Groceries');
      await groceries.addItem('milk');
      await a.setColour(noteId, NoteColour.teal);
      await a.setPinned(noteId, true);

      // B has never seen a share blob. Twelve words is all it is given.
      final b = await device(account: false);
      expect(b.hasAccount, isFalse);
      await b.adoptAccount(phrase.join(' '));
      expect(b.hasAccount, isTrue);
      await b.connect(relayUrl);

      await _untilNotes(
        b.watchNotes(),
        (notes) => notes.any(
          (note) =>
              note.id == noteId &&
              note.title == 'Groceries' &&
              note.colour == NoteColour.teal &&
              note.pinned,
        ),
        "B never received A's note with A's placements on it",
      );

      // And it is the note rather than a card of one: B can open it and read
      // what is inside, which means the key travelled too.
      final bGroceries = await b.openNote(noteId);
      addTearDown(bGroceries.dispose);
      await _until(
        bGroceries.watch(),
        (view) => view.items.any((item) => item.text == 'milk'),
        'B never received the note contents',
      );
    });

    test('a note deleted for good on one device leaves the other, and the '
        'rest keep syncing', () async {
      // ADR 0022 from the app's own API. `relay/tests/deletion.rs` holds it
      // over cores and engines; this adds the bridge's half — the account
      // settling in `Peer::settled`, and the deleted note's connection being
      // retired rather than left retrying for ever.
      final (a, phrase) = await deviceWithPhrase();
      final goneId = await a.createNote();
      final gone = await a.openNote(goneId);
      addTearDown(gone.dispose);
      await gone.addItem('milk');
      final keptId = await a.createNote();
      final kept = await a.openNote(keptId);
      addTearDown(kept.dispose);
      await kept.addItem('drill bits');

      final b = await device(account: false);
      await b.adoptAccount(phrase.join(' '));
      await b.connect(relayUrl);
      await _untilNotes(
        b.watchNotes(),
        (notes) =>
            notes.any((note) => note.id == goneId) &&
            notes.any((note) => note.id == keptId),
        "B never received A's notes",
      );
      // Open on B, as it would be on a phone left on the list.
      final bGone = await b.openNote(goneId);
      addTearDown(bGone.dispose);
      await _until(
        bGone.watch(),
        (view) => view.items.any((item) => item.text == 'milk'),
        'B never received the note contents',
      );

      await a.setTrashed(goneId, true);
      await a.forgetNote(goneId);

      await _untilNotes(
        b.watchNotes(),
        (notes) =>
            notes.every((note) => note.id != goneId) &&
            notes.any((note) => note.id == keptId),
        'B never let go of the deleted note',
      );
      expect(await b.search('milk'), isEmpty);
      await _untilStatus(
        b.watchSync(),
        () => b.syncStatus,
        (status) => status.state == SyncState.synced && status.pending == 0,
        'B never settled after the deletion',
      );

      // The note that was kept still syncs, both ways, on the same socket.
      final bKept = await b.openNote(keptId);
      addTearDown(bKept.dispose);
      await bKept.addItem('screws');
      await _until(
        kept.watch(),
        (view) => view.items.any((item) => item.text == 'screws'),
        "A never received B's edit to the kept note",
      );
    });

    test(
      'a phrase that is not a phrase is refused with something to say',
      () async {
        final library = await device(account: false);
        await expectLater(
          library.adoptAccount('milk bread eggs'),
          throwsA(anything),
        );
        expect(library.hasAccount, isFalse);
      },
    );
  }, skip: skip);

  group('moving to another relay (ADR 0040)', () {
    test('a photo another device added is counted as missing before a move, '
        'and fetched from the old relay to go along', () async {
      final (a, phrase) = await deviceWithPhrase();
      final noteId = await a.createNote();
      final groceries = await a.openNote(noteId);
      addTearDown(groceries.dispose);
      final photo = _png(800, 600, 50000);
      final thumb = _png(160, 120, 2000);
      final added = await groceries.importAttachment(
        'market.png',
        photo,
        thumbnail: thumb,
      );
      await _until(
        groceries.watch(),
        (view) => view.attachments.any((x) => x.id == added.id),
        'A never published its photo',
      );
      await synced(groceries, 'A');

      // Another device of the account, which has the note and has never
      // shown the photo, so holds none of its bytes.
      final b = await device(account: false);
      await b.adoptAccount(phrase.join(' '));
      await b.connect(relayUrl);
      await _untilNotes(
        b.watchNotes(),
        (notes) => notes.any((note) => note.id == noteId),
        'B never received the note',
      );
      final bGroceries = await b.openNote(noteId);
      addTearDown(bGroceries.dispose);
      await _until(
        bGroceries.watch(),
        (view) => view.attachments.any((x) => x.id == added.id),
        'B never received the photo in the note',
      );

      final before = await b.movePreview();
      expect(before.notes, 1);
      expect(before.shared, 0);
      expect(before.unreachable, 0);
      expect(before.missingAttachments, 2, reason: 'original and thumbnail');
      expect(before.missingBytes, greaterThan(photo.length + thumb.length));

      expect(await b.fetchMissingAttachments(), 2);
      final deadline = DateTime.now().add(patience);
      while ((await b.movePreview()).missingAttachments > 0) {
        if (DateTime.now().isAfter(deadline)) {
          fail('the photo never arrived from the old relay');
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(await bGroceries.readAttachment(added.id), photo);
      expect(await bGroceries.readAttachment(added.id, thumbnail: true), thumb);
      expect(
        await a.movePreview(),
        const RelayMovePreview(notes: 1),
        reason: 'the device that added it holds it all',
      );
    });

    test('the notes and their photos go to a new relay from a device, after '
        'the old relay is gone', () async {
      final (doomed, doomedUrl) = await _startRelay(relayPath!);
      addTearDown(doomed.kill);
      final (a, phrase) = await deviceWithPhrase(relay: doomedUrl);
      final noteId = await a.createNote();
      final groceries = await a.openNote(noteId);
      addTearDown(groceries.dispose);
      await groceries.setTitle('Groceries');
      await groceries.addItem('milk');
      final photo = _png(1600, 1200, 300000);
      final thumb = _png(320, 240, 4000);
      final added = await groceries.importAttachment(
        'market.png',
        photo,
        thumbnail: thumb,
      );
      await _until(
        groceries.watch(),
        (view) => view.attachments.any((x) => x.id == added.id),
        'A never published its photo',
      );
      await synced(groceries, 'A');

      // The relay is gone, and the device is all that is left.
      doomed.kill();
      await doomed.exitCode;

      final report = await a.prepareRelayMove();
      expect(report.notes, 1);
      expect(report.unreachable, 0);
      expect(report.tooLarge, 0);
      await a.connect(otherRelayUrl);

      // Restored from the words on the new relay, another device finds
      // everything: the note, its contents and both of the photo's bytes.
      final b = await device(account: false);
      await b.adoptAccount(phrase.join(' '));
      await b.connect(otherRelayUrl);
      await _untilNotes(
        b.watchNotes(),
        (notes) =>
            notes.any((note) => note.id == noteId && note.title == 'Groceries'),
        'B never received the moved note',
      );
      final bGroceries = await b.openNote(noteId);
      addTearDown(bGroceries.dispose);
      await _until(
        bGroceries.watch(),
        (view) =>
            view.items.any((item) => item.text == 'milk') &&
            view.attachments.any((x) => x.id == added.id),
        'B never received the moved contents',
      );
      Future<Uint8List> fetched({required bool thumbnail}) async {
        final deadline = DateTime.now().add(patience);
        while (true) {
          final bytes = await bGroceries.readAttachment(
            added.id,
            thumbnail: thumbnail,
          );
          if (bytes != null) return bytes;
          if (DateTime.now().isAfter(deadline)) {
            fail('the moved photo never arrived');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      expect(await fetched(thumbnail: true), thumb);
      expect(await fetched(thumbnail: false), photo);
    });

    test('the copy on the old relay can be deleted once the new one has it, '
        'and a device still there keeps its notes', () async {
      final (old, oldUrl) = await _startRelay(relayPath!);
      addTearDown(old.kill);
      final (a, phrase) = await deviceWithPhrase(relay: oldUrl);
      final noteId = await a.createNote();
      final groceries = await a.openNote(noteId);
      addTearDown(groceries.dispose);
      await groceries.setTitle('Groceries');
      await groceries.addItem('milk');
      await synced(groceries, 'A');

      final b = await device(account: false);
      await b.adoptAccount(phrase.join(' '));
      await b.connect(oldUrl);
      await _untilNotes(
        b.watchNotes(),
        (notes) => notes.any((note) => note.id == noteId),
        'B never received the note on the old relay',
      );
      await a.syncNow();

      // A tells the old relay where it is going; B, still there, hears it
      // (ADR 0040 §5).
      await a.markRelayMoved(otherRelayUrl);
      final told = DateTime.now().add(patience);
      while (b.relayMovedTo != otherRelayUrl) {
        if (DateTime.now().isAfter(told)) fail('B never heard where A went');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      final report = await a.prepareRelayMove();
      expect(report.caughtUp, isTrue, reason: 'A was up to date as it left');
      await a.connect(otherRelayUrl);
      await a.syncNow();
      // Asked again while the new relay takes what the move sent, as
      // `RelaySession.clearOldRelay` does.
      var cleared = await a.clearOldRelay(oldUrl);
      final deadline = DateTime.now().add(patience);
      while (cleared.waiting > 0) {
        if (DateTime.now().isAfter(deadline)) {
          fail('the new relay never acknowledged everything');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        cleared = await a.clearOldRelay(oldUrl);
      }
      expect(cleared.deleted, 1);
      expect(cleared.account, isTrue);
      expect(cleared.shared, 0);

      // B, which has not moved, is told in words that do not send it to
      // delete its notes, and still has them.
      await _untilStatus(
        b.watchSync(),
        () => b.syncStatus,
        (s) => s.lastError?.contains('moved to another') ?? false,
        'B was never told the old relay let the notes go',
      );
      final bGroceries = await b.openNote(noteId);
      addTearDown(bGroceries.dispose);
      expect((await bGroceries.watch().first).items.map((i) => i.text), [
        'milk',
      ]);

      // And B moves after all, onto what A brought.
      await b.prepareRelayMove();
      await b.connect(otherRelayUrl);
      await b.syncNow();
      expect(b.syncStatus.lastError, isNull);
    });
  }, skip: skip);

  group('relay profiles', () {
    // Every relay has a profile of its own, and moving between them moves nothing. `relay_session_test.dart`
    // holds the order of a switch against fakes; this runs it with real
    // stores, real keys and two real relays, opened the way the app opens
    // them.
    late String base;
    late RelayProfiles profiles;

    setUp(() async {
      FlutterSecureStorage.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('easynotes-profiles');
      base = dir.path;
      addTearDown(() => dir.delete(recursive: true));
      profiles = RelayProfiles();
      await profiles.load();
    });

    Future<NoteLibrary> openIn(
      RelayProfile profile, {
      bool connect = true,
      bool allowEphemeral = true,
    }) => openProfileLibrary(base, profile, connect: connect);

    Future<(RelaySession, List<String>)> start(String relay) async {
      await profiles.select(relay);
      final library = await openIn(profiles.selected, connect: false);
      // A server profile is set up with its account before it connects
      // (ADR 0031). The phrase is returned because it exists only here.
      final phrase = await library.createAccount();
      await library.connect(relay);
      final session = RelaySession(
        profiles: profiles,
        library: library,
        profile: profiles.selected,
        open: openIn,
      );
      addTearDown(() => session.library.dispose());
      return (session, phrase);
    }

    Future<void> synced(NoteLibrary library, String complaint) => _untilStatus(
      library.watchSync(),
      () => library.syncStatus,
      (status) => status.state == SyncState.synced && status.pending == 0,
      complaint,
    );

    test(
      'local notes and their recovery identity survive moving to a relay',
      () async {
        final originalProfile = profiles.selected;
        final local = await openIn(originalProfile);
        final session = RelaySession(
          profiles: profiles,
          library: local,
          profile: originalProfile,
          open: openIn,
        );
        addTearDown(() => session.library.dispose());
        final phrase = await local.createAccount();
        final id = await local.createNote();
        final note = await local.openNote(id);
        await note.setTitle('Local groceries');
        await note.addItem('milk');
        await local.setPinned(id, true);
        await local.addTag(id, 'Home');
        final reminder = await local.createReminder(
          noteId: id,
          fireAt: DateTime.utc(2030, 1, 1),
          repeat: ReminderRepeat.never,
          timezone: 'UTC',
        );
        final photo = _png(8, 8, 3000);
        final attachment = await note.importAttachment('local.png', photo);
        await _until(
          note.watch(),
          (view) => view.attachments.any((a) => a.id == attachment.id),
          'the local attachment never became part of the note',
        );
        await note.dispose();

        await session.moveLocalToRelay(relayUrl);
        expect(session.library, same(local));
        expect(session.profile.id, originalProfile.id);
        await synced(local, 'the moved collection never reached the relay');

        // Recovery on another device proves the existing identity, metadata,
        // note keys and media made it to the relay together.
        final restored = await device(account: false);
        await restored.adoptAccount(phrase.join(' '));
        await restored.connect(relayUrl);
        await _untilNotes(
          restored.watchNotes(),
          (notes) => notes.any(
            (n) =>
                n.id == id && n.pinned && n.tags.any((t) => t.name == 'Home'),
          ),
          'the moved collection could not be recovered',
        );
        expect(
          restored.reminders.any((r) => r.id == reminder && r.noteId == id),
          isTrue,
        );
        final copy = await restored.openNote(id);
        addTearDown(copy.dispose);
        await _until(
          copy.watch(),
          (view) =>
              view.items.any((i) => i.text == 'milk') &&
              view.attachments.any((a) => a.id == attachment.id),
          'the note or attachment descriptor never arrived',
        );
        final deadline = DateTime.now().add(patience);
        while (await copy.readAttachment(attachment.id) == null) {
          if (DateTime.now().isAfter(deadline)) {
            fail('the moved attachment never arrived');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(await copy.readAttachment(attachment.id), photo);

        await session.switchTo(null);
        expect(session.profile.id, isNot(originalProfile.id));
        expect(session.library.notes, isEmpty);
        expect(session.library.hasAccount, isFalse);
        await session.switchTo(relayUrl);
        expect(session.library.notes.single.id, id);
        expect(session.library.hasAccount, isTrue);
        await session.library.dispose();
        final reloaded = RelayProfiles();
        await reloaded.load();
        final reopened = await openIn(reloaded.selected);
        addTearDown(reopened.dispose);
        expect(reopened.notes.single.id, id);
        expect(reopened.hasAccount, isTrue);
      },
    );

    test('a library with no account does not connect to a relay', () async {
      final local = await openIn(profiles.selected, connect: false);
      addTearDown(local.dispose);
      expect(local.hasAccount, isFalse);
      await expectLater(
        local.connect(relayUrl),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('Sync needs an account'),
          ),
        ),
      );
      expect(local.syncStatus.state, isNot(SyncState.synced));
    });

    test('switching relay and back keeps each relay\'s notes and account to '
        'itself', () async {
      final (session, phrase) = await start(relayUrl);
      final first = session.library;
      final groceriesId = await first.createNote();
      final groceries = await first.openNote(groceriesId);
      await groceries.setTitle('Groceries');
      await groceries.addItem('milk');
      await synced(first, 'the first relay never took the note');
      // Made just before the switch, with no wait for the relay: it has to
      // reach the first relay in the end, and only that one.
      await groceries.addItem('bread');
      await groceries.dispose();

      await session.connectNewServer(
        otherRelayUrl,
        moveNotes: false,
        setUpAccount: (library, _) async {
          await library.createAccount();
          return library.hasAccount;
        },
      );
      final second = session.library;
      expect(second, isNot(same(first)));
      expect(session.profile.url, otherRelayUrl);
      expect(second.notes, isEmpty);
      expect(second.hasAccount, isTrue);
      final hardwareId = await second.createNote();
      final hardware = await second.openNote(hardwareId);
      await hardware.setTitle('Hardware');
      await hardware.dispose();
      await synced(second, 'the second relay never took its own note');

      // The second relay was given nothing of the first profile's: the phrase
      // restores nothing there, not even the account.
      final stranger = await device(relay: otherRelayUrl, account: false);
      await stranger.adoptAccount(phrase.join(' '));
      await stranger.connect(otherRelayUrl);
      await synced(stranger, 'the stranger never caught up');
      expect(stranger.notes, isEmpty);

      await session.switchTo('$relayUrl/');
      final back = session.library;
      expect(session.profile.url, relayUrl);
      expect(back.hasAccount, isTrue);
      expect(back.notes.map((n) => n.id), [groceriesId]);
      await synced(back, 'the first profile never caught up after the switch');

      // And the first relay has all of it, the line made before the switch
      // included, and nothing of the second profile's.
      final restored = await device(account: false);
      await restored.adoptAccount(phrase.join(' '));
      await restored.connect(relayUrl);
      await _untilNotes(
        restored.watchNotes(),
        (notes) => notes.any((n) => n.id == groceriesId),
        'the first relay never gave the note back',
      );
      final copy = await restored.openNote(groceriesId);
      addTearDown(copy.dispose);
      await _until(
        copy.watch(),
        (view) => view.items.map((i) => i.text).toSet().containsAll({
          'milk',
          'bread',
        }),
        'the line made before the switch never reached the first relay',
      );
      expect(restored.notes.map((n) => n.id), isNot(contains(hardwareId)));
    });

    test('a collection moves into one of the same account already on the '
        'new relay, and the old one can then go (ADR 0040 §9)', () async {
      final (session, phrase) = await start(relayUrl);
      final old = session.profile;
      final first = session.library;
      final fromOld = await first.createNote();
      final oldNote = await first.openNote(fromOld);
      await oldNote.setTitle('From the old server');
      await oldNote.dispose();
      await synced(first, 'the old relay never took the note');

      // The same account, set up on the other relay as well, with a note of
      // its own: as after pairing or the twelve words there.
      final there = await profiles.prepare(otherRelayUrl);
      final thereLibrary = await openIn(there, connect: false);
      await thereLibrary.adoptAccount(phrase.join(' '));
      await thereLibrary.connect(otherRelayUrl);
      final alreadyThere = await thereLibrary.createNote();
      final thereNote = await thereLibrary.openNote(alreadyThere);
      await thereNote.setTitle('Already there');
      await thereNote.dispose();
      await synced(thereLibrary, 'the other relay never took its note');
      await thereLibrary.dispose();

      final report = await session.moveToRelay(otherRelayUrl);
      expect(report.merged, isTrue);
      expect(session.profile.id, there.id);
      final merged = session.library;
      expect(merged, isNot(same(first)));
      await _untilNotes(
        merged.watchNotes(),
        (notes) =>
            notes.any((n) => n.id == fromOld) &&
            notes.any((n) => n.id == alreadyThere),
        'the collection there never received the old one\'s note',
      );

      await session.removeCollection(old);
      expect(profiles.profiles.map((p) => p.id), isNot(contains(old.id)));
      expect(session.profile.id, there.id);
    });

    test('a restart opens the relay that was selected last', () async {
      final (session, _) = await start(relayUrl);
      final id = await session.library.createNote();
      await session.connectNewServer(
        otherRelayUrl,
        moveNotes: false,
        setUpAccount: (library, _) async {
          await library.createAccount();
          return library.hasAccount;
        },
      );
      await session.switchTo(relayUrl);
      await session.library.dispose();

      final relaunched = RelayProfiles();
      await relaunched.load();
      expect(relaunched.selected.url, relayUrl);
      final library = await openIn(relaunched.selected);
      addTearDown(library.dispose);
      expect(library.notes.map((n) => n.id), [id]);
    });

    test(
      'a library will not be connected to a relay that is not its own',
      () async {
        final (library, _) = await open();
        await synced(library, 'the device never reached its relay');
        await expectLater(
          library.connect(otherRelayUrl),
          throwsA(contains('belong to the relay at $relayUrl')),
        );
        // Refused without being disconnected, and its own relay, however it is
        // spelt, is still fine.
        expect(library.syncStatus.state, SyncState.synced);
        await library.connect('${relayUrl.replaceFirst('http', 'ws')}/');
        await synced(library, 'the device never reconnected to its own relay');
      },
    );
  }, skip: skip);

  group('verifying a relay before committing to one', () {
    test('a reachable relay answers the handshake', () async {
      final library = await device();
      await library.verifyRelay(relayUrl);
    });

    test('the access key is checked in the handshake, not later', () async {
      final library = await device();
      await expectLater(library.verifyRelay(gatedRelayUrl), throwsA(anything));
      await library.verifyRelay(gatedRelayUrl, access: _relayKey);
    });

    test('an address with no relay behind it fails', () async {
      final library = await device();
      await expectLater(
        library.verifyRelay('http://127.0.0.1:1'),
        throwsA(anything),
      );
    });
  }, skip: skip);

  group('a relay with an access key', () {
    test(
      'asks a device without the key for it, and syncs one with it',
      () async {
        final stranger = await device(relay: gatedRelayUrl);
        final note = await stranger.openNote(await stranger.createNote());
        addTearDown(note.dispose);
        await _untilStatus(
          stranger.watchSync(),
          () => stranger.syncStatus,
          (status) => status.lastError?.contains('access key') ?? false,
          'a device without the key was not told the relay needs one',
        );
        expect(stranger.syncStatus.state, isNot(SyncState.synced));

        // Given the key, the same device and the same notes connect.
        await stranger.connect(gatedRelayUrl, access: _relayKey);
        await _untilStatus(
          stranger.watchSync(),
          () => stranger.syncStatus,
          (status) => status.state == SyncState.synced && status.pending == 0,
          'the device never synced once it had the key',
        );
      },
    );

    test('lets two people who hold the key share a list by invite', () async {
      Future<RustNoteLibrary> person(String name) async {
        final library = await device(relay: gatedRelayUrl, access: _relayKey);
        await library.setProfileName(name);
        return library;
      }

      final owner = await person('Olga');
      final noteId = await owner.createNote();
      final invite = await owner.createInvite(noteId);
      final guest = await person('Anna');
      final waiting = await guest.requestJoin(invite.link);
      expect(await letIn(owner, invite), 'Anna');
      expect((await joined(guest, waiting.inviteId)).state, JoinState.joined);

      // Without the key the relay does not take an invite at all.
      final outsider = await device(relay: gatedRelayUrl);
      await outsider.setProfileName('Eve');
      await expectLater(
        outsider.createInvite(await outsider.createNote()),
        throwsA(contains('access key')),
      );
    });
  }, skip: skip);

  group('a relay with per-device access tokens', () {
    test('a token from the admin listener opens the relay, and a revoked one '
        'is refused with the access sentence', () async {
      final token = await _tokenCommand(
        relayPath!,
        tokenAdminAddr,
        _adminSecret,
        ['create'],
      );
      expect(isDeviceToken(token), isTrue, reason: 'got: $token');

      // The bridge reads `<id>.<secret>`, and the handshake claims it for
      // this device.
      final library = await device(relay: tokenRelayUrl, access: token);
      final note = await library.openNote(await library.createNote());
      addTearDown(note.dispose);
      await note.addItem('milk');
      await synced(note, 'the device with a token');

      // The same device, after its token is revoked, is refused at the next
      // handshake with the sentence the app shows for access it lacks.
      await library.disconnect();
      await _tokenCommand(relayPath, tokenAdminAddr, _adminSecret, [
        'revoke',
        token.split('.').first,
      ]);
      await library.connect(tokenRelayUrl, access: token);
      await _untilStatus(
        library.watchSync(),
        () => library.syncStatus,
        (status) =>
            status.lastError?.contains(
              'This sync server needs an access key',
            ) ??
            false,
        'a revoked token was not refused',
      );
    });
  }, skip: skip);

  group('sharing with another person by invite', () {
    /// A device that can share: an account, and a name.
    Future<RustNoteLibrary> person(String name) async {
      final library = await device();
      await library.setProfileName(name);
      return library;
    }

    /// An owner with a titled list, set up to share.
    Future<(RustNoteLibrary, NoteCore, String)> owned() async {
      final (owner, a) = await open();
      await owner.setProfileName('Olga');
      return (owner, a, owner.notes.single.id);
    }

    test(
      'a guest opens a link, is let in without asking, and the list arrives',
      () async {
        final (owner, a, noteId) = await owned();
        await a.setTitle('Groceries');
        await a.addItem('oat milk');

        final invite = await owner.createInvite(noteId);
        expect(invite.link, startsWith('easynotes://join#'));
        expect(owner.invitesFor(noteId).single.id, invite.id);

        // The link carries the note's key, sealed under its own secret, so the
        // guest opens the note at once. The request stays pending until the
        // owner's device answers it, because a decline has to reach this
        // device and take the note back again.
        final guest = await person('Anna');
        final waiting = await guest.requestJoin(invite.link);
        expect(waiting.name, 'Anna');
        expect(waiting.noteId, noteId);
        expect(guest.pendingJoins.single.inviteId, waiting.inviteId);
        expect(
          (await guest.checkJoin(waiting.inviteId)).state,
          JoinState.joined,
        );
        await _untilNotes(
          guest.watchNotes(),
          (notes) => notes.any((n) => n.id == noteId),
          'the link did not put the note on the guest device',
        );

        final b = await guest.openNote(noteId);
        addTearDown(b.dispose);
        await _until(
          b.watch(),
          (view) =>
              view.title == 'Groceries' &&
              view.items.map((i) => i.text).join(',') == 'oat milk',
          'the guest could not open the note from the link alone',
        );

        expect(await letIn(owner, invite), 'Anna');
        expect(owner.invitesFor(noteId), isEmpty);
        expect(owner.people(noteId).people.map((p) => p.name), [
          'Olga',
          'Anna',
        ]);
        expect(owner.people(noteId).canManage, isTrue);

        final check = await joined(guest, waiting.inviteId);
        expect(check.state, JoinState.joined);
        expect(check.noteId, noteId);
        expect(guest.pendingJoins, isEmpty);

        final people = guest.people(noteId);
        expect(people.canManage, isFalse);
        expect(people.people.where((p) => p.me).single.name, 'Anna');
        await _untilNotes(
          guest.watchNotes(),
          (notes) => notes.any(
            (n) =>
                n.id == noteId &&
                n.collaborators.map((c) => c.name).contains('Olga'),
          ),
          'the guest cannot find the note by the person who shared it',
        );

        // And it is a membership, not a copy: an edit goes back.
        await b.setChecked(b.current.items.single.id, true);
        await _until(
          a.watch(),
          (view) => view.items.single.checked,
          'the owner never saw the guest tick an item',
        );

        // Removed: the note leaves the guest's device, with one message, and
        // the owner carries on.
        final anna = owner.people(noteId).people.firstWhere((p) => !p.owner);
        await owner.removePerson(noteId, anna);
        await _untilNotes(
          guest.watchNotes(),
          (notes) => notes.every((n) => n.id != noteId),
          'the removed guest kept the note',
        );
        expect(guest.takeRemovals().single.title, 'Groceries');
        await a.setTitle('Groceries, just us');
        await _until(
          a.watch(),
          (view) => view.title == 'Groceries, just us',
          'the owner could not carry on',
        );
      },
    );

    test('a rename reaches the other person in both directions', () async {
      final (owner, a, noteId) = await owned();
      await a.setTitle('Groceries');
      final (guest, _) = await share(owner, noteId);

      // The owner renames. The guest's list must stop showing the name the
      // note was shared under.
      await owner.setProfileName('Olga K');
      await _untilNotes(
        guest.watchNotes(),
        (notes) => notes.any(
          (n) =>
              n.id == noteId && n.collaborators.any((c) => c.name == 'Olga K'),
        ),
        'the guest kept the name the note was shared under',
      );

      // And a guest cannot change the owner's package, so this way round has
      // to work through the note itself.
      await guest.setProfileName('Anna B');
      await _untilNotes(
        owner.watchNotes(),
        (notes) => notes.any(
          (n) =>
              n.id == noteId && n.collaborators.any((c) => c.name == 'Anna B'),
        ),
        'the owner kept the name the guest joined under',
      );

      // The sharing screen reads the same records as the list.
      expect(owner.people(noteId).people.map((p) => p.name), [
        'Olga K',
        'Anna B',
      ]);
    });

    test(
      'deleting an account purges the lists it owns: the guest keeps '
      'a copy that no longer syncs, and the device starts again empty',
      () async {
        final dir = await Directory.systemTemp.createTemp('easynotes-delete');
        final key = MasterKeyStore.newKey();
        var owner = await RustNoteLibrary.open(dir.path, key);
        addTearDown(() async {
          await owner.dispose();
          await dir.delete(recursive: true);
        });
        await owner.createAccount();
        await owner.connect(relayUrl);
        await owner.setProfileName('Olga');
        final noteId = await owner.createNote();
        final a = await owner.openNote(noteId);
        await a.setTitle('Groceries');
        await a.dispose();
        final (guest, b) = await share(owner, noteId);
        await _until(
          b.watch(),
          (view) => view.title == 'Groceries',
          'the guest never received the list',
        );

        await owner.deleteAccount();

        bool told(SyncStatus s) =>
            s.lastError?.contains('deleted by its owner') ?? false;
        if (!told(b.syncStatus)) {
          await _untilStatus(
            b.watchSync(),
            () => b.syncStatus,
            told,
            'the guest was never told the list was deleted',
          );
        }
        expect(b.current.title, 'Groceries', reason: 'the guest keeps a copy');
        expect(guest.notes.map((n) => n.id), contains(noteId));

        // Opened again, as the app does: a new, empty device.
        await owner.dispose();
        owner = await RustNoteLibrary.open(dir.path, key);
        expect(owner.hasAccount, isFalse);
        expect(owner.notes, isEmpty);
      },
    );

    test("a guest who deletes their account leaves the owner's People list "
        '(ADR 0034)', () async {
      final (owner, a, noteId) = await owned();
      await a.setTitle('Groceries');
      final (guest, b) = await share(owner, noteId);
      await _until(
        b.watch(),
        (view) => view.title == 'Groceries',
        'the guest never received the list',
      );
      final anna = owner
          .people(noteId)
          .people
          .firstWhere((person) => !person.owner);
      await b.dispose();

      await guest.deleteAccount();

      // The owner's engine receives the record and removes them. Polling
      // and syncing is what a screen that stays open does.
      final deadline = DateTime.now().add(patience);
      while (owner
          .people(noteId)
          .people
          .any((person) => person.member == anna.member)) {
        if (DateTime.now().isAfter(deadline)) {
          fail('the deleted guest stayed in the People list');
        }
        await owner.syncNow();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(owner.people(noteId).people.map((person) => person.owner), [true]);
    });

    test(
      "joining adds a note with its colour, and not the owner's labels",
      () async {
        // A label is one person's filing, kept in their account document; the
        // note everyone shares is not where it goes. A colour is in that note's
        // own document, though, so everyone on it sees the same shade. And a
        // guest who already has notes keeps them: a join adds, it does not
        // replace.
        final (owner, a, noteId) = await owned();
        await a.setTitle('Groceries');
        await owner.setColour(noteId, NoteColour.pink);
        await owner.addTag(noteId, 'errands');

        final guest = await person('Anna');
        final mine = await guest.openNote(await guest.createNote());
        addTearDown(mine.dispose);
        await mine.setTitle('Mine');

        final invite = await owner.createInvite(noteId);
        final waiting = await guest.requestJoin(invite.link);
        await letIn(owner, invite);
        expect((await joined(guest, waiting.inviteId)).state, JoinState.joined);

        final b = await guest.openNote(noteId);
        addTearDown(b.dispose);
        await _until(
          b.watch(),
          (view) => view.title == 'Groceries',
          'the guest never received the note',
        );
        expect(
          guest.notes.map((n) => n.title),
          containsAll(['Mine', 'Groceries']),
        );
        final shared = guest.notes.singleWhere((n) => n.id == noteId);
        expect(
          shared.colour,
          NoteColour.pink,
          reason: 'the note records the colour, so everyone sees the same one',
        );
        expect(
          shared.tags,
          isEmpty,
          reason: "one person's label reached another person's device",
        );
        expect(guest.tags, isEmpty);
      },
    );

    test('a link works once, for the first account that opens it', () async {
      final (owner, _, noteId) = await owned();
      final invite = await owner.createInvite(noteId);
      final first = await person('Anna');
      final waiting = await first.requestJoin(invite.link);

      // Claimed the moment Anna opened it, before the owner's device has
      // seen anything.
      final late = await person('Late');
      await expectLater(
        late.requestJoin(invite.link),
        throwsA(contains('already been used')),
      );
      // Anna opening it again is the same request, not a refusal.
      expect((await first.requestJoin(invite.link)).inviteId, waiting.inviteId);

      expect(await letIn(owner, invite), 'Anna');
      expect((await joined(first, waiting.inviteId)).state, JoinState.joined);
      expect(owner.people(noteId).people.map((p) => p.name), ['Olga', 'Anna']);
      await expectLater(
        late.requestJoin(invite.link),
        throwsA(contains('already been used')),
      );
    });

    test(
      'the dialog and the grid both see who joined, at once or after',
      () async {
        // The share dialog and the banners above the grid poll the same
        // invite on timers of their own. The check that lets someone in also
        // forgets the invite, so two at once used to answer the relay twice,
        // and one of them said there was no such invite instead of who joined.
        final (owner, _, noteId) = await owned();
        final invite = await owner.createInvite(noteId);
        final guest = await person('Anna');
        await guest.requestJoin(invite.link);
        final deadline = DateTime.now().add(patience);
        while (true) {
          final both = await Future.wait([
            owner.checkInvite(invite.id),
            owner.checkInvite(invite.id),
          ]);
          expect(both.last.joined, both.first.joined);
          if (both.first.joined != null) {
            expect(both.first.joined, 'Anna');
            break;
          }
          if (DateTime.now().isAfter(deadline)) fail('nobody was let in');
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        // And whichever asks after the join is done hears the same, rather
        // than that the invite it was showing does not exist.
        expect((await owner.checkInvite(invite.id)).joined, 'Anna');
        expect(owner.people(noteId).people.map((p) => p.name), [
          'Olga',
          'Anna',
        ]);
      },
    );

    test('a withdrawn link is gone, and stops reaching the note', () async {
      final (owner, a, noteId) = await owned();
      await a.setTitle('Groceries');
      final invite = await owner.createInvite(noteId);
      final guest = await person('Anna');
      final waiting = await guest.requestJoin(invite.link);
      final b = await guest.openNote(noteId);
      addTearDown(b.dispose);
      await _until(
        b.watch(),
        (view) => view.title == 'Groceries',
        'the guest could not read the note through the link',
      );

      await owner.withdrawInvite(invite.id);

      final check = await guest.checkJoin(waiting.inviteId);
      expect(check.state, JoinState.gone);
      expect(check.message, contains('does not exist'));
      expect(guest.pendingJoins, isEmpty);

      // The link handed the note's key over before anybody was let in, so
      // withdrawing it has to change that key: otherwise whoever opened it
      // goes on reading every later edit.
      await a.setTitle('Groceries, just us');
      // The rotation's snapshot is signed by the note's revocation key, but an
      // echo of it still counts as acknowledged, so the library-wide wait sees
      // the withdrawal and the edit settle instead of running out its 30
      // seconds with nothing left to send.
      await owner.syncNow();
      await synced(a, 'owner');
      // The rotated key can leave the guest waiting on a note it can no
      // longer read, so its sync finishing is not what this asserts: the
      // title not moving is.
      await guest.syncNow().timeout(
        const Duration(seconds: 5),
        onTimeout: () {},
      );
      expect(
        b.current.title,
        'Groceries',
        reason: 'a withdrawn link must not keep reading the note',
      );
    });

    test('sharing asks for a name once sync is set up', () async {
      // The account comes with the server (ADR 0031), so the only missing
      // piece a connected device can have is the name people see.
      final (owner, _) = await open();
      await expectLater(
        owner.createInvite(owner.notes.single.id),
        throwsA(contains('name')),
      );
      await owner.setProfileName('Olga');
      await owner.createInvite(owner.notes.single.id);
    });
  }, skip: skip);
}

Future<void> _untilNotes(
  Stream<List<NoteSummary>> lists,
  bool Function(List<NoteSummary>) ready,
  String complaint,
) async {
  try {
    await lists.firstWhere(ready).timeout(patience);
  } on TimeoutException {
    fail(complaint);
  }
}

/// The gated relay's access key: 32 bytes, base64url, as an operator would
/// generate one with `easynotes-relay access-key`.
final _relayKey = base64Url.encode(List<int>.filled(32, 7)).replaceAll('=', '');

/// The token relay's admin secret: 32 bytes, base64url, as an operator would
/// set it in `RELAY_ADMIN_SECRET`.
final _adminSecret = base64Url
    .encode(List<int>.filled(32, 11))
    .replaceAll('=', '');

/// Start a relay that takes per-device access tokens, with the private admin
/// listener the token commands use. Returns the process, the relay's address
/// and the admin listener's.
Future<(Process, String, String)> _startTokenRelay(
  String path,
  String secret,
) async {
  final started = await Process.start(
    path,
    const [],
    environment: {
      'RELAY_ADDR': '127.0.0.1:0',
      'RELAY_TOKENS': 'on',
      'RELAY_ADMIN_ADDR': '127.0.0.1:0',
      'RELAY_ADMIN_SECRET': secret,
      'RELAY_RATE_LIMIT': 'off',
      'RUST_LOG': 'easynotes_relay=info',
      'NO_COLOR': '1',
    },
  );
  final addresses = <String, String>{};
  final listening = Completer<void>();
  started.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .map(_plainLine)
      .listen((line) {
        final address = _addressIn(line);
        if (address == null) return;
        if (line.contains('relay listening')) addresses['relay'] = address;
        if (line.contains('admin listening')) addresses['admin'] = address;
        if (addresses.length == 2 && !listening.isCompleted) {
          listening.complete();
        }
      });
  started.stderr.drain<void>();
  await listening.future.timeout(patience);
  return (started, 'http://${addresses['relay']}', addresses['admin']!);
}

/// Run `easynotes-relay token ...` against the suite's token relay, and return
/// what it printed. `token create` prints the `<id>.<secret>` to hand over.
Future<String> _tokenCommand(
  String path,
  String adminAddr,
  String secret,
  List<String> args,
) async {
  final result = await Process.run(
    path,
    ['token', ...args],
    environment: {'RELAY_ADMIN_ADDR': adminAddr, 'RELAY_ADMIN_SECRET': secret},
  );
  if (result.exitCode != 0) {
    fail('easynotes-relay token ${args.first} failed: ${result.stderr}');
  }
  return (result.stdout as String).trim();
}

/// Start a relay on a port the OS picks, and return it with its address.
///
/// Port 0: the OS picks, the relay logs what it got, and tests can run in
/// parallel without fighting over a port.
/// [access] makes it a relay that lets in only holders of that key.
Future<(Process, String)> _startRelay(String path, {String? access}) async {
  final started = await Process.start(
    path,
    const [],
    environment: {
      'RELAY_ADDR': '127.0.0.1:0',
      'RELAY_ACCESS_KEYS': access ?? 'open',
      // Every device here is 127.0.0.1, and a public relay's per-address
      // limits are sized for one person, not for a whole suite of them.
      'RELAY_RATE_LIMIT': 'off',
      'RUST_LOG': 'easynotes_relay=info',
      'NO_COLOR': '1',
    },
  );
  return (started, 'http://${await _listeningAddress(started)}');
}

/// The address the relay logged. Reading it beats guessing a port, and lets the
/// OS pick one so tests never collide.
Future<String> _listeningAddress(Process relay) async {
  // Read to the end, not to the line wanted: a pipe nobody reads fills up, and
  // then the relay blocks on its next log line with every test still waiting.
  final listening = Completer<String>();
  relay.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      // The log is decorated for a terminal; strip that before matching.
      .map(_plainLine)
      .listen((l) {
        if (!listening.isCompleted && l.contains('relay listening')) {
          listening.complete(l);
        }
      });
  relay.stderr.drain<void>();
  final line = await listening.future.timeout(patience);
  final addr = _addressIn(line);
  if (addr == null) {
    throw StateError('could not read the relay address from: $line');
  }
  return addr;
}

/// A relay log line without the terminal's colour codes.
String _plainLine(String line) =>
    line.replaceAll(RegExp(r'\x1B\[[0-9;]*m'), '');

/// The `addr=` a relay log line carries, if it carries one.
String? _addressIn(String line) =>
    RegExp(r'addr=([\d.]+:\d+)').firstMatch(line)?.group(1);

Future<void> _until(
  Stream<NoteView> views,
  bool Function(NoteView) ready,
  String complaint,
) async {
  try {
    await views.firstWhere(ready).timeout(patience);
  } on TimeoutException {
    fail(complaint);
  }
}

Future<void> _untilStatus(
  Stream<SyncStatus> statuses,
  SyncStatus Function() current,
  bool Function(SyncStatus) ready,
  String complaint,
) async {
  try {
    await statuses.firstWhere(ready).timeout(patience);
  } on TimeoutException {
    fail('$complaint (last status: ${current()})');
  }
}

/// A PNG header claiming [w] × [h], then filler to [len] bytes. Nothing on
/// this path decodes pixels, so a header is all a picture has to be.
Uint8List _png(int w, int h, int len) {
  final bytes = Uint8List(len);
  const head = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D];
  bytes.setAll(0, [...head, ...ascii.encode('IHDR')]);
  final data = ByteData.sublistView(bytes);
  data.setUint32(16, w);
  data.setUint32(20, h);
  for (var i = 24; i < len; i++) {
    bytes[i] = (i * 13) % 251;
  }
  return bytes;
}
