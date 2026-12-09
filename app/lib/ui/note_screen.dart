/// One note, opened from the note list: a body of text, a checklist, or — when a
/// merge has left content on both sides — both.
///
/// Keep-ish enough to be recognisable; ugly is fine. What is *not* negotiable is
/// where the state comes from. The note content comes from [NoteView], and its
/// personal appearance and placement come from the library's note list. No
/// widget here holds a copy of either, and no gesture edits a local snapshot —
/// each action goes to the core or library and the screen waits for its stream.
///
/// That matters beyond tidiness: it is why a remote edit arriving from the relay
/// takes exactly the same path through the UI as a local one, and therefore why
/// the two-device case cannot drift from the one-device case.
library;

import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/attachment_files.dart';
import '../core/audio_playback.dart';
import '../core/app_visibility.dart';
import '../core/content_interchange.dart';
import '../core/content_sharing.dart';
import '../core/note_core.dart';
import '../core/note_library.dart';
import '../core/note_view.dart';
import 'attachments.dart';
import 'collaborator_stack.dart';
import 'invites.dart';
import 'live_text.dart';
import 'note_appearance.dart';
import 'storage_banner.dart';

class NoteScreen extends StatefulWidget {
  const NoteScreen({
    super.key,
    required this.core,
    required this.storage,
    required this.noteId,
    required this.invites,
    this.autofocusBody = false,
    this.seedBlankItem = true,
    this.library,
    this.onLabels,
    this.onReminders,
    this.files = const DeviceAttachmentFiles(),
    this.relayUrl,
    this.relayAccess,
  });

  final NoteCore core;

  /// The relay this note lives on, when this device has one. Invites made here
  /// carry it, so a guest needs no second link.
  final String? relayUrl;

  /// That relay's access key, when it has one.
  final String? relayAccess;

  /// Where attachments are picked from and saved to.
  final AttachmentFiles files;

  /// Which note this is, for the invite made from here.
  final String noteId;

  /// How this note is shared with another person. The device's, like
  /// [storage], because an invite lives on the relay the device talks to.
  final Invites invites;

  /// Put the cursor in the body when opening a freshly created text note.
  final bool autofocusBody;

  /// Whether an empty checklist gets one blank item to type into when it
  /// opens. Off for a note that was just joined: its items are on the relay and
  /// on their way, and a blank made here would sync out to everyone on it.
  final bool seedBlankItem;

  /// The note's personal placement and appearance controls. Optional for small
  /// isolated screen previews; the app supplies it when opening a note.
  final NoteLibrary? library;
  final Future<void> Function()? onLabels;
  final Future<void> Function()? onReminders;

  /// Whether the device is keeping what is typed here.
  ///
  /// The device's question rather than this note's, which is why it comes from
  /// beside the core rather than out of it — but this is the screen a person is
  /// typing into, so it is where the answer matters most. Required rather than
  /// optional: a screen that quietly did not show it would be exactly the bug
  /// this is for.
  final StorageHealth storage;

  @override
  State<NoteScreen> createState() => _NoteScreenState();
}

class _NoteScreenState extends State<NoteScreen> {
  final Map<String, GlobalKey<_ItemRowState>> _itemRowKeys = {};
  final Map<String, FocusNode> _itemFocusNodes = {};
  final Set<String> _newBlankItems = {};

  /// Items Enter has made that the core has not answered for yet. Each is
  /// drawn at once with the keyboard in it, under a stand-in ID; see
  /// [_insertItemAfter].
  final List<_PendingItem> _pending = [];

  /// The stand-in IDs of rows made by splitting a line, whose caret starts in
  /// front of the words they were given.
  final Set<String> _splitRows = {};
  int _pendingCount = 0;

  /// Every stand-in ID the core has since answered for, and with what.
  final Map<String, String> _answered = {};

  /// The other way round: the stand-in a real item's row was first drawn
  /// under, which its text field keeps as its key. A new key would be a new
  /// field, and a new field is the keyboard moving.
  final Map<String, String> _standInFor = {};
  int _pendingItemWrites = 0;
  Completer<void>? _itemWritesDone;

  /// A drop the core's view does not show yet. The list draws it at once, as
  /// [ReorderableListView] expects: drawn from the old view, the row snapped
  /// back to where it was picked up and then jumped to where it was dropped.
  _Drop? _drop;
  bool _allowPop = false;
  bool _waitingToPop = false;

  /// Read once from the person's setting, then written back on every tap, so
  /// the next note (on any of their devices) opens the way this one was left.
  late bool _crossedOffExpanded = widget.library?.tickedShown ?? false;

  /// The section headings folded on **this device**, read from the note's local
  /// row when it opens. Folding is how one person is reading one list, not a
  /// fact about it, so it is not in the note and not in the account document
  /// either ([ADR 0037]).
  Set<String> _folded = const {};

  /// The blank row somebody is about to type in, and the lines this note offers
  /// back for it. Asked for when a blank row takes focus and dropped as soon as
  /// anything is typed, so the strip is only ever beside an empty row.
  String? _focusedBlank;
  List<String> _suggestions = const [];
  bool _deletionPopScheduled = false;

  /// How long the app bar's stack of people may go without asking the core
  /// again. A person can be let in while this note stays open, and nothing on
  /// this screen's streams fires for that: the note's access package changes,
  /// not its content. Local and cheap, so a slow tick is enough.
  static const Duration _peopleRefresh = Duration(seconds: 20);

  /// Everybody on this note, as the sharing screen lists them, for the app
  /// bar's stack of initials (see [CollaboratorStack]).
  People _people = const People(canManage: false);
  Timer? _peoplePoll;

  late final Stream<List<NoteSummary>>? _noteSummaries = widget.library
      ?.watchNotes();
  late final List<NoteSummary>? _initialSummaries = widget.library?.notes;
  late final Stream<NoteView> _noteViewStream = widget.core
      .watch()
      .asBroadcastStream();

  // -- attachments ----------------------------------------------------------

  /// This device's imports into the note that are not in it yet, as the core
  /// last said. Asked again whenever the note or a transfer changes, which is
  /// when one can have been published.
  List<AttachmentView> _pendingAttachments = const [];

  /// Files chosen and still being prepared: read, previewed and sealed. Shown
  /// at once, so a large file is not a silence.
  final List<String> _preparing = [];

  /// The transfers that concern this note.
  List<AttachmentTransfer> _transfers = const [];
  StreamSubscription<List<AttachmentTransfer>>? _transferWatch;
  StreamSubscription<NoteView>? _viewWatch;
  AudioPlayer? _audioPlayer;
  Future<void> Function()? _releasePlayback;
  StreamSubscription<PlayerState>? _playerStateWatch;
  StreamSubscription<Duration>? _playerPositionWatch;
  StreamSubscription<Duration?>? _playerDurationWatch;
  StreamSubscription<void>? _playerCompleteWatch;
  String? _playingAttachment;
  String? _loadingAttachment;
  String? _playbackUnavailableAttachment;
  Duration _playbackPosition = Duration.zero;
  Duration? _playbackDuration;
  bool _playbackIsPlaying = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.seedBlankItem) unawaited(_startEmptyChecklist());
    });
    _viewWatch = _noteViewStream.listen((note) {
      _settleDrop(note);
      _refreshPending();
      // The strip is for an empty row. The first letter typed is the answer to
      // it, and the row it belonged to is no longer blank.
      final blank = _focusedBlank;
      if (blank != null &&
          note.items.any(
            (item) => item.id == blank && item.text.trim().isNotEmpty,
          )) {
        setState(() {
          _focusedBlank = null;
          _suggestions = const [];
        });
      }
      final id = _playingAttachment;
      if (id != null && !note.attachments.any((a) => a.id == id)) {
        unawaited(_stopPlayback());
      }
    });
    _transferWatch = widget.library?.watchTransfers().listen((transfers) {
      if (!mounted) return;
      setState(
        () => _transfers = [
          for (final t in transfers)
            if (t.note == widget.noteId) t,
        ],
      );
      _refreshPending();
    });
    _people = _readPeople() ?? _people;
    unawaited(_loadFolded());
    appIsForeground.addListener(_onForeground);
    _peoplePoll = Timer.periodic(_peopleRefresh, (_) {
      if (appIsForeground.value) _loadPeople();
    });
  }

  /// The sharing screen's answer for this note, or null when this device cannot
  /// be asked about it yet.
  People? _readPeople() {
    try {
      return widget.invites.people(widget.noteId);
    } catch (_) {
      return null;
    }
  }

  void _loadPeople() {
    final people = _readPeople();
    if (people == null || !mounted || people == _people) return;
    setState(() => _people = people);
  }

  void _onForeground() {
    if (appIsForeground.value) {
      _loadPeople();
    } else {
      // The title commits on focus loss, and the system may reclaim the app
      // before anything here is popped. Losing focus is what saves it; any
      // other field losing it in the same round trip is deliberate.
      FocusManager.instance.primaryFocus?.unfocus();
      // Now rather than next microtask, so the title is written before
      // setForeground's flush.
      FocusManager.instance.applyFocusChangesIfNeeded();
    }
  }

  Future<void> _refreshPending() async {
    try {
      final pending = await widget.core.pendingAttachments();
      if (!mounted) return;
      if (!listEquals(pending, _pendingAttachments)) {
        setState(() => _pendingAttachments = pending);
      }
      final id = _playingAttachment;
      if (id != null &&
          !widget.core.current.attachments.any((a) => a.id == id) &&
          !pending.any((a) => a.id == id)) {
        unawaited(_stopPlayback());
      }
    } on Object {
      // The note has gone or the library closed; the screen is leaving.
    }
  }

  void _say(String message) => ScaffoldMessenger.maybeOf(
    context,
  )?.showSnackBar(SnackBar(content: Text(message)));

  Future<void> _addAttachment() async {
    final choice = await showModalBottomSheet<AttachmentKind>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              key: const Key('attach-images'),
              leading: const Icon(Icons.image_outlined),
              title: const Text('Choose images'),
              onTap: () => Navigator.of(context).pop(AttachmentKind.image),
            ),
            ListTile(
              key: const Key('attach-audio'),
              leading: const Icon(Icons.audiotrack_outlined),
              title: const Text('Audio file'),
              onTap: () => Navigator.of(context).pop(AttachmentKind.audio),
            ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    final List<PickedFile> picked;
    try {
      picked = choice == AttachmentKind.image
          ? await widget.files.pickImages()
          : await widget.files.pickAudio();
    } on Object catch (e) {
      if (mounted) _say('Couldn\'t open the file picker: $e');
      return;
    }
    // One at a time, in the order chosen, so the gallery keeps that order.
    for (final file in picked) {
      if (!mounted) return;
      setState(() => _preparing.add(file.name));
      try {
        await _import(file, image: choice == AttachmentKind.image);
      } on Object catch (e) {
        if (mounted) _say('Couldn\'t add ${file.name}: ${_reason(e)}');
      } finally {
        if (mounted) setState(() => _preparing.remove(file.name));
      }
      await _refreshPending();
    }
  }

  Future<void> _import(PickedFile file, {required bool image}) async {
    final bytes = file.bytes;
    if (bytes != null) {
      final thumbnail = image ? await widget.files.thumbnail(bytes) : null;
      await widget.core.importAttachment(
        file.name,
        bytes,
        thumbnail: thumbnail,
      );
    } else {
      await widget.core.importAttachmentFile(file.path!, file.name);
    }
  }

  /// The core's words, without the bridge's wrapping around them.
  static String _reason(Object e) {
    final text = '$e';
    const prefix = 'AnyhowException(';
    if (text.startsWith(prefix) && text.endsWith(')')) {
      return text.substring(prefix.length, text.length - 1);
    }
    return text;
  }

  void _retryTransfers() => widget.library?.retryTransfers();

  Future<void> _openImage(List<AttachmentView> images, int index) =>
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => AttachmentViewer(
            images: widget.core.watch().map(
              (note) => _attachments(note, AttachmentKind.image),
            ),
            initialImages: images,
            initial: index,
            read: widget.core.readAttachment,
            onAction: _attachmentAction,
          ),
        ),
      );

  Future<void> _attachmentAction(
    AttachmentView attachment,
    AttachmentAction action,
  ) async {
    switch (action) {
      case AttachmentAction.saveCopy:
        final bytes = await widget.core.readAttachment(attachment.id);
        if (!mounted) return;
        if (bytes == null) {
          _say('This file is still downloading. Try again when it is here.');
          return;
        }
        try {
          await widget.files.save(attachment.name, attachment.mime, bytes);
        } on Object catch (e) {
          if (mounted) _say('Couldn\'t save a copy: ${_reason(e)}');
        }
      case AttachmentAction.describe:
        final description = await showDialog<String>(
          context: context,
          builder: (context) =>
              _DescribeDialog(initial: attachment.description),
        );
        if (description == null) return;
        await widget.core.describeAttachment(attachment.id, description);
      case AttachmentAction.moveEarlier || AttachmentAction.moveLater:
        await _move(
          attachment,
          earlier: action == AttachmentAction.moveEarlier,
        );
      case AttachmentAction.remove:
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Remove attachment?'),
            content: Text(
              attachment.pending
                  ? 'It has not been shared yet, so only this device has it.'
                  : 'Remove this attachment for everyone on this note? The '
                        'file you added it from stays where it is.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
              TextButton(
                key: const Key('confirm-remove-attachment'),
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Remove'),
              ),
            ],
          ),
        );
        if (confirmed != true) return;
        await widget.core.removeAttachment(attachment.id);
        await _refreshPending();
    }
  }

  /// Move an attachment past its neighbour of the same kind. The core counts
  /// every attachment, pictures and sound files together, so the neighbour's
  /// place among all of them is the index it is asked for: before the one
  /// earlier, or — once this one is out of the way — where the later one was.
  Future<void> _move(AttachmentView attachment, {required bool earlier}) async {
    final all = widget.core.current.attachments;
    final same = [
      for (final a in all)
        if (a.kind == attachment.kind) a,
    ];
    final at = same.indexWhere((a) => a.id == attachment.id);
    final neighbour = earlier ? at - 1 : at + 1;
    if (at < 0 || neighbour < 0 || neighbour >= same.length) return;
    final target = all.indexWhere((a) => a.id == same[neighbour].id);
    await widget.core.moveAttachment(attachment.id, target);
  }

  List<AttachmentView> _attachments(NoteView note, AttachmentKind kind) => [
    for (final a in note.attachments)
      if (a.kind == kind) a,
    for (final a in _pendingAttachments)
      if (a.kind == kind) a,
  ];

  Widget _audioRows(NoteView note) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final (i, audio) in _attachments(note, AttachmentKind.audio).indexed)
        AttachmentAudioRow(
          audio: audio,
          canMoveEarlier: i > 0,
          canMoveLater:
              i <
              note.attachments
                      .where((a) => a.kind == AttachmentKind.audio)
                      .length -
                  1,
          transfers: _transfers,
          playing: _playingAttachment == audio.id && _playbackIsPlaying,
          canSeek: _playingAttachment == audio.id && _loadingAttachment == null,
          loading: _loadingAttachment == audio.id,
          position: _playingAttachment == audio.id
              ? _playbackPosition
              : Duration.zero,
          duration: _playingAttachment == audio.id ? _playbackDuration : null,
          onTogglePlayback: () => _togglePlayback(audio),
          onSeek: (position) => _seekPlayback(audio, position),
          playbackUnavailable: _playbackUnavailableAttachment == audio.id,
          onAction: (action) => _attachmentAction(audio, action),
          onRetry: _retryTransfers,
        ),
    ],
  );

  void _ensureAudioPlayer() {
    if (_audioPlayer != null) return;
    final player = AudioPlayer();
    _audioPlayer = player;
    _playerStateWatch = player.onPlayerStateChanged.listen((state) {
      if (!mounted) return;
      setState(() {
        _playbackIsPlaying = state == PlayerState.playing;
        if (state == PlayerState.playing) _loadingAttachment = null;
      });
    });
    _playerPositionWatch = player.onPositionChanged.listen((position) {
      if (mounted) setState(() => _playbackPosition = position);
    });
    _playerDurationWatch = player.onDurationChanged.listen((duration) {
      if (mounted) setState(() => _playbackDuration = duration);
    });
    _playerCompleteWatch = player.onPlayerComplete.listen((_) {
      if (!mounted) return;
      setState(() {
        _playingAttachment = null;
        _loadingAttachment = null;
        _playbackIsPlaying = false;
        _playbackPosition = Duration.zero;
      });
    });
  }

  Future<void> _togglePlayback(AttachmentView audio) async {
    _ensureAudioPlayer();
    final player = _audioPlayer!;
    try {
      if (_playingAttachment == audio.id && _loadingAttachment == null) {
        if (player.state == PlayerState.playing) {
          await player.pause();
        } else {
          await player.resume();
        }
        return;
      }
      setState(() {
        _loadingAttachment = audio.id;
        _playingAttachment = null;
        _playbackIsPlaying = false;
        _playbackUnavailableAttachment = null;
        _playbackPosition = Duration.zero;
        _playbackDuration = Duration(milliseconds: audio.durationMs ?? 0);
      });
      await player.stop();
      await _releasePlayback?.call();
      _releasePlayback = null;
      final bytes = await widget.core.readAttachment(audio.id);
      if (!mounted) return;
      if (bytes == null) {
        setState(() => _loadingAttachment = null);
        _say('This audio is still downloading. Try again when it is here.');
        return;
      }
      setState(() {
        _playingAttachment = audio.id;
        _loadingAttachment = audio.id;
        _playbackIsPlaying = false;
      });
      final prepared = await prepareAudio(bytes, audio.mime);
      _releasePlayback = prepared.dispose;
      await player.play(prepared.source);
      if (mounted && _loadingAttachment == audio.id) {
        setState(() => _loadingAttachment = null);
      }
    } on Object catch (e) {
      await _releasePlayback?.call();
      _releasePlayback = null;
      if (!mounted) return;
      setState(() {
        _playingAttachment = null;
        _loadingAttachment = null;
        _playbackIsPlaying = false;
        _playbackUnavailableAttachment = audio.id;
      });
      _say('Couldn\'t play this audio on this device: ${_reason(e)}');
    }
  }

  Future<void> _seekPlayback(AttachmentView audio, Duration position) async {
    if (_playingAttachment != audio.id || _audioPlayer == null) return;
    setState(() => _playbackPosition = position);
    try {
      await _audioPlayer!.seek(position);
    } on Object catch (e) {
      if (mounted) _say('Couldn\'t seek this audio: ${_reason(e)}');
    }
  }

  Future<void> _stopPlayback() async {
    final player = _audioPlayer;
    if (player == null) return;
    if (mounted) {
      setState(() {
        _playingAttachment = null;
        _loadingAttachment = null;
        _playbackIsPlaying = false;
        _playbackPosition = Duration.zero;
      });
    }
    try {
      await player.stop();
    } on Object {
      // The note may be closing while its platform player is stopping.
    }
    await _releasePlayback?.call();
    _releasePlayback = null;
  }

  @override
  void dispose() {
    unawaited(_viewWatch?.cancel());
    unawaited(_transferWatch?.cancel());
    unawaited(_playerStateWatch?.cancel());
    unawaited(_playerPositionWatch?.cancel());
    unawaited(_playerDurationWatch?.cancel());
    unawaited(_playerCompleteWatch?.cancel());
    _peoplePoll?.cancel();
    appIsForeground.removeListener(_onForeground);
    unawaited(_releasePlayback?.call());
    if (_audioPlayer case final player?) unawaited(player.dispose());
    // A set: an item Enter made is under its stand-in ID and its own.
    for (final focus in _itemFocusNodes.values.toSet()) {
      focus.dispose();
    }
    super.dispose();
  }

  void _toggleCrossedOff() {
    setState(() => _crossedOffExpanded = !_crossedOffExpanded);
    // A setting that failed to save costs nothing but the next note opening
    // folded; not worth interrupting someone ticking off their shopping.
    unawaited(
      widget.library?.setTickedShown(_crossedOffExpanded).catchError((_) {}),
    );
  }

  // -- sections ------------------------------------------------------------

  /// The headings this device folded away, as the note's local row last said.
  ///
  /// A failure is nothing to interrupt anyone over: the list draws open, which
  /// is what a note that has never been folded looks like.
  Future<void> _loadFolded() async {
    try {
      final folded = await widget.core.collapsed();
      if (mounted) setState(() => _folded = folded);
    } catch (_) {
      // Drawing open is the answer to a row that cannot be read.
    }
  }

  void _toggleFold(String heading) {
    final folded = !_folded.contains(heading);
    setState(() {
      _folded = folded
          ? {..._folded, heading}
          : ({..._folded}..remove(heading));
    });
    unawaited(widget.core.setCollapsed(heading, folded).catchError((_) {}));
  }

  /// Make [item] a heading, or take that back. The row keeps its text and its
  /// place either way; the rows under it simply follow it, or join the section
  /// above.
  Future<void> _setHeading(ItemView item, bool heading) async {
    try {
      await widget.core.setHeading(item.id, heading);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text("That section couldn't be changed.")),
      );
    }
  }

  // -- what this person adds over and over ---------------------------------

  /// A row took or lost the caret. Only an empty row asks for suggestions: a
  /// half-typed line is not what the strip is for.
  void _onRowFocus(ItemView item, bool focused) {
    if (!focused) {
      if (_focusedBlank == item.id) {
        setState(() {
          _focusedBlank = null;
          _suggestions = const [];
        });
      }
      return;
    }
    final blank = item.text.trim().isEmpty ? item.id : null;
    setState(() {
      _focusedBlank = blank;
      _suggestions = const [];
    });
    if (blank != null) unawaited(_refreshSuggestions());
  }

  Future<void> _refreshSuggestions() async {
    final blank = _focusedBlank;
    if (blank == null) return;
    try {
      final lines = await widget.core.suggestions('', limit: 4);
      if (!mounted || _focusedBlank != blank) return;
      setState(() => _suggestions = lines);
    } catch (_) {
      // Suggestions are a convenience; a note that cannot read its history is
      // a note with no suggestions, not a note with a problem.
    }
  }

  /// Fill the blank row with one of the offered lines, and open the next one.
  ///
  /// The row is filled rather than a second row added, so the list ends up with
  /// exactly what was asked for and the caret stays where the next thing goes.
  Future<void> _acceptSuggestion(String text) async {
    final blank = _focusedBlank;
    if (blank == null) return;
    await widget.core.setItemText(blank, text);
    await widget.core.rememberItem(text);
    if (!mounted) return;
    setState(() {
      _focusedBlank = null;
      _suggestions = const [];
    });
    await _addListEntry();
  }

  /// A row was left with [text] in it. This is where a line is remembered, and
  /// where a `# ` at the start turns the row into a section heading.
  ///
  /// Committing is the only moment the core can be told about: an item is made
  /// blank and typed into a keystroke at a time, so nothing below this can tell
  /// a finished line from a half-typed one.
  Future<void> _itemCommitted(ItemView item, String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    if (trimmed.startsWith('# ')) {
      final rest = trimmed.substring(2).trim();
      if (rest.isEmpty) return;
      // As an edit, not a write: a partner who typed in the same line while
      // this was being typed keeps their words.
      await widget.core.editItemText(item.id, text, rest);
      await widget.core.setHeading(item.id, true);
      return;
    }
    await widget.core.rememberItem(trimmed);
  }

  FocusNode _focusForItem(String id) =>
      _itemFocusNodes.putIfAbsent(id, FocusNode.new);

  void _itemWriteStateChanged(bool writing) {
    if (writing) {
      if (_pendingItemWrites == 0) _itemWritesDone = Completer<void>();
      _pendingItemWrites++;
    } else {
      _pendingItemWrites--;
      if (_pendingItemWrites == 0) _itemWritesDone?.complete();
    }
    if (mounted) setState(() {});
  }

  Future<void> _popAfterItemWrites() async {
    if (_waitingToPop) return;
    _waitingToPop = true;
    while (_pendingItemWrites > 0) {
      await _itemWritesDone?.future;
    }
    if (!mounted) return;
    try {
      for (final id in _newBlankItems.toList()) {
        final item = widget.core.current.items
            .where((item) => item.id == id)
            .firstOrNull;
        if (item != null && item.text.trim().isEmpty) {
          await widget.core.dropIfBlank(id);
          _itemRowKeys.remove(id);
        }
      }
    } catch (_) {
      // The note left while this screen was being closed: there is nothing
      // left to tidy, and the pop still has to happen.
    }
    _newBlankItems.clear();
    setState(() => _allowPop = true);
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) Navigator.of(context).pop();
  }

  /// Seed only on opening a checklist or switching to it. An empty view after
  /// someone deletes the last item must stay empty, including on stream updates.
  Future<void> _startEmptyChecklist() async {
    final note = widget.core.current;
    if (note.kind == NoteKind.checklist && note.items.isEmpty) {
      await _addListEntry();
    }
  }

  Future<void> _toggleKind() async {
    final kind = widget.core.current.kind == NoteKind.text
        ? NoteKind.checklist
        : NoteKind.text;
    await widget.core.setKind(kind);
    if (mounted && kind == NoteKind.checklist) await _startEmptyChecklist();
  }

  Future<void> _addListEntry() async {
    _itemWriteStateChanged(true);
    try {
      // Appended, and left there: the end of the note is the last open row
      // drawn. Crossed-off items keep their place in the order and are drawn
      // in their own block, so there is nothing to skip past — moving the new
      // row to the first of them put it in the middle of the list.
      final id = await widget.core.addItem('');
      _newBlankItems.add(id);
      if (mounted) _focusForItem(id).requestFocus();
    } finally {
      _itemWriteStateChanged(false);
    }
  }

  /// Share: the first time, set up an account and a name, then straight on
  /// to the people on this note and the links that add more.
  Future<void> _share() async {
    if (!await ensureSharingSetUp(context, widget.invites) || !mounted) return;
    await showCollaborators(
      context,
      invites: widget.invites,
      noteId: widget.noteId,
      relayUrl: widget.relayUrl,
      relayAccess: widget.relayAccess,
    );
    if (!mounted) return;
    // Somebody may have been let in while that screen was open. Its own poll
    // tick is the one that approves them, so the answer is current now.
    _loadPeople();
  }

  /// Share, or — once anybody else is on the note — the people who are, as a
  /// stack of initials that leads to the same screen.
  Widget _shareAction(Color? tint) {
    final people = _people;
    return IconButton(
      key: const Key('share-button'),
      tooltip: 'Share',
      onPressed: _share,
      icon: CollaboratorStack.entriesFor(people).isEmpty
          ? const Icon(Icons.person_add_outlined)
          : CollaboratorStack(
              people: people,
              ringColor: tint ?? Theme.of(context).colorScheme.surface,
            ),
    );
  }

  Future<void> _shareContent(NoteView note) => showDialog<void>(
    context: context,
    builder: (context) => _ContentShareDialog(
      text: contentForSharing(note),
      format: note.kind == NoteKind.text ? 'text' : 'checklist',
    ),
  );

  _ItemRow _row(
    ItemView item, {
    required int rev,
    int? reorderIndex,
    Future<void> Function()? onSubmitted,
    _Split? onSplit,
  }) => _ItemRow(
    key: _itemRowKeys.putIfAbsent(
      item.id,
      () => GlobalKey<_ItemRowState>(debugLabel: 'item:${item.id}'),
    ),
    item: item,
    rev: rev,
    fieldId: _standInFor[item.id] ?? item.id,
    focusNode: _focusForItem(item.id),
    reorderIndex: reorderIndex,
    onChecked: (v) async =>
        widget.core.setChecked(await _resolve(item.id), v ?? false),
    onTextChanged: (from, to) async =>
        widget.core.editItemText(await _resolve(item.id), from, to),
    onWriteStateChanged: _itemWriteStateChanged,
    onDelete: () async => _removeItem(await _resolve(item.id)),
    onSettled: widget.library?.sendHeldEdits,
    onFocusChanged: (focused) => _onRowFocus(item, focused),
    onCommit: (text) => _itemCommitted(item, text),
    onBackspaceEmpty: () async {
      final id = await _resolve(item.id);
      final items = widget.core.current.items;
      final index = items.indexWhere((candidate) => candidate.id == id);
      final previous = index > 0 ? items[index - 1] : null;
      await _removeItem(id);
      if (previous != null && mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focusForItem(previous.id).requestFocus();
        });
      }
    },
    onSubmitted: onSubmitted,
    onSplit: onSplit,
    // A row Enter made from the middle of a line starts with the words that
    // were right of the caret, and the caret goes in front of them.
    caretAtStart: _splitRows.contains(_standInFor[item.id] ?? item.id),
  );

  Future<void> _removeItem(String id) async {
    await widget.core.removeItem(id);
    _newBlankItems.remove(id);
    // Keep the detached node until this note closes; disposing it here can
    // race the stream rebuild that unmounts its row.
    _itemRowKeys.remove(id);
  }

  /// The core's ID for a row's item, waiting for it if the row is one Enter
  /// made and the core has not answered for yet.
  Future<String> _resolve(String id) async {
    final answered = _answered[id];
    if (answered != null) return answered;
    for (final pending in _pending) {
      if (pending.key == id) return pending.id.future;
    }
    return id;
  }

  /// Enter in an item: a new one after it, with the keyboard in it.
  ///
  /// The row is drawn and focused *now*, under a stand-in ID, and the core is
  /// asked for the item afterwards. Moving the keyboard to another field
  /// retires Android's input connection, and a letter sent to the retired one
  /// is dropped. So the move has to happen at Enter, before the next letter —
  /// not a round trip to the core later, which is exactly when a person is
  /// typing it. When the core answers, the real item takes over the stand-in's
  /// row key and focus node, so the keyboard does not move again.
  Future<void> _insertItemAfter(String itemId) async {
    final pending = _PendingItem('pending:${_pendingCount++}', itemId);
    setState(() => _pending.add(pending));
    _focusForItem(pending.key).requestFocus();
    _itemWriteStateChanged(true);
    try {
      final after = await _resolve(itemId);
      // One edit that adds the item where the stand-in is drawn. An append and
      // then a move published a view in between with the row at the end of
      // the list, and the row went there and came back.
      final id = await widget.core.insertItemAfter(after, '');
      _newBlankItems.add(id);
      _answer(pending, id);
      pending.placed = true;
    } catch (e) {
      if (!pending.id.isCompleted) pending.id.completeError(e);
      if (mounted) setState(() => _pending.remove(pending));
      rethrow;
    } finally {
      _itemWriteStateChanged(false);
    }
    if (mounted) setState(() {});
  }

  /// The core has answered for [pending] with [id]: the real item takes over
  /// the stand-in's row key and focus node, so the keyboard does not move.
  void _answer(_PendingItem pending, String id) {
    _itemRowKeys[id] = _itemRowKeys.putIfAbsent(
      pending.key,
      () => GlobalKey<_ItemRowState>(debugLabel: 'item:$id'),
    );
    _itemFocusNodes[id] = _focusForItem(pending.key);
    _answered[pending.key] = id;
    _standInFor[id] = pending.key;
    pending.id.complete(id);
  }

  /// Enter in the middle of an item: the words right of the caret move to a
  /// new item after it.
  ///
  /// Like [_insertItemAfter], the new row is drawn and focused *now*, with
  /// [tail] already in it so the words do not blink out while the core is
  /// asked. What comes back is how to finish: the row that split calls it once
  /// its own writes have landed, with the text the core was last told it holds
  /// and the head it keeps, and gets the revision the split landed at.
  ///
  /// A split item has words in it, so unlike a blank one it is never tidied
  /// away on the way out.
  Future<int> Function(String from, String head) _splitItemAt(
    String itemId,
    String tail,
  ) {
    final pending = _PendingItem(
      'pending:${_pendingCount++}',
      itemId,
      text: tail,
    );
    _splitRows.add(pending.key);
    setState(() => _pending.add(pending));
    _focusForItem(pending.key).requestFocus();
    return (from, head) async {
      _itemWriteStateChanged(true);
      try {
        final item = await _resolve(itemId);
        final split = await widget.core.splitItem(item, from, head, tail);
        _answer(pending, split.id);
        pending.placed = true;
        return split.rev;
      } catch (e) {
        if (!pending.id.isCompleted) pending.id.completeError(e);
        if (mounted) setState(() => _pending.remove(pending));
        rethrow;
      } finally {
        _itemWriteStateChanged(false);
        if (mounted) setState(() {});
      }
    };
  }

  /// The unchecked rows as drawn: the core's, with each pending item after the
  /// row it was made from, until the core's view has it in that place.
  List<ItemView> _withPending(NoteView note, List<ItemView> active) {
    if (_pending.isEmpty) return active;
    final ids = [for (final item in note.items) item.id];
    // A pending item is done with once the core has placed it and the view
    // shows it where it was drawn.
    _pending.removeWhere((pending) {
      final id = _answered[pending.key];
      if (!pending.placed || id == null) return false;
      final at = ids.indexOf(id);
      if (at < 0) return false;
      final after = _answered[pending.after] ?? pending.after;
      return at > 0 && ids[at - 1] == after;
    });
    final shown = {for (final p in _pending) _answered[p.key]}..remove(null);
    final rows = <ItemView>[];
    final drawn = <_PendingItem>{};
    void follow(String id) {
      for (final pending in _pending) {
        if (pending.after != id && _answered[pending.after] != id) continue;
        if (!drawn.add(pending)) continue;
        final real = _answered[pending.key];
        rows.add(
          ItemView(
            id: real ?? pending.key,
            text: pending.text,
            checked: false,
            order: '',
          ),
        );
        follow(pending.key);
        if (real != null) follow(real);
      }
    }

    for (final item in active) {
      if (shown.contains(item.id)) continue;
      rows.add(item);
      follow(item.id);
    }
    // Made after a row that is not drawn here — Enter in a crossed-off item —
    // so it goes where the core will put a new unchecked item: last.
    for (final pending in _pending.where((p) => !drawn.contains(p)).toList()) {
      follow(pending.after);
    }
    return rows;
  }

  _BodyField _bodyField(NoteView note, {bool expands = false}) => _BodyField(
    // Keyed on the field, not on the text: the field keeps its own controller
    // across remote edits so the caret stays where the person left it. See
    // [_BodyFieldState.didUpdateWidget].
    key: const Key('body-field'),
    body: note.body,
    rev: note.rev,
    // A checklist only has a body when a merge left one there, so it is
    // prompted for as what it is rather than as the place to start typing.
    hint: note.kind == NoteKind.text ? 'Note' : 'Text',
    expands: expands,
    autofocus: widget.autofocusBody && note.kind == NoteKind.text,
    onEdit: widget.core.editBody,
    onSplice: widget.core.editBodySplice,
  );

  /// A text note: the body, and under it any items a merge left on it — drawn,
  /// because the rule is that a merge never hides anything, but not reorderable,
  /// because switching to a checklist is the way to work on them as a list.
  Widget _text(NoteView note) => LayoutBuilder(
    builder: (context, constraints) {
      // Give the body the unused viewport height so tapping its blank area
      // focuses the editor, while keeping room for any items a merge left here.
      // Sound files are rows under it too, and must not be pushed off screen.
      final audioRows = _attachments(note, AttachmentKind.audio).length;
      final bodyHeight =
          (constraints.maxHeight - note.items.length * 56 - audioRows * 72 - 16)
              .clamp(160.0, double.infinity)
              .toDouble();
      return ListView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        children: [
          SizedBox(height: bodyHeight, child: _bodyField(note, expands: true)),
          for (final item in note.items) _row(item, rev: note.rev),
          _audioRows(note),
        ],
      );
    },
  );

  /// A checklist, with any body a merge left on it above the items.
  ///
  /// A heading owns the rows under it until the next heading, so this is one
  /// ordered list cut into runs — never a tree, and never a container that could
  /// disagree with the rows it holds. A folded run is left out of the drawing
  /// and stays in the note; the crossed-off block at the bottom is unchanged,
  /// and says which section each tick came from.
  Widget _checklist(NoteView view) {
    final note = _withDrop(view);
    final rows = _listRows(note);

    return ReorderableListView.builder(
      buildDefaultDragHandles: false,
      padding: const EdgeInsets.only(top: 8, bottom: 16),
      header: note.body.isEmpty
          ? null
          : Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _bodyField(note),
            ),
      footer: _audioRows(note),
      itemCount: rows.length,
      onReorderItem: (oldIndex, newIndex) =>
          _reordered(note, rows, oldIndex, newIndex),
      itemBuilder: (context, index) {
        final row = rows[index];
        final item = row.item;
        switch (row.kind) {
          case _ListRowKind.heading:
            return _HeadingRow(
              key: ValueKey('heading:${item!.id}'),
              item: item,
              focusNode: _focusForItem(item.id),
              folded: row.folded,
              done: row.done,
              total: row.total,
              core: widget.core,
              onFold: () => _toggleFold(item.id),
              onTurnIntoItem: () => _setHeading(item, false),
              onRemove: () => _removeItem(item.id),
            );
          case _ListRowKind.item:
            return _row(
              item!,
              rev: note.rev,
              reorderIndex: row.reorderIndex,
              onSubmitted: () => _insertItemAfter(item.id),
              onSplit: (tail) => _splitItemAt(item.id, tail),
            );
          case _ListRowKind.suggestions:
            return _suggestionStrip();
          case _ListRowKind.add:
            return _addRow();
          case _ListRowKind.addSection:
            return _addSectionRow();
          case _ListRowKind.crossedHeader:
            return ListTile(
              key: const ValueKey('crossed-off-items'),
              title: Text('Crossed off items (${row.total})'),
              trailing: Icon(
                _crossedOffExpanded ? Icons.expand_less : Icons.expand_more,
              ),
              onTap: _toggleCrossedOff,
            );
          case _ListRowKind.crossedItem:
            // No new row at the end of a crossed-off line, but the words right
            // of the caret still split off, as something new to do.
            final crossed = _row(
              item!,
              rev: note.rev,
              onSplit: (tail) => _splitItemAt(item.id, tail),
            );
            final section = row.section;
            if (section == null) {
              return KeyedSubtree(
                key: ValueKey('crossed:${item.id}'),
                child: crossed,
              );
            }
            return _CrossedInSection(
              key: ValueKey('crossed:${item.id}'),
              section: section,
              child: crossed,
            );
        }
      },
    );
  }

  /// The rows the list draws, in the order it draws them.
  ///
  /// One pass over the note's items, cutting a new section at each heading and
  /// skipping the runs this device has folded away. Rows Enter has made that
  /// the core has not placed yet follow the row they were made from, so they
  /// land inside its section rather than at the foot of the note.
  List<_ListRow> _listRows(NoteView note) {
    final visible = _withPending(
      note,
      note.items.where((item) => !item.checked && !item.heading).toList(),
    );
    final known = {for (final item in note.items) item.id};

    final trailing = <String, List<ItemView>>{};
    for (final row in visible) {
      if (known.contains(row.id)) continue;
      final pending = _pending
          .where((p) => (_answered[p.key] ?? p.key) == row.id)
          .firstOrNull;
      if (pending == null) continue;
      final anchor = _answered[pending.after] ?? pending.after;
      trailing.putIfAbsent(anchor, () => []).add(row);
    }

    final rows = <_ListRow>[];
    var folded = false;

    void follow(String anchor) {
      for (final extra in trailing.remove(anchor) ?? const <ItemView>[]) {
        if (!folded) rows.add(_ListRow(_ListRowKind.item, item: extra));
        // Enter pressed twice before the core has answered twice: the second
        // row is made after the first one's stand-in, not after a real item.
        follow(extra.id);
      }
    }

    for (var i = 0; i < note.items.length; i++) {
      final item = note.items[i];
      if (item.heading) {
        folded = _folded.contains(item.id);
        final run = _sectionItems(note, i);
        rows.add(
          _ListRow(
            _ListRowKind.heading,
            item: item,
            folded: folded,
            done: run.where((each) => each.checked).length,
            total: run.length,
          ),
        );
        follow(item.id);
        continue;
      }
      if (item.checked || folded) continue;
      if (!visible.any((row) => row.id == item.id)) continue;
      rows.add(
        _ListRow(_ListRowKind.item, item: item, reorderIndex: rows.length),
      );
      follow(item.id);
    }
    // Made after a row that is not drawn — Enter in a crossed-off item, say —
    // so it goes where the core will put a new unchecked item: last.
    for (final extras in trailing.values) {
      for (final extra in extras) {
        rows.add(_ListRow(_ListRowKind.item, item: extra));
      }
    }

    if (_suggestions.isNotEmpty) {
      rows.add(const _ListRow(_ListRowKind.suggestions));
    }
    rows.add(const _ListRow(_ListRowKind.add));
    rows.add(const _ListRow(_ListRowKind.addSection));

    final crossed = [
      for (final item in note.items)
        if (item.checked && !item.heading) item,
    ];
    if (crossed.isNotEmpty) {
      rows.add(_ListRow(_ListRowKind.crossedHeader, total: crossed.length));
      if (_crossedOffExpanded) {
        for (final item in crossed) {
          rows.add(
            _ListRow(
              _ListRowKind.crossedItem,
              item: item,
              section: _sectionOf(note, item),
            ),
          );
        }
      }
    }
    return rows;
  }

  /// The rows under the heading at [at], up to the next heading.
  List<ItemView> _sectionItems(NoteView note, int at) {
    final items = <ItemView>[];
    for (var i = at + 1; i < note.items.length; i++) {
      final item = note.items[i];
      if (item.heading) break;
      items.add(item);
    }
    return items;
  }

  /// The heading [item] is under, if any.
  String? _sectionOf(NoteView note, ItemView item) {
    String? section;
    for (final candidate in note.items) {
      if (candidate.id == item.id) return section;
      if (candidate.heading) section = candidate.text;
    }
    return null;
  }

  /// A drag landed. `newIndex` counts slots in the list without the row that is
  /// moving, so the drop is placed beside the row drawn at that slot. A folded
  /// run is not drawn, so no drop can land between its rows.
  void _reordered(
    NoteView note,
    List<_ListRow> rows,
    int oldIndex,
    int newIndex,
  ) {
    if (oldIndex < 0 || oldIndex >= rows.length) return;
    final moving = rows[oldIndex].item;
    if (moving == null || moving.checked) return;
    if (_pending.isNotEmpty) return;

    final without = [
      for (var i = 0; i < rows.length; i++)
        if (i != oldIndex) rows[i],
    ];
    // A drop lands beside a drawn row: before the first item or heading at the
    // slot, or after the last one when the slot is past them all. Rows folded
    // away are not drawn, so they are not places a drop can land between.
    bool place(_ListRow row) =>
        row.item != null &&
        (row.kind == _ListRowKind.item || row.kind == _ListRowKind.heading);
    final below = without
        .skip(newIndex.clamp(0, without.length))
        .where(place)
        .firstOrNull;
    final anchor = below?.item ?? without.where(place).lastOrNull?.item;
    if (anchor == null) return;

    final drop = _Drop(moving.id, anchor.id, before: below != null);
    setState(() => _drop = drop);
    unawaited(_moveDropped(drop));
  }

  Future<void> _moveDropped(_Drop drop) async {
    // Counted against the core's order, not the one drawn: a drop still in
    // flight is in the drawing and not yet in the core.
    final remaining = widget.core.current.items
        .where((item) => item.id != drop.moving)
        .toList();
    final at = remaining.indexWhere((item) => item.id == drop.anchor);
    if (at < 0) {
      setState(() => _drop = null);
      return;
    }
    try {
      await widget.core.moveItem(drop.moving, drop.before ? at : at + 1);
    } catch (_) {
      if (!mounted || _drop != drop) return;
      setState(() => _drop = null);
      _say("That item couldn't be moved.");
      return;
    }
    if (!mounted || _drop != drop) return;
    // The core has it. The view with the move may still be on its way, so the
    // drop is let go when that view arrives — or now, if it already has.
    drop.landed = true;
    _settleDrop(widget.core.current);
  }

  /// Let go of the drop once [note] shows it, or once the core has answered
  /// and a view after that says otherwise: somebody else's move wins, as it
  /// would with no drop in flight.
  void _settleDrop(NoteView note) {
    final drop = _drop;
    if (drop == null) return;
    if (!drop.landed && _dropOrder(note, drop) != null) return;
    if (mounted) setState(() => _drop = null);
  }

  /// [view] with the drop in flight drawn where it was let go.
  NoteView _withDrop(NoteView view) {
    final drop = _drop;
    if (drop == null) return view;
    final items = _dropOrder(view, drop);
    if (items == null) return view;
    return NoteView(
      title: view.title,
      items: items,
      rev: view.rev,
      kind: view.kind,
      body: view.body,
      colour: view.colour,
      colourSet: view.colourSet,
      attachments: view.attachments,
    );
  }

  /// [view]'s items with [drop] applied, or null when there is nothing to
  /// apply: the view shows it already, or one of its two rows has gone.
  List<ItemView>? _dropOrder(NoteView view, _Drop drop) {
    final items = view.items;
    final from = items.indexWhere((item) => item.id == drop.moving);
    if (from < 0) return null;
    final moving = items[from];
    final rest = [...items]..removeAt(from);
    final anchor = rest.indexWhere((item) => item.id == drop.anchor);
    if (anchor < 0) return null;
    final to = drop.before ? anchor : anchor + 1;
    if (to == from) return null;
    return rest..insert(to, moving);
  }

  /// The lines this note offers back, beside the blank row about to be typed
  /// in. Gone the moment anything is typed, and empty when the list has nothing
  /// to offer.
  Widget _suggestionStrip() => SizedBox(
    key: const ValueKey('suggestions'),
    height: 48,
    child: ListView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      children: [
        for (final line in _suggestions)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
            child: ActionChip(
              key: Key('suggestion:$line'),
              label: Text(line),
              onPressed: () => _acceptSuggestion(line),
            ),
          ),
      ],
    ),
  );

  /// The row that makes the next item.
  Widget _addRow() => ListTile(
    key: const Key('add-list-entry'),
    contentPadding: const EdgeInsets.symmetric(horizontal: 8),
    minLeadingWidth: 0,
    // Same density as _ItemRow, so the label lines up with the text field:
    // compact trims the tile's horizontal inset by 4.
    dense: true,
    visualDensity: VisualDensity.compact,
    leading: const Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(width: 40),
        SizedBox(width: 48, height: 48, child: Icon(Icons.add)),
      ],
    ),
    title: const Text('Checklist item'),
    onTap: _addListEntry,
  );

  /// The row that makes the next section heading, laid out like the one above
  /// so the icon lines up with the checkboxes and the label with the lines.
  Widget _addSectionRow() => ListTile(
    key: const Key('add-section'),
    contentPadding: const EdgeInsets.symmetric(horizontal: 8),
    minLeadingWidth: 0,
    dense: true,
    visualDensity: VisualDensity.compact,
    leading: const Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(width: 40),
        SizedBox(width: 48, height: 48, child: Icon(Icons.format_size)),
      ],
    ),
    title: const Text('Section heading'),
    onTap: _addSection,
  );

  /// A new heading row, with the caret in it.
  Future<void> _addSection() async {
    _itemWriteStateChanged(true);
    try {
      final id = await widget.core.addHeading('');
      _newBlankItems.add(id);
      if (mounted) _focusForItem(id).requestFocus();
    } finally {
      _itemWriteStateChanged(false);
    }
  }

  /// The view to draw before the stream answers. The note can leave the device
  /// between the list card and this screen, and a core that has forgotten it
  /// has nothing to answer with.
  late final NoteView _initialView = _readInitialView();

  NoteView _readInitialView() {
    try {
      return widget.core.current;
    } catch (_) {
      return const NoteView.empty();
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<NoteView>(
      stream: _noteViewStream,
      initialData: _initialView,
      builder: (context, snapshot) {
        final note = snapshot.data ?? const NoteView.empty();
        final library = widget.library;
        if (library == null) return _screen(note, null);
        return StreamBuilder<List<NoteSummary>>(
          stream: _noteSummaries,
          initialData: _initialSummaries,
          builder: (context, summaries) {
            final summary = summaries.data
                ?.where((summary) => summary.id == widget.noteId)
                .firstOrNull;
            if (summaries.hasData && summary == null) {
              if (!_deletionPopScheduled) {
                _deletionPopScheduled = true;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted) return;
                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                    const SnackBar(
                      content: Text('This note was deleted from your account.'),
                    ),
                  );
                  // Nothing is left to tidy: the note is gone.
                  Navigator.of(context).pop();
                });
              }
              return const Scaffold(
                body: Center(
                  child: Text('This note was deleted from your account.'),
                ),
              );
            }
            return _screen(note, summary);
          },
        );
      },
    );
  }

  Widget _screen(NoteView note, NoteSummary? summary) {
    final isText = note.kind == NoteKind.text;
    final library = widget.library;
    final tint = noteColourTint(context, summary?.colour);
    return PopScope<Object?>(
      canPop: _allowPop || (_pendingItemWrites == 0 && _newBlankItems.isEmpty),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_popAfterItemWrites());
      },
      child: Scaffold(
        backgroundColor: tint,
        appBar: AppBar(
          backgroundColor: tint,
          title: null,
          actions: [
            if (library != null && summary != null && !summary.trashed)
              IconButton(
                key: const Key('note-pin'),
                icon: Icon(
                  summary.pinned ? Icons.push_pin : Icons.push_pin_outlined,
                ),
                tooltip: summary.pinned ? 'Unpin' : 'Pin',
                onPressed: () => library.setPinned(summary.id, !summary.pinned),
              ),
            _shareAction(tint),
          ],
        ),
        body: Column(
          children: [
            StorageBanner(storage: widget.storage),
            for (final name in _preparing)
              ListTile(
                dense: true,
                leading: const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                title: Text(
                  'Preparing $name',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            if (_attachments(note, AttachmentKind.image) case final images
                when images.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: AttachmentGallery(
                  images: images,
                  read: widget.core.readAttachment,
                  transfers: _transfers,
                  onOpen: (index) => _openImage(images, index),
                  onRetry: _retryTransfers,
                ),
              ),
            Padding(
              // Keyed on the field, not on the title, so the field and its
              // caret survive both a rename and the rows that appear above it.
              key: const ValueKey('title-area'),
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
              child: _TitleField(
                title: note.title,
                hint: isText ? 'Title' : 'Untitled checklist',
                onChanged: widget.core.setTitle,
              ),
            ),
            Expanded(child: isText ? _text(note) : _checklist(note)),
          ],
        ),
        bottomNavigationBar: AnimatedPadding(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: library == null || summary == null
              ? _KindToggleBar(
                  onAttach: _addAttachment,
                  onSend: () => _shareContent(widget.core.current),
                  isText: isText,
                  onKindToggle: _toggleKind,
                )
              : _NoteToolbar(
                  onAttach: _addAttachment,
                  onSend: () => _shareContent(widget.core.current),
                  note: summary,
                  library: library,
                  isText: isText,
                  onKindToggle: _toggleKind,
                  onLabels: widget.onLabels,
                  onReminders: widget.onReminders,
                  onTrash: () async {
                    await library.setTrashed(summary.id, !summary.trashed);
                    if (mounted) Navigator.of(context).pop();
                  },
                ),
        ),
      ),
    );
  }
}

class _NoteToolbar extends StatelessWidget {
  const _NoteToolbar({
    required this.onAttach,
    required this.onSend,
    required this.note,
    required this.library,
    required this.isText,
    required this.onKindToggle,
    required this.onTrash,
    this.onLabels,
    this.onReminders,
  });

  final NoteSummary note;
  final Future<void> Function() onAttach;
  final Future<void> Function() onSend;
  final NoteLibrary library;
  final bool isText;
  final VoidCallback onKindToggle;
  final Future<void> Function() onTrash;
  final Future<void> Function()? onLabels;
  final Future<void> Function()? onReminders;

  Future<void> _chooseColour(BuildContext context) =>
      showModalBottomSheet<void>(
        context: context,
        builder: (context) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: SizedBox(
              height: 64,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: EdgeInsets.zero,
                children: [
                  _ColourChoice(
                    colour: null,
                    selected: note.colour == null,
                    onTap: () async {
                      Navigator.of(context).pop();
                      await library.setColour(note.id, null);
                    },
                  ),
                  for (final colour in NoteColour.values)
                    _ColourChoice(
                      colour: colour,
                      selected: note.colour == colour,
                      onTap: () async {
                        Navigator.of(context).pop();
                        await library.setColour(note.id, colour);
                      },
                    ),
                ],
              ),
            ),
          ),
        ),
      );

  Future<void> _showActions(BuildContext context) => showModalBottomSheet<void>(
    context: context,
    builder: (sheetContext) {
      void run(Future<void> Function() action) {
        Navigator.of(sheetContext).pop();
        unawaited(action());
      }

      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!note.trashed && onLabels != null)
              ListTile(
                leading: const Icon(Icons.label_outline),
                title: const Text('Labels'),
                onTap: () => run(onLabels!),
              ),
            if (!note.trashed && onReminders != null)
              ListTile(
                leading: const Icon(Icons.notifications_outlined),
                title: const Text('Reminders'),
                onTap: () => run(onReminders!),
              ),
            ListTile(
              key: const Key('share-content-button'),
              leading: const Icon(Icons.ios_share),
              title: const Text('Send a copy'),
              onTap: () => run(onSend),
            ),
            if (!note.trashed)
              ListTile(
                leading: Icon(
                  note.archived
                      ? Icons.unarchive_outlined
                      : Icons.archive_outlined,
                ),
                title: Text(note.archived ? 'Unarchive' : 'Archive'),
                onTap: () => run(() async {
                  await library.setArchived(note.id, !note.archived);
                  if (context.mounted) Navigator.of(context).pop();
                }),
              ),
            ListTile(
              leading: Icon(
                note.trashed ? Icons.restore_from_trash : Icons.delete_outline,
              ),
              title: Text(note.trashed ? 'Restore' : 'Move to trash'),
              onTap: () => run(onTrash),
            ),
          ],
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Material(
      color:
          noteColourTint(context, note.colour) ??
          Theme.of(context).colorScheme.surface,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            _AttachButton(onAttach: onAttach),
            IconButton(
              key: const Key('colour-button'),
              tooltip: 'Change colour',
              icon: const Icon(Icons.palette_outlined),
              onPressed: () => _chooseColour(context),
            ),
            IconButton(
              key: const Key('kind-toggle'),
              icon: Icon(
                isText ? Icons.check_box_outlined : Icons.notes_outlined,
              ),
              tooltip: isText ? 'Show checkboxes' : 'Hide checkboxes',
              onPressed: onKindToggle,
            ),
            const Spacer(),
            IconButton(
              key: const Key('note-more-menu'),
              tooltip: 'More note actions',
              icon: const Icon(Icons.more_vert),
              onPressed: () => _showActions(context),
            ),
          ],
        ),
      ),
    ),
  );
}

class _KindToggleBar extends StatelessWidget {
  const _KindToggleBar({
    required this.onAttach,
    required this.isText,
    required this.onKindToggle,
    required this.onSend,
  });

  final Future<void> Function() onAttach;
  final bool isText;
  final VoidCallback onKindToggle;
  final Future<void> Function() onSend;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          _AttachButton(onAttach: onAttach),
          IconButton(
            key: const Key('kind-toggle'),
            icon: Icon(
              isText ? Icons.check_box_outlined : Icons.notes_outlined,
            ),
            tooltip: isText ? 'Show checkboxes' : 'Hide checkboxes',
            onPressed: onKindToggle,
          ),
          const Spacer(),
          IconButton(
            key: const Key('note-more-menu'),
            tooltip: 'More note actions',
            icon: const Icon(Icons.more_vert),
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              builder: (context) => SafeArea(
                child: ListTile(
                  key: const Key('share-content-button'),
                  leading: const Icon(Icons.ios_share),
                  title: const Text('Send a copy'),
                  onTap: () {
                    Navigator.of(context).pop();
                    unawaited(onSend());
                  },
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Add attachment, at the bottom left of both toolbars.
class _AttachButton extends StatelessWidget {
  const _AttachButton({required this.onAttach});

  final Future<void> Function() onAttach;

  @override
  Widget build(BuildContext context) => IconButton(
    key: const Key('add-attachment'),
    tooltip: 'Add attachment',
    icon: const Icon(Icons.add_box_outlined),
    onPressed: () => unawaited(onAttach()),
  );
}

/// The shared words for someone who cannot see a picture.
class _DescribeDialog extends StatefulWidget {
  const _DescribeDialog({required this.initial});

  final String initial;

  @override
  State<_DescribeDialog> createState() => _DescribeDialogState();
}

class _DescribeDialogState extends State<_DescribeDialog> {
  late final _text = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Describe'),
    content: TextField(
      key: const Key('attachment-description'),
      controller: _text,
      autofocus: true,
      maxLength: 1000,
      maxLines: null,
      decoration: const InputDecoration(
        helperText: 'Everyone on this note sees this description.',
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      TextButton(
        onPressed: () => Navigator.of(context).pop(_text.text.trim()),
        child: const Text('Save'),
      ),
    ],
  );
}

class _ColourChoice extends StatelessWidget {
  const _ColourChoice({
    required this.colour,
    required this.selected,
    required this.onTap,
  });

  final NoteColour? colour;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    selected: selected,
    label: colour == null ? 'No colour' : '${colour!.name} colour',
    child: Tooltip(
      message: colour == null ? 'No colour' : colour!.name,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color:
                  noteColourTint(context, colour) ??
                  Theme.of(context).colorScheme.surface,
              border: Border.all(
                color: selected
                    ? Theme.of(context).colorScheme.primary
                    : Theme.of(context).dividerColor,
                width: selected ? 3 : 1,
              ),
            ),
            child: colour == null
                ? const Icon(Icons.format_color_reset_outlined, size: 20)
                : null,
          ),
        ),
      ),
    ),
  );
}

/// The note title. Commits on submit or on losing focus rather than per
/// keystroke, so typing a title does not put one update per character on the
/// relay.
///
/// The field keeps its own controller across rebuilds rather than being keyed
/// on the title, so a peer's rename cannot take the text someone is typing out
/// from under them. A rename is shown while nobody is typing here, and a title
/// typed here is committed on losing focus; while the field has the keyboard an
/// arriving title waits, because the caret is in the way and the commit at the
/// end is this person's answer to it.
class _TitleField extends StatefulWidget {
  const _TitleField({
    required this.title,
    required this.hint,
    required this.onChanged,
  });

  final String title;
  final String hint;
  final ValueChanged<String> onChanged;

  @override
  State<_TitleField> createState() => _TitleFieldState();
}

class _TitleFieldState extends State<_TitleField> {
  late final _controller = TextEditingController(text: widget.title);
  late final _focus = FocusNode()..addListener(_onFocusChange);

  /// The title this field's text came from: what it last showed, or what was
  /// last sent. Text that differs from it is this person's, unsent. Set here
  /// rather than lazily, which would read whatever title the widget had by the
  /// time it was first used.
  late String _shown;

  @override
  void initState() {
    super.initState();
    _shown = widget.title;
  }

  /// A title that arrived while the field had the keyboard, to show when it
  /// leaves rather than under the caret.
  bool _deferred = false;

  void _onFocusChange() {
    if (!_focus.hasFocus) _commit();
  }

  void _commit() {
    if (_controller.text != _shown) {
      _shown = _controller.text;
      // This person's text is the answer to any title that arrived.
      _deferred = false;
      widget.onChanged(_controller.text);
    } else if (!_focus.hasFocus && _deferred) {
      _deferred = false;
      _show(widget.title);
    }
  }

  @override
  void didUpdateWidget(_TitleField old) {
    super.didUpdateWidget(old);
    // Only a title that actually changed is news. A rebuild with the title this
    // field opened with — a peer's edit to an item, a status change — must not
    // undo a title on its way to the core, which has not come back yet.
    if (old.title == widget.title) return;
    if (_focus.hasFocus) {
      // Arrives now, shown when the caret leaves: adopting it here would move
      // the text being typed. See [_commit].
      _deferred = true;
    } else {
      _deferred = false;
      _show(widget.title);
    }
  }

  /// Show [title], keeping the caret where it was relative to the text around
  /// it.
  void _show(String title) {
    _shown = title;
    adoptText(_controller, title);
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusChange);
    _focus.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      key: const Key('title-field'),
      controller: _controller,
      focusNode: _focus,
      style: Theme.of(context).textTheme.titleLarge,
      decoration: InputDecoration(
        hintText: widget.hint,
        border: InputBorder.none,
      ),
      onSubmitted: (_) => _commit(),
    );
  }
}

/// A note's body, sent as it is typed rather than on losing focus as the title
/// is.
///
/// Per change because the body is where two people type into one note at once,
/// and a body held back until someone taps away would merge as one large edit
/// instead of as the keystrokes it was — which is the difference between the
/// backend's text type interleaving two people's words and it stacking two
/// paragraphs. Each send carries the whole text, and the core turns it into the
/// splice that was typed.
///
/// Each send says what the text was *before* as well as after, because the core
/// may have moved on since this field last drew — a peer's words arriving
/// between two keystrokes — and a send of the new text alone would type over
/// them. With both, the core replays this person's change onto whatever the
/// body now says ([NoteCore.editBody]).
///
/// Four more things make it safe, and they live here because only this widget
/// knows when the person is mid-word:
///
/// * **Sends go one at a time.** The bridge runs calls on a pool, so two sends in
///   flight could land in either order. While one is in flight the latest text
///   waits, and whatever it says when the first returns is what goes next.
/// * **This device's own text coming back is not news.** Views arrive late, and
///   one carrying text this field sent a moment ago would, if adopted, wind the
///   field back to it. Every view carries the revision the core published it at,
///   and every send returns the revision it landed at, so a view at or below
///   that revision is this field's own echo and is passed over; while a send is
///   pending, every view is. See [isOwnEcho].
/// * **A remote change keeps the caret.** Replacing the controller's text would
///   put the cursor at the end, mid-sentence, every time the other person typed.
///   The change is found as the one splice between the old text and the new,
///   and the selection is carried across it.
/// * **A remote change waits for a pause.** The relay sends whole batches now,
///   and a batch can still land between two keystrokes. Moving the text then
///   moves it under the caret mid-word, so the newest view is kept and shown
///   once this person has been quiet for [typingGrace]. Nothing is lost in the
///   meantime: this field's sends say what they changed, and the core replays
///   them onto the peer's text.
class _BodyField extends StatefulWidget {
  const _BodyField({
    super.key,
    required this.body,
    required this.rev,
    required this.hint,
    this.expands = false,
    this.autofocus = false,
    required this.onEdit,
    required this.onSplice,
  });

  final String body;

  /// The revision [body] was published at, for telling this field's own echo
  /// from somebody else's edit.
  final int rev;
  final String hint;
  final bool expands;
  final bool autofocus;
  final Future<int> Function(String from, String to) onEdit;
  final Future<int?> Function(int at, int removed, String inserted, int baseRev)
  onSplice;

  @override
  State<_BodyField> createState() => _BodyFieldState();
}

class _BodyFieldState extends State<_BodyField> {
  late final _controller = TextEditingController(text: widget.body);

  /// The text the core was last told this field holds, or last told this field
  /// it holds: what the next send changes *from*.
  late String _base = widget.body;

  /// The newest revision this field has accounted for: the revision its own
  /// last send landed at, or the revision of the newest view it has taken.
  /// Every view at or below it is already reflected here.
  late int _mine = widget.rev;
  bool _sending = false;
  String? _queued;

  /// Restarted by every keystroke; while it runs, a remote change is held in
  /// [_pending] rather than moved under the caret.
  Timer? _idle;

  /// A view that arrived mid-word, waiting for this person to pause.
  (String, int)? _pending;

  Future<void> _send(String text) async {
    _idle?.cancel();
    _idle = Timer(typingGrace, _settle);
    if (_sending) {
      _queued = text;
      return;
    }
    _sending = true;
    try {
      String? next = text;
      while (next != null) {
        _queued = null;
        final from = _base;
        _base = next;
        final splice = bodySplice(from, next);
        final rev =
            await widget.onSplice(
              splice.at,
              splice.removed,
              splice.inserted,
              _mine,
            ) ??
            await widget.onEdit(from, next);
        if (rev > _mine) _mine = rev;
        next = _queued;
      }
    } finally {
      _sending = false;
    }
    // A view that came in while the queue was busy was passed over; look at
    // the latest now, in case it was someone else's.
    if (mounted) _consider(widget.body, widget.rev);
  }

  @override
  void didUpdateWidget(_BodyField old) {
    super.didUpdateWidget(old);
    _consider(widget.body, widget.rev);
  }

  /// A body arrived at [rev]. Take it unless it is this field's own text
  /// coming back, or older than what the field already has.
  void _consider(String body, int rev) {
    if (_sending) return;
    if (isOwnEcho(rev: rev, mine: _mine, text: body, shown: _base)) return;
    if (_idle != null) {
      // Mid-word. Keep the newest view and show it when this person pauses,
      // rather than shifting the line under their fingers.
      _pending = (body, rev);
      return;
    }
    _take(body, rev);
  }

  /// This person stopped typing long enough for a held change to be read.
  void _settle() {
    _idle = null;
    final pending = _pending;
    if (pending == null) return;
    // A send in flight looks at the latest view when it returns.
    if (_sending) return;
    _pending = null;
    _take(pending.$1, pending.$2);
  }

  /// Show [body] as what the core now holds, at [rev].
  void _take(String body, int rev) {
    _pending = null;
    // Older than what the field already shows.
    if (rev < _mine) return;
    _mine = rev;
    // Someone else's change, or theirs merged with this field's: either way
    // it is what the core now holds, and what the next send changes from.
    _base = body;
    if (body == _controller.text) return;
    _adopt(body);
  }

  /// Show [body], keeping the selection where it was relative to the text
  /// around it.
  void _adopt(String body) => adoptText(_controller, body);

  @override
  void dispose() {
    _idle?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      key: const Key('body-text'),
      controller: _controller,
      keyboardType: TextInputType.multiline,
      expands: widget.expands,
      autofocus: widget.autofocus,
      minLines: widget.expands ? null : 1,
      maxLines: null,
      decoration: InputDecoration(
        hintText: widget.hint,
        border: InputBorder.none,
      ),
      onChanged: _send,
    );
  }
}

/// A row dropped beside [anchor] (above it when [before]) that the core's view
/// does not show there yet.
class _Drop {
  _Drop(this.moving, this.anchor, {required this.before});

  final String moving;
  final String anchor;
  final bool before;

  /// The core has answered for the move.
  bool landed = false;
}

/// One item row: drag handle when reorderable, checkbox, editable text, delete.
class _ItemRow extends StatefulWidget {
  const _ItemRow({
    super.key,
    required this.item,
    required this.rev,
    required this.fieldId,
    required this.focusNode,
    this.reorderIndex,
    required this.onChecked,
    required this.onTextChanged,
    required this.onWriteStateChanged,
    required this.onDelete,
    required this.onBackspaceEmpty,
    this.onSettled,
    this.onSubmitted,
    this.onSplit,
    this.caretAtStart = false,
    this.onFocusChanged,
    this.onCommit,
  });

  final ItemView item;

  /// What the text field is keyed by: the item's ID, or the stand-in its row
  /// was first drawn under (see [_NoteScreenState._standInFor]).
  final String fieldId;
  final FocusNode focusNode;

  /// The revision [item] was published at, for telling this row's own echo from
  /// somebody else's edit.
  final int rev;
  final int? reorderIndex;
  final ValueChanged<bool?> onChecked;
  final Future<int> Function(String from, String to) onTextChanged;
  final ValueChanged<bool> onWriteStateChanged;
  final VoidCallback onDelete;
  final Future<void> Function() onBackspaceEmpty;

  /// Typing has stopped on this row — its focus moved away — so anything held
  /// for a pause should go to the relay now.
  final VoidCallback? onSettled;
  final Future<void> Function()? onSubmitted;

  /// Enter with words right of the caret: those words go to a new row after
  /// this one. See [_NoteScreenState._splitItemAt].
  final _Split? onSplit;

  /// Where the caret starts when the row is first drawn: in front of its words
  /// rather than after them, for the second half of a split line.
  final bool caretAtStart;

  /// The caret came to this row, or left it. What a suggestion strip waits for:
  /// an empty row with the caret in it is somebody about to add something.
  final ValueChanged<bool>? onFocusChanged;

  /// The row settled with [text] in it: what is remembered for suggestions, and
  /// where a leading `# ` turns the row into a section heading.
  final Future<void> Function(String text)? onCommit;

  @override
  State<_ItemRow> createState() => _ItemRowState();
}

class _ItemRowState extends State<_ItemRow> {
  late final _controller = widget.caretAtStart
      ? TextEditingController.fromValue(
          TextEditingValue(
            text: widget.item.text,
            selection: const TextSelection.collapsed(offset: 0),
          ),
        )
      : TextEditingController(text: widget.item.text);

  /// The text the core was last told this row holds, or last told this row it
  /// holds: what leaving it would send.
  late String _lastWritten = widget.item.text;

  /// What was last handed to [onCommit]. Typing writes as it goes, so leaving a
  /// row usually has nothing left to send — and would still be the moment the
  /// line counts as added.
  late String _committed = widget.item.text;

  /// The newest revision this row has accounted for: the revision its own last
  /// write landed at, or the revision of the newest view it has taken. Every
  /// view at or below it is already reflected here.
  late int _mine = widget.rev;
  FocusNode get _focus => widget.focusNode;
  bool _submitting = false;
  bool _writing = false;

  /// A split is on its way to the core: it is this row's write, so the others
  /// wait behind it and no view is taken until it has landed.
  bool _splitting = false;
  String? _queuedText;
  Completer<void>? _writeDone;

  /// How many times this row has been changed by somebody else. Each one plays
  /// a short highlight, so an edit that landed is noticed without the row
  /// moving — which is what a flash is for.
  int _flash = 0;

  /// This row's own tick is on its way back as a view; landing it is not news.
  bool _checkedHere = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocusChange);
  }

  void _onFocusChange() {
    if (mounted) setState(() {});
    widget.onFocusChanged?.call(_focus.hasFocus);
    if (!_focus.hasFocus && !_submitting) {
      unawaited(_commit());
      // Leaving a row is the end of typing on it, so what was held for a pause
      // goes now: the next thing this person does is usually the next row, and
      // the other phone should not be a keystroke behind the whole list.
      widget.onSettled?.call();
    }
  }

  Future<void> _write(String text) async {
    if (_writing || _splitting) {
      _queuedText = text;
      return;
    }
    _writing = true;
    widget.onWriteStateChanged(true);
    final done = Completer<void>();
    _writeDone = done;
    try {
      String? next = text;
      while (next != null) {
        _queuedText = null;
        // What this field was showing when the edit was made. The core replays
        // the change onto whatever the line says by the time it arrives, so a
        // send that crosses somebody else's edit keeps both.
        final from = _lastWritten;
        final rev = await widget.onTextChanged(from, next);
        if (rev > _mine) _mine = rev;
        _lastWritten = next;
        next = _queuedText;
      }
    } on UnknownItemException {
      // The row was removed while this write was still on its way — holding
      // backspace past empty does exactly that. There is nothing left to type
      // into, so drop the write and whatever was queued behind it instead of
      // letting it escape as an unhandled exception.
      _queuedText = null;
    } finally {
      _writing = false;
      _writeDone = null;
      done.complete();
      widget.onWriteStateChanged(false);
    }
    // A view that came in while the queue was busy was passed over; look at
    // the latest now, in case it was someone else's.
    if (mounted) _consider(widget.item.text, widget.rev);
  }

  Future<void> _commit() async {
    final text = _controller.text;
    if (_writing) {
      _queuedText = text;
      await _writeDone?.future;
    } else if (text != _lastWritten) {
      await _write(text);
    }
    // Only a line that changed here is news. Opening a row and leaving it again
    // must not count as adding what was already in it, or every glance at a
    // list would make its suggestions louder.
    if (!mounted || _lastWritten == _committed) return;
    // After the write, so what is remembered is what the core holds rather than
    // a line that was on its way.
    _committed = _lastWritten;
    await widget.onCommit?.call(text);
  }

  Future<void> _submit() async {
    if (_submitting) return;
    // Where the caret is at Enter, read before anything can move it. A
    // selection is typed over, as any key would.
    final value = _controller.value;
    final text = value.text;
    final selection = value.selection;
    final start = selection.isValid
        ? selection.start.clamp(0, text.length)
        : text.length;
    final end = selection.isValid
        ? selection.end.clamp(0, text.length)
        : text.length;
    final head = text.substring(0, start);
    final tail = text.substring(end);
    if (tail.isNotEmpty && widget.onSplit != null) return _split(head, tail);
    if (widget.onSubmitted == null) {
      // A row that makes no new one at its end: Enter there is done, as it
      // always was.
      _focus.unfocus();
      return;
    }
    if (head != text) {
      _controller.value = TextEditingValue(
        text: head,
        selection: TextSelection.collapsed(offset: head.length),
      );
    }
    _submitting = true;
    try {
      // Not in turn: saving this row's text waits for its ID when it is one
      // Enter made, and the next row has to be there before the next letter.
      final saved = _commit();
      await widget.onSubmitted?.call();
      await saved;
    } finally {
      _submitting = false;
    }
  }

  /// Enter with words right of the caret: this row keeps [head], and [tail]
  /// goes to a new row after it, which has the keyboard from this moment on.
  ///
  /// The split is this row's write. It does not also go through [_write],
  /// which would send the shortened line separately from the new item: it
  /// waits for the writes already on their way, then sends the line as the
  /// core was last told it, so the core can replay the cut onto whatever the
  /// line says by then.
  Future<void> _split(String head, String tail) async {
    _submitting = true;
    _splitting = true;
    _controller.value = TextEditingValue(
      text: head,
      selection: TextSelection.collapsed(offset: head.length),
    );
    final finish = widget.onSplit!(tail);
    widget.onWriteStateChanged(true);
    try {
      while (_writing) {
        await _writeDone?.future;
      }
      final rev = await finish(_lastWritten, head);
      if (rev > _mine) _mine = rev;
      _lastWritten = head;
    } on UnknownItemException {
      // The row went while Enter was on its way; there is nothing to split.
    } finally {
      _splitting = false;
      _submitting = false;
      widget.onWriteStateChanged(false);
    }
    if (!mounted) return;
    final queued = _queuedText;
    if (queued != null) {
      _queuedText = null;
      await _write(queued);
    } else {
      _consider(widget.item.text, widget.rev);
    }
    // Enter is where a line counts as added, the same as leaving it.
    if (!mounted || _lastWritten == _committed) return;
    _committed = _lastWritten;
    await widget.onCommit?.call(_lastWritten);
  }

  @override
  void didUpdateWidget(_ItemRow old) {
    super.didUpdateWidget(old);
    // A tick is not typed, so a change to it came from somewhere else — unless
    // this row made the tap that is now coming back as a view.
    if (old.item.checked != widget.item.checked) {
      if (_checkedHere) {
        _checkedHere = false;
      } else {
        _flashRemote();
      }
    }
    _consider(widget.item.text, widget.rev);
  }

  /// The view's text arrived at [rev]. Take it unless it is this row's own
  /// typing coming back, and keep the caret where the person left it when it is
  /// not.
  ///
  /// Unlike the body, a line is taken at once rather than after a pause. An
  /// item's text is one string, not a text CRDT: a stale string written after
  /// somebody else's edit replaces their words. Taking theirs immediately is
  /// what makes the next keystroke build on it. What keeps a line calm is that
  /// the relay now sends whole batches ([typingGrace] covers the body), so it
  /// moves in words rather than letters.
  ///
  /// While a send is in flight every view is passed over: one of them may be
  /// older than what is in the field, and adopting it would wind the text back
  /// mid-word. [_write] looks again at the latest one when it finishes.
  void _consider(String text, int rev) {
    if (_writing || _splitting) return;
    if (isOwnEcho(rev: rev, mine: _mine, text: text, shown: _lastWritten)) {
      return;
    }
    _mine = rev;
    // Someone else's change, or theirs merged with this row's: either way it is
    // what the core holds now, and what leaving this row would send from.
    _lastWritten = text;
    if (text == _controller.text) return;
    _flashRemote();
    adoptText(_controller, text);
  }

  /// Point out, gently, that this row changed somewhere else.
  void _flashRemote() {
    if (!mounted) {
      _flash++;
      return;
    }
    setState(() => _flash++);
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusChange);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final tile = ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      minLeadingWidth: 0,
      dense: true,
      visualDensity: VisualDensity.compact,
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.reorderIndex != null)
            ReorderableDragStartListener(
              index: widget.reorderIndex!,
              child: const SizedBox(
                width: 40,
                height: 48,
                child: Icon(Icons.drag_handle),
              ),
            )
          else
            const SizedBox(width: 40),
          Checkbox(
            key: Key('check:${item.id}'),
            value: item.checked,
            onChanged: (checked) {
              _checkedHere = true;
              widget.onChecked(checked);
            },
          ),
        ],
      ),
      title: Focus(
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.backspace &&
              _controller.text.isEmpty) {
            unawaited(widget.onBackspaceEmpty());
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: TextField(
          key: Key('text:${widget.fieldId}'),
          controller: _controller,
          focusNode: _focus,
          textInputAction: widget.onSubmitted == null
              ? null
              : TextInputAction.next,
          decoration: const InputDecoration(
            border: InputBorder.none,
            isDense: true,
          ),
          style: item.checked
              ? TextStyle(
                  decoration: TextDecoration.lineThrough,
                  color: Theme.of(context).disabledColor,
                )
              : null,
          onChanged: _write,
          onSubmitted: widget.onSubmitted == null && widget.onSplit == null
              ? (_) => _commit()
              : (_) => _submit(),
          // Enter moves the keyboard to the item it makes, and nowhere else.
          // Flutter's default for `next` would move it at once to whatever
          // field happens to come next, and for `done` it would close the
          // keyboard before a split could hand it to the new row.
          onEditingComplete:
              widget.onSubmitted == null && widget.onSplit == null
              ? null
              : () {},
        ),
      ),
      trailing: _focus.hasFocus
          ? IconButton(
              key: Key('delete:${item.id}'),
              icon: const Icon(Icons.close),
              tooltip: 'Delete',
              onPressed: widget.onDelete,
            )
          : null,
    );
    if (_flash == 0) return tile;
    // A change that landed here from another device: a short wash of the
    // accent colour, then back to nothing. Keyed on the count so each new
    // change restarts it.
    return TweenAnimationBuilder<double>(
      key: ValueKey('flash:${item.id}:$_flash'),
      tween: Tween(begin: 1, end: 0),
      duration: const Duration(milliseconds: 900),
      builder: (context, t, child) => ColoredBox(
        color: Theme.of(
          context,
        ).colorScheme.primary.withValues(alpha: 0.08 * t),
        child: child,
      ),
      child: tile,
    );
  }
}

class _ContentShareDialog extends StatefulWidget {
  const _ContentShareDialog({required this.text, required this.format});

  final String text;
  final String format;

  @override
  State<_ContentShareDialog> createState() => _ContentShareDialogState();
}

class _ContentShareDialogState extends State<_ContentShareDialog> {
  bool _fallback = false;

  Future<void> _share() async {
    final shared = await shareContent(widget.text);
    if (!mounted) return;
    if (shared) {
      Navigator.of(context).pop();
    } else {
      setState(() => _fallback = true);
    }
  }

  Future<void> _copy() async {
    try {
      await Clipboard.setData(ClipboardData(text: widget.text));
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).pop();
      messenger?.showSnackBar(const SnackBar(content: Text('Content copied')));
    } catch (_) {
      if (mounted) setState(() => _fallback = true);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('Share as ${widget.format}'),
    content: SizedBox(
      width: 440,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_fallback)
              const Padding(
                padding: EdgeInsets.only(bottom: 12),
                child: Text(
                  'Sharing or clipboard access is unavailable. Select and copy the content below.',
                ),
              ),
            SelectableText(
              widget.text.isEmpty ? 'This note has no content.' : widget.text,
              key: const Key('share-content-preview'),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        key: const Key('share-content-native'),
        onPressed: widget.text.isEmpty ? null : _share,
        child: const Text('Share'),
      ),
      TextButton(
        key: const Key('copy-note-content'),
        onPressed: widget.text.isEmpty ? null : _copy,
        child: const Text('Copy'),
      ),
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Done'),
      ),
    ],
  );
}

/// How a row asks for a split: given the words right of the caret, the screen
/// draws the new row at once and hands back how to finish once the row's own
/// writes have landed. See [_NoteScreenState._splitItemAt].
typedef _Split =
    Future<int> Function(String from, String head) Function(String tail);

/// An item Enter has made, drawn before the core has answered for it.
class _PendingItem {
  _PendingItem(this.key, this.after, {this.text = ''});

  /// The stand-in ID the row is drawn under until the core's arrives.
  final String key;

  /// The item — or stand-in — it was made after.
  final String after;

  /// What it starts with: nothing for Enter at the end of a line, the words
  /// right of the caret for Enter in the middle of one.
  final String text;

  final Completer<String> id = Completer<String>();

  /// Moved into place in the core, so the core's view will show it there.
  bool placed = false;
}

/// What one drawn row of a checklist is.
enum _ListRowKind {
  /// A section heading: no checkbox, and the rows under it belong to it.
  heading,

  /// Something still to do.
  item,

  /// The lines this note offers back, above the row that makes the next item.
  suggestions,

  /// The row that makes the next item.
  add,

  /// The row that makes the next section heading.
  addSection,

  /// The foldable block of items already crossed off.
  crossedHeader,

  /// One crossed-off item, on its way to the block.
  crossedItem,
}

/// One row of a checklist, as [_NoteScreenState._listRows] worked it out.
class _ListRow {
  const _ListRow(
    this.kind, {
    this.item,
    this.folded = false,
    this.done = 0,
    this.total = 0,
    this.reorderIndex,
    this.section,
  });

  final _ListRowKind kind;
  final ItemView? item;

  /// Whether the heading's section is folded away on this device.
  final bool folded;

  /// How many of the section's rows are crossed off, and how many there are.
  final int done;
  final int total;

  /// The row's place among the list's children, for the drag handle. Null on
  /// rows that cannot be dragged.
  final int? reorderIndex;

  /// The heading a crossed-off row came from, for the block at the bottom.
  final String? section;
}

/// A section heading: a bold, editable line with a fold and a counter, and the
/// rows under it are its own until the next heading.
///
/// It is an ordinary item with a flag ([ADR 0037]../../docs/decisions.md#adr-0037),
/// so it is not drawn by [_ItemRow] only because what the checkbox does is
/// different here: folding, not ticking.
class _HeadingRow extends StatefulWidget {
  const _HeadingRow({
    super.key,
    required this.item,
    required this.focusNode,
    required this.folded,
    required this.done,
    required this.total,
    required this.core,
    required this.onFold,
    required this.onTurnIntoItem,
    required this.onRemove,
  });

  final ItemView item;

  /// The screen's node for this row, so that "make a section and put the caret
  /// in it" reaches the field the row is drawn with. The screen disposes them.
  final FocusNode focusNode;
  final bool folded;
  final int done;
  final int total;
  final NoteCore core;
  final VoidCallback onFold;
  final VoidCallback onTurnIntoItem;
  final VoidCallback onRemove;

  @override
  State<_HeadingRow> createState() => _HeadingRowState();
}

class _HeadingRowState extends State<_HeadingRow> {
  late final _controller = TextEditingController(text: widget.item.text);
  FocusNode get _focus => widget.focusNode;

  /// The text the core was last told this heading holds, or last told it holds.
  late String _last = widget.item.text;
  bool _writing = false;
  String? _queued;

  @override
  void didUpdateWidget(_HeadingRow old) {
    super.didUpdateWidget(old);
    // Somebody else renamed it while this screen was not typing in it.
    if (_writing || _focus.hasFocus) return;
    if (widget.item.text == _last) return;
    _last = widget.item.text;
    _controller.text = _last;
  }

  Future<void> _write(String text) async {
    if (_writing) {
      _queued = text;
      return;
    }
    _writing = true;
    try {
      String? next = text;
      while (next != null) {
        _queued = null;
        try {
          // An edit, not a write: a partner typing in the same heading keeps
          // their words.
          await widget.core.editItemText(widget.item.id, _last, next);
        } on UnknownItemException {
          // The heading was removed while this was on its way.
          _queued = null;
          break;
        }
        _last = next;
        next = _queued;
      }
    } finally {
      _writing = false;
    }
  }

  @override
  void dispose() {
    // The node is the screen's, and the screen disposes it with the others.
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final complete = widget.total > 0 && widget.done == widget.total;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      minLeadingWidth: 0,
      dense: true,
      visualDensity: VisualDensity.compact,
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(width: 40),
          IconButton(
            key: Key('fold:${widget.item.id}'),
            icon: Icon(widget.folded ? Icons.expand_more : Icons.expand_less),
            tooltip: widget.folded ? 'Show section' : 'Hide section',
            onPressed: widget.onFold,
          ),
        ],
      ),
      title: TextField(
        key: Key('heading-text:${widget.item.id}'),
        controller: _controller,
        focusNode: _focus,
        decoration: const InputDecoration(
          border: InputBorder.none,
          isDense: true,
        ),
        style: theme.textTheme.titleMedium?.copyWith(
          fontWeight: FontWeight.w600,
          color: complete ? theme.disabledColor : null,
        ),
        onChanged: _write,
        onSubmitted: (_) => _write(_controller.text),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '${widget.done} of ${widget.total}',
            key: Key('count:${widget.item.id}'),
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          PopupMenuButton<VoidCallback>(
            key: Key('heading-menu:${widget.item.id}'),
            icon: const Icon(Icons.more_horiz, size: 20),
            onSelected: (action) => action(),
            itemBuilder: (context) => [
              PopupMenuItem(
                key: Key('turn-into-item:${widget.item.id}'),
                value: widget.onTurnIntoItem,
                child: const Text('Turn into item'),
              ),
              PopupMenuItem(
                key: Key('remove-heading:${widget.item.id}'),
                value: widget.onRemove,
                child: const Text('Remove heading'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// A crossed-off row, labelled with the section it was crossed off in, so a
/// tick does not lose the aisle it came from.
class _CrossedInSection extends StatelessWidget {
  const _CrossedInSection({
    super.key,
    required this.section,
    required this.child,
  });

  final String section;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(56, 4, 16, 0),
        child: Text(
          section,
          key: ValueKey('crossed-section:$section'),
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      child,
    ],
  );
}
