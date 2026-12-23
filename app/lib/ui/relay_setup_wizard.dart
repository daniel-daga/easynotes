/// Setting up a relay: an address, then its access key, then the handshake
/// that proves the relay is there — before anything is committed.
///
/// The same flow is used everywhere a relay is chosen: the first run connects
/// to one, Settings connects to another or changes the key of the one in use.
/// Nothing is committed until the handshake passes, so an abort leaves the
/// collection where it was.
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../core/default_relay.dart';
import '../core/note_library.dart'
    show OldRelayReport, RelayMovePreview, RelayMoveReport;
import '../core/relay_profiles.dart';
import '../core/relay_session.dart'
    show
        OldRelayReach,
        RelayMovePlan,
        RelayMoveSteps,
        SyncNotStartedAfterMove,
        SyncSetupCancelled;
import 'attachments.dart' show formatSize;
import 'relay_address.dart';

/// What the wizard was opened to do.
enum RelaySetupMode {
  /// Use the first relay for a collection that has none. Offers to take the
  /// notes on this device with it.
  connect,

  /// Move to another relay. Each relay has notes and an account of its own.
  switchServer,

  /// Check a new access key for the relay already in use, then keep it.
  accessKey,

  /// Take this collection — notes, account, photos — to another relay
  /// (ADR 0040). Works when the relay in use is gone.
  moveCollection,
}

enum _Step { url, access, verify, move, confirmMove, moved }

/// The path from "Set up sync" to a connected relay.
///
/// The address comes first because the key may arrive inside it, and the
/// handshake comes last because it is the only thing that can prove the first
/// two were right.
///
/// Pops with `true` once the relay is verified and selected, and with `false`
/// or null when the person gives up.
class RelaySetupWizard extends StatefulWidget {
  RelaySetupWizard({
    super.key,
    required this.onSwitchRelay,
    required this.onVerifyRelay,
    this.onSetAccess,
    this.onMoveLocalToRelay,
    this.onMoveToRelay,
    this.onClearOldRelay,
    this.onRemoveCollection,
    this.onExportNotes,
    this.onSaveBackup,
    this.moveSteps,
    this.mode = RelaySetupMode.connect,
    this.profile,
    this.profiles = const [],
    this.hasLocalNotes = false,
    this.preset,
    this.defaultRelay,
    this.initialUrl,
    bool? servedOverHttps,
    bool? mobileRelease,
  }) : assert(
         mode != RelaySetupMode.accessKey ||
             (onSetAccess != null && profile?.url != null),
         'changing a key needs a relay and somewhere to keep the key',
       ),
       assert(
         mode != RelaySetupMode.moveCollection ||
             (onMoveToRelay != null && profile?.url != null),
         'a move needs a relay to move from and a way to move',
       ),
       assert(
         preset == null || mode == RelaySetupMode.connect,
         'a preconfigured relay is only ever a first connection',
       ),
       servedOverHttps = servedOverHttps ?? platformServedOverHttps,
       mobileRelease = mobileRelease ?? platformMobileRelease;

  /// Select the relay at a canonical URL, keeping [access] as its key.
  final Future<void> Function(String?, {String? access}) onSwitchRelay;

  /// Prove the address and key to the relay without committing anything.
  final Future<void> Function(String url, {String? access}) onVerifyRelay;

  /// Keep [access] for the relay already in use, or forget it when null. Only
  /// needed in [RelaySetupMode.accessKey].
  final Future<void> Function(String?)? onSetAccess;

  /// Assign the current local collection to a new relay, keeping its notes.
  /// Never offered for a destination that already exists.
  final Future<void> Function(String, {String? access})? onMoveLocalToRelay;

  /// Move this collection to the relay at a canonical URL. Only needed in
  /// [RelaySetupMode.moveCollection].
  final Future<RelayMoveReport> Function(String, {String? access})?
  onMoveToRelay;

  /// Delete the copy on the server just moved away from, given its address
  /// and key (ADR 0040 §6). Offered after a move, and only when this device
  /// was up to date with that server when it left.
  final Future<OldRelayReport> Function(String, {String? access})?
  onClearOldRelay;

  /// Remove a collection from this device, offered after its notes went into
  /// another collection of the same account (ADR 0040 §9).
  final Future<void> Function(RelayProfile)? onRemoveCollection;

  /// Save a readable copy of every note first, offered before a move. Null
  /// where there is nowhere to save one.
  final Future<void> Function()? onExportNotes;

  /// Save an encrypted backup file first (ADR 0041), offered before a move
  /// beside the readable copy. Null where there is nowhere to save one.
  final Future<void> Function()? onSaveBackup;

  /// For [RelaySetupMode.moveCollection]: ask the old server and count what
  /// goes before the move is confirmed, and fetch the attachments it would
  /// leave behind (ADR 0040 §1, §7). Without it the move is offered without
  /// counts.
  final RelayMoveSteps? moveSteps;

  final RelaySetupMode mode;

  /// The profile in use: its address is what an access key belongs to, and
  /// it is what "already using this server" compares against.
  final RelayProfile? profile;

  /// The saved profiles, so that "this server starts empty" is only said
  /// about a server that does.
  final List<RelayProfile> profiles;

  /// Whether the current collection has notes that "move my notes" could
  /// take along. A first run with an empty grid is not asked a question about
  /// notes that do not exist.
  final bool hasLocalNotes;

  /// A browser page served over HTTPS can only reach a relay with TLS; a
  /// released phone app likewise.
  final bool servedOverHttps;

  /// A released phone app cannot reach a relay without TLS either.
  final bool mobileRelease;

  /// The relay this build comes with, when the person chose it. Its address
  /// and key are already known, so the wizard starts at the handshake: no
  /// address field, no key field, and neither is ever shown.
  final DefaultRelay? preset;

  /// The relay this build comes with, for [RelaySetupMode.moveCollection]:
  /// offered as a destination beside the servers this device already has
  /// notes on, with its own key, which the person never sees or types.
  final DefaultRelay? defaultRelay;

  /// An address to start the address field with: where the account says its
  /// notes went, when this device follows a move (ADR 0040 §5). Only filled
  /// in; the person still confirms it, and gives its key.
  final String? initialUrl;

  @override
  State<RelaySetupWizard> createState() => _RelaySetupWizardState();
}

class _RelaySetupWizardState extends State<RelaySetupWizard> {
  final _form = GlobalKey<FormState>();
  final _url = TextEditingController();
  final _access = TextEditingController();

  late _Step _step = widget.preset != null
      ? _Step.verify
      : switch (widget.mode) {
          RelaySetupMode.accessKey => _Step.access,
          _ => _Step.url,
        };

  /// The address as read at step one, and the key as read at step two. Both
  /// survive a failed verification so a retry does not start over.
  String? _canonical;
  String? _accessKey;

  bool _busy = false;
  String? _error;
  String _failureTitle = 'Could not connect to this sync server';

  @override
  void initState() {
    super.initState();
    if (widget.mode == RelaySetupMode.accessKey) {
      _canonical = widget.profile?.url;
      _accessKey = widget.profile?.access;
    }
    if (widget.initialUrl case final url?) _url.text = url;
    final preset = widget.preset;
    if (preset != null) {
      // Straight to the handshake, which starts once the first frame is up:
      // there is nothing to fill in.
      _canonical = preset.url;
      _accessKey = preset.access;
      _busy = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _busy = false;
        _verify();
      });
    }
  }

  /// Whether this is the preconfigured relay, whose address and key are not
  /// the person's to see or change here.
  bool get _preset => widget.preset != null;

  @override
  void dispose() {
    _url.dispose();
    _access.dispose();
    super.dispose();
  }

  bool get _changingKey => widget.mode == RelaySetupMode.accessKey;

  bool get _moving => widget.mode == RelaySetupMode.moveCollection;

  /// What the finished move did, for the last step.
  RelayMoveReport? _report;

  /// How the old server answered and what the move would take, once asked;
  /// whether that is being asked now.
  RelayMovePlan? _plan;
  bool _planning = false;

  /// While and after fetching the attachments the move would leave behind:
  /// what is still missing, whether it is going on, whether the person asked
  /// it to stop, and whether asking for them failed outright.
  RelayMovePreview? _fetchLeft;
  bool _fetching = false;
  bool _stopFetching = false;
  bool _fetchFailed = false;

  /// The profile as it was before the move: the old server's address and
  /// key, for deleting the copy there.
  RelayProfile? _movedFrom;

  /// What deleting the copy on the old server did, once it has.
  OldRelayReport? _cleared;

  /// Why deleting the copy on the old server failed, if it did.
  String? _clearError;

  /// Whether the old collection has been removed from this device, after a
  /// move into another one; and why that failed, if it did.
  bool _removedOld = false;
  String? _removeError;

  /// The servers a move can go to without typing an address or a key: those
  /// this device already has notes on, and the relay this build comes with.
  /// Never the one in use. Only offered when moving.
  List<({String url, String? access, bool hasNotes})> get _knownServers {
    if (!_moving) return const [];
    final current = widget.profile?.url;
    final known = <({String url, String? access, bool hasNotes})>[];
    for (final profile in widget.profiles) {
      final url = profile.url;
      if (url == null || url == current || known.any((k) => k.url == url)) {
        continue;
      }
      known.add((url: url, access: profile.access, hasNotes: true));
    }
    final builtIn = widget.defaultRelay;
    if (builtIn != null &&
        builtIn.url != current &&
        !known.any((k) => k.url == builtIn.url)) {
      known.add((url: builtIn.url, access: builtIn.access, hasNotes: false));
    }
    return known;
  }

  /// The server in [_knownServers] at [url], if it is one.
  ({String url, String? access, bool hasNotes})? _knownAt(String? url) =>
      url == null ? null : _knownServers.where((k) => k.url == url).firstOrNull;

  /// Move to a server this device already knows: its address and key are
  /// known, so the wizard goes straight to the handshake.
  void _pickKnown(({String url, String? access, bool hasNotes}) server) {
    if (_busy) return;
    _canonical = server.url;
    _accessKey = server.access;
    _failureTitle = 'Could not connect to this sync server';
    setState(() {
      _step = _Step.verify;
      _error = null;
    });
    _verify();
  }

  /// Whether the server being moved to already has notes on this device:
  /// they are moved into, if they are the same account's.
  bool get _intoExisting =>
      _canonical != null && widget.profiles.any((p) => p.url == _canonical);

  /// Whether to offer deleting the copy on the server just left: only when
  /// this device had everything that server held as it left, since nothing
  /// else can tell what only that server has.
  bool get _offersClear =>
      widget.onClearOldRelay != null &&
      _report?.caughtUp == true &&
      _movedFrom?.url != null;

  static String _hostOf(String url) {
    final host = Uri.tryParse(url)?.host;
    return host == null || host.isEmpty ? url : host;
  }

  /// The host of the relay this collection is on now: what a person knows it
  /// by.
  String get _currentHost {
    final url = widget.profile?.url ?? '';
    final host = Uri.tryParse(url)?.host;
    return host == null || host.isEmpty ? url : host;
  }

  String get _title => switch (_step) {
    _Step.url => switch (widget.mode) {
      RelaySetupMode.switchServer => 'Switch sync server',
      RelaySetupMode.moveCollection => 'Move to another server',
      _ => 'Sync server address',
    },
    _Step.access => 'Sync server access key',
    _Step.verify =>
      _changingKey
          ? 'Checking access key'
          : _preset
          ? 'Turning on sync'
          : 'Connecting',
    _Step.move => 'Your notes',
    _Step.confirmMove => 'Move to another server',
    _Step.moved => 'Moved',
  };

  /// The host of the address being connected to: what a person recognises.
  String? get _host {
    final url = _canonical;
    if (url == null || _preset) return null;
    final host = Uri.tryParse(url)?.host;
    return host == null || host.isEmpty ? url : host;
  }

  /// Whether the current local collection can go to the new relay rather than
  /// leaving it behind.
  bool get _canOfferMove {
    final move = widget.onMoveLocalToRelay;
    final url = _canonical;
    return widget.mode == RelaySetupMode.connect &&
        widget.profile?.url == null &&
        widget.hasLocalNotes &&
        move != null &&
        url != null &&
        !widget.profiles.any((profile) => profile.url == url);
  }

  String? _validateUrl(String? value) {
    final error = relayAddressError(
      value,
      servedOverHttps: widget.servedOverHttps,
      mobileRelease: widget.mobileRelease,
    );
    if (error != null) return error;
    // A typed address that is the one already in use has nowhere to switch
    // to: saying so here is kinder than a spinner and a screen that does not
    // change.
    if ((widget.mode == RelaySetupMode.switchServer || _moving) &&
        _canonicalOr(value) == widget.profile?.url) {
      return 'You are already using this sync server.';
    }
    // A server this device already has notes on is moved into, if they are
    // the same account's (ADR 0040 §9); the move itself checks that.
    return null;
  }

  /// [value] as a canonical relay address, without throwing: validation has
  /// already accepted it.
  static String? _canonicalOr(String? value) {
    try {
      return parseRelayLink(value ?? '').url;
    } on FormatException {
      return null;
    }
  }

  String? _validateAccess(String? value) =>
      readAccessKey(value ?? '', relay: _canonical).error;

  /// A key on its own, or a relay link carrying one for the address already
  /// given.
  ({String? key, String? error}) _readAccess(String input) =>
      readAccessKey(input, relay: _canonical);

  /// Read the address, and carry an access key that came inside a relay link
  /// into the next step rather than asking for it again.
  void _submitUrl() {
    if (_busy) return;
    if (!(_form.currentState?.validate() ?? false)) return;
    final link = parseRelayLink(_url.text);
    // A key belongs to one address: one pasted for another relay must not be
    // offered to this one.
    if (_canonical != null && link.url != _canonical) {
      _access.clear();
    }
    // A server this device already knows needs no key typed: it has one, or
    // the build does. A link that brings its own key still asks, so the
    // person sees which key is used.
    if (link.access == null) {
      if (_knownAt(link.url) case final known?) {
        _pickKnown(known);
        return;
      }
    }
    _canonical = link.url;
    if (link.access != null) {
      _access.text = link.access!;
    }
    setState(() => _step = _Step.access);
  }

  void _submitAccess() {
    if (_busy) return;
    if (!(_form.currentState?.validate() ?? false)) return;
    final read = _readAccess(_access.text);
    _accessKey = read.key;
    _failureTitle = _changingKey
        ? 'Could not check this access key'
        : 'Could not connect to this sync server';
    setState(() {
      _step = _Step.verify;
      _error = null;
    });
    _verify();
  }

  /// Prove the relay, then commit. A failure at either point stays on the
  /// verification screen with the words that came back.
  Future<void> _verify() async {
    if (_busy) return;
    final url = _canonical;
    if (url == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.onVerifyRelay(url, access: _accessKey);
    } on Object catch (error) {
      _fail(error);
      return;
    }
    if (_changingKey) {
      try {
        await widget.onSetAccess!(_accessKey);
      } on Object catch (error) {
        _failureTitle = 'Could not save the access key';
        _fail(error);
        return;
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
      return;
    }
    if (_moving) {
      // Nothing is committed yet: say what will happen, and offer a copy
      // first, now that the server has answered.
      if (!mounted) return;
      setState(() {
        _busy = false;
        _step = _Step.confirmMove;
      });
      unawaited(_planMove());
      return;
    }
    if (_canOfferMove) {
      // Nothing is committed yet: the notes that would come along are a
      // choice, and it comes after the server has answered.
      if (!mounted) return;
      setState(() {
        _busy = false;
        _step = _Step.move;
      });
      return;
    }
    await _commit(move: false);
  }

  /// Whether this screen is still the one to leave. The app leaves every
  /// screen over the note list once the library under them was replaced, and
  /// a pop from here after that would take the note list away.
  bool get _onTop => ModalRoute.of(context)?.isCurrent ?? true;

  Future<void> _commit({required bool move}) async {
    final url = _canonical;
    if (url == null) return;
    setState(() {
      _busy = true;
      _error = null;
      _failureTitle = move
          ? 'Could not move your notes'
          : 'Could not switch to this sync server';
    });
    try {
      if (move) {
        await widget.onMoveLocalToRelay!(url, access: _accessKey);
      } else {
        await widget.onSwitchRelay(url, access: _accessKey);
      }
    } on SyncSetupCancelled {
      // The person backed out of the account step before an account existed.
      // Nothing was committed, so this is a choice rather than a failure:
      // return to the address they can change or leave. A preconfigured
      // relay has no address to return to, so it returns to the choice that
      // opened it.
      if (!mounted || !_onTop) return;
      if (_preset) {
        Navigator.of(context).pop(false);
        return;
      }
      setState(() {
        _busy = false;
        _step = _Step.url;
        _error = null;
      });
      return;
    } on SyncNotStartedAfterMove catch (error) {
      // The move is already written: retrying it cannot work, so this is
      // reported and closed, not offered again.
      _fail(error, moved: true);
      return;
    } on Object catch (error) {
      // Nothing was written, so the move can be tried again.
      _fail(error);
      return;
    }
    if (!mounted || !_onTop) return;
    Navigator.of(context).pop(true);
  }

  /// Ask the old server whether it answers and count what the move takes,
  /// for the confirmation to say. Nothing changes; a failure leaves the move
  /// offered without counts.
  Future<void> _planMove() async {
    final steps = widget.moveSteps;
    if (steps == null || _planning) return;
    setState(() {
      _planning = true;
      _plan = null;
      _fetchLeft = null;
      _fetchFailed = false;
    });
    RelayMovePlan? plan;
    try {
      plan = await steps.plan();
    } on Object catch (error) {
      debugPrint('could not count what a move takes: $error');
    }
    if (!mounted) return;
    setState(() {
      _planning = false;
      _plan = plan;
    });
  }

  /// Fetch the attachments the move would leave behind from the old server,
  /// until they are all here, the person stops it, or nothing more arrives.
  Future<void> _fetchAttachments() async {
    final steps = widget.moveSteps;
    if (steps == null || _fetching) return;
    setState(() {
      _fetching = true;
      _stopFetching = false;
    });
    RelayMovePreview? left;
    try {
      left = await steps.fetchAttachments(
        onProgress: (now) {
          if (mounted) setState(() => _fetchLeft = now);
        },
        stop: () => _stopFetching || !mounted,
      );
    } on Object catch (error) {
      debugPrint('could not fetch attachments before a move: $error');
    }
    if (!mounted) return;
    setState(() {
      _fetching = false;
      _fetchFailed = left == null;
      if (left != null) _fetchLeft = left;
    });
  }

  /// Move this collection, then say how it went. A failure before the
  /// address was written can be tried again; one after it cannot, and is
  /// reported and closed.
  Future<void> _moveCollection() async {
    final url = _canonical;
    if (url == null || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _failureTitle = 'Could not move your notes';
    });
    final RelayMoveReport report;
    final from = widget.profile;
    try {
      report = await widget.onMoveToRelay!(url, access: _accessKey);
    } on SyncNotStartedAfterMove catch (error) {
      _fail(error, moved: true);
      return;
    } on Object catch (error) {
      _fail(error);
      return;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _report = report;
      _movedFrom = from;
      _step = _Step.moved;
    });
  }

  /// Delete the copy on the server just left, once the person has confirmed
  /// that every device has moved. A failure deletes nothing that matters and
  /// can be tried again.
  Future<void> _clearOldRelay() async {
    final from = _movedFrom;
    final url = from?.url;
    if (from == null || url == null || _busy) return;
    final old = _hostOf(url);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        key: const Key('relay-clear-old-confirm'),
        title: Text('Delete the copy on $old?'),
        content: Text(
          'Do this once all your devices have moved. A device still on $old '
          'keeps its notes but stops syncing until it moves too.\n\n'
          'Lists you share with others stay on $old for them. Your notes '
          'cannot be moved back to $old afterwards.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('relay-clear-old-delete'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _clearError = null;
    });
    try {
      final cleared = await widget.onClearOldRelay!(url, access: from.access);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _cleared = cleared;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _clearError = error is StateError ? error.message.toString() : '$error';
      });
    }
  }

  /// A move that failed after it was written: the collection is this relay's
  /// now, so there is nothing to retry here.
  bool _moveFailed = false;

  void _fail(Object error, {bool moved = false}) {
    if (!mounted) return;
    setState(() {
      _busy = false;
      _step = _Step.verify;
      _moveFailed = moved;
      _error = error is StateError ? error.message.toString() : '$error';
    });
  }

  /// Where "go back and try again" goes: the step whose answer was wrong.
  _Step get _retryStep => _changingKey
      ? _Step.access
      : _preset
      ? _Step.verify
      : _Step.url;

  /// Back one step, or out of the setup from the first.
  void _back() {
    if (_busy) return;
    if (_preset) {
      // Every step of a preconfigured setup is before the commit, and there
      // is no address step to go back to.
      Navigator.of(context).pop(false);
      return;
    }
    switch (_step) {
      case _Step.verify:
        setState(() {
          _step = _retryStep;
          _error = null;
        });
      case _Step.move:
      case _Step.confirmMove:
        setState(() => _step = _Step.url);
      case _Step.moved:
        Navigator.of(context).pop(true);
      case _Step.access:
        if (_changingKey) {
          Navigator.of(context).pop(false);
        } else {
          setState(() => _step = _Step.url);
        }
      case _Step.url:
        Navigator.of(context).pop(false);
    }
  }

  void _abort() => Navigator.of(context).pop(false);

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: (_step == _Step.url || _preset) && !_busy,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) _back();
    },
    child: Scaffold(
      appBar: AppBar(
        title: Text(_title),
        leading: _step == _Step.url && !_preset
            ? const BackButton()
            : IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: 'Back',
                onPressed: _busy ? null : _back,
              ),
      ),
      body: switch (_step) {
        _Step.url => _urlBody(),
        _Step.access => _accessBody(),
        _Step.verify => _verifyBody(),
        _Step.move => _moveBody(),
        _Step.confirmMove => _confirmMoveBody(),
        _Step.moved => _movedBody(),
      },
    ),
  );

  Widget _urlBody() => Form(
    key: _form,
    child: ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Text(switch (widget.mode) {
          RelaySetupMode.switchServer =>
            'Each sync server has notes and an account of its own. '
                'Switching opens that collection; your notes here stay '
                'in this one.',
          RelaySetupMode.moveCollection =>
            'Your notes, account, labels, reminders and photos move from '
                '$_currentHost to the server you enter here. This works '
                'even if $_currentHost is no longer available.',
          _ =>
            'EasyNotes does not provide a sync server. Get an address '
                'from your organization or a sync server provider.',
        }, key: const Key('relay-setup-intro')),
        if (_knownServers case final known when known.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text(
            'Servers you already use',
            key: const Key('relay-move-known-title'),
            style: Theme.of(context).textTheme.titleSmall,
          ),
          for (final server in known)
            ListTile(
              key: Key('relay-move-known-${server.url}'),
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.dns_outlined),
              title: Text(_hostOf(server.url)),
              subtitle: Text(
                server.hasNotes
                    ? 'This device already has notes there.'
                    : 'The sync server this app comes with.',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _busy ? null : () => _pickKnown(server),
            ),
          const SizedBox(height: 8),
          const Text('Or enter the address of another server:'),
        ],
        const SizedBox(height: 16),
        TextFormField(
          key: const Key('relay-setup-url'),
          controller: _url,
          // With servers to pick from, a keyboard over them is in the way.
          autofocus: _knownServers.isEmpty,
          keyboardType: TextInputType.url,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: 'Server address',
            hintText: 'https://sync.example.com',
            helperText:
                'Use the same server as the people you share notes with.',
            helperMaxLines: 2,
          ),
          validator: _validateUrl,
          onFieldSubmitted: (_) => _submitUrl(),
        ),
        const SizedBox(height: 24),
        FilledButton(
          key: const Key('relay-setup-url-continue'),
          onPressed: _submitUrl,
          child: const Text('Continue'),
        ),
      ],
    ),
  );

  Widget _accessBody() => Form(
    key: _form,
    child: ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Text(
          'Server: ${_canonical ?? ''}',
          key: const Key('relay-setup-address'),
        ),
        const SizedBox(height: 16),
        if (_changingKey)
          const Text(
            'The new key is checked with the server before it is saved. '
            'Leave the field empty to remove the key.',
            key: Key('relay-setup-access-help'),
          )
        else ...[
          const Text(
            'If whoever runs the server gave you an access key, enter it here. '
            'Leave it empty for a server anyone may use.',
            key: Key('relay-setup-access-help'),
          ),
          if (!_moving)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _destinationExists
                    ? 'This server already has a collection saved here. Its '
                          'notes open once you connect.'
                    : 'This server starts with an empty collection.',
                key: const Key('relay-setup-destination'),
              ),
            ),
        ],
        const SizedBox(height: 16),
        TextFormField(
          key: const Key('relay-setup-access'),
          controller: _access,
          autofocus: true,
          autocorrect: false,
          obscureText: true,
          enableSuggestions: false,
          decoration: const InputDecoration(
            labelText: 'Access key (optional)',
            helperText:
                'A server link includes the key and can be pasted here.',
            helperMaxLines: 2,
          ),
          validator: _validateAccess,
          onFieldSubmitted: (_) => _submitAccess(),
        ),
        const SizedBox(height: 24),
        FilledButton(
          key: const Key('relay-setup-access-continue'),
          onPressed: _submitAccess,
          child: const Text('Connect'),
        ),
        if (_changingKey && widget.profile?.access != null) ...[
          const SizedBox(height: 8),
          TextButton(
            key: const Key('relay-setup-access-remove'),
            onPressed: _busy ? null : _removeAccess,
            child: const Text('Remove access key'),
          ),
        ],
      ],
    ),
  );

  bool get _destinationExists =>
      widget.profiles.any((profile) => profile.url == _canonical);

  /// Forget the key of the relay in use, after saying what that means. No
  /// verification: there is no key to verify, and the next sync reports a
  /// server that insists on one.
  Future<void> _removeAccess() async {
    final remove = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove access key?'),
        content: const Text(
          'The server will be used without a key. If it asks for one, sync '
          'stops until you enter it again.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('relay-setup-access-remove-confirm'),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (remove != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.onSetAccess!(null);
    } on Object catch (error) {
      _failureTitle = 'Could not remove the access key';
      _fail(error);
      return;
    }
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  Widget _verifyBody() {
    if (_busy) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 24),
              Text(
                _preset
                    ? 'Checking the sync server…'
                    : 'Checking ${_canonical ?? ''}…',
                key: const Key('relay-setup-checking'),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                _preset
                    ? 'This confirms the sync server is reachable.'
                    : 'This confirms the server is reachable and accepts your '
                          'access key.',
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Icon(
          Icons.cloud_off_outlined,
          size: 48,
          color: Theme.of(context).colorScheme.error,
        ),
        const SizedBox(height: 16),
        Text(
          _failureTitle,
          key: const Key('relay-setup-failed'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 12),
        Text(
          _preset ? '$_error' : '${_canonical ?? ''}\n$_error',
          key: const Key('relay-setup-error'),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 24),
        if (_moveFailed)
          FilledButton(
            key: const Key('relay-setup-close'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Close'),
          )
        else ...[
          FilledButton(
            key: const Key('relay-setup-retry'),
            onPressed: _preset
                ? _verify
                : () => setState(() {
                    _step = _retryStep;
                    _error = null;
                  }),
            child: Text(_preset ? 'Try again' : 'Go back and try again'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(
            key: const Key('relay-setup-abort'),
            onPressed: _abort,
            child: const Text('Abort setup'),
          ),
        ],
      ],
    );
  }

  /// The last question for a first relay: take the notes already here along,
  /// or keep them where they are. The server has answered by this point, so
  /// neither answer can be wasted on a typo.
  Widget _moveBody() => ListView(
    padding: const EdgeInsets.all(24),
    children: [
      Icon(
        Icons.folder_copy_outlined,
        size: 48,
        color: Theme.of(context).colorScheme.primary,
      ),
      const SizedBox(height: 16),
      Text(
        'What about the notes on this device?',
        key: const Key('relay-setup-move-question'),
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.titleMedium,
      ),
      const SizedBox(height: 12),
      Text(
        'They can move to ${_host ?? 'this server'}, attachments, labels and '
        'reminders included. Moved notes stay available offline here.',
        textAlign: TextAlign.center,
      ),
      const SizedBox(height: 24),
      FilledButton(
        key: const Key('move-local-notes'),
        onPressed: _busy ? null : () => _commit(move: true),
        child: const Text('Move my current notes'),
      ),
      const SizedBox(height: 8),
      OutlinedButton(
        key: const Key('start-empty-collection'),
        onPressed: _busy ? null : () => _commit(move: false),
        child: const Text('Start with an empty collection'),
      ),
    ],
  );

  /// What a move does and does not do, said before it is done, with the one
  /// precaution worth taking first.
  Widget _confirmMoveBody() {
    final host = _host ?? 'the new server';
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Icon(
          Icons.drive_file_move_outline,
          size: 48,
          color: Theme.of(context).colorScheme.primary,
        ),
        const SizedBox(height: 16),
        Text(
          'Move to $host?',
          key: const Key('relay-move-question'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 16),
        Text(
          [
            'Your notes, account, labels and reminders go to $host, and so do '
                'the photos and recordings on this device.',
            'Your other devices do not follow on their own. Move each of '
                'them too, from Sync & devices there. Whatever only one of '
                'them has, such as a photo that was never opened here, '
                'comes with that device.',
            if (_intoExisting)
              'This device already has notes on $host. If they are the same '
                  'account\'s, these go into them, and the move waits until '
                  '$host has everything; notes of another account are not '
                  'put together.',
            'Nothing is deleted from $_currentHost.',
          ].join('\n\n'),
          key: const Key('relay-move-what-moves'),
        ),
        ..._planSection(host),
        const SizedBox(height: 24),
        if (widget.onSaveBackup != null) ...[
          OutlinedButton.icon(
            key: const Key('relay-move-backup'),
            onPressed: _busy ? null : widget.onSaveBackup,
            icon: const Icon(Icons.lock_outline),
            label: const Text('Save a backup first'),
          ),
          const SizedBox(height: 8),
        ],
        if (widget.onExportNotes != null) ...[
          OutlinedButton.icon(
            key: const Key('relay-move-export'),
            onPressed: _busy ? null : widget.onExportNotes,
            icon: const Icon(Icons.download_outlined),
            label: const Text('Export all notes first'),
          ),
          const SizedBox(height: 8),
        ],
        FilledButton(
          key: const Key('relay-move-confirm'),
          onPressed: _busy || _planning || _fetching ? null : _moveCollection,
          child: _busy
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text('Move to $host'),
        ),
      ],
    );
  }

  /// How the old server answered and what the move takes, with the offer to
  /// fetch what it would leave behind (ADR 0040 §1, §7).
  List<Widget> _planSection(String host) {
    if (widget.moveSteps == null) return const [];
    if (_planning) {
      return [
        const SizedBox(height: 16),
        Row(
          key: const Key('relay-move-planning'),
          children: [
            const SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 12),
            Expanded(child: Text('Asking $_currentHost what it still has…')),
          ],
        ),
      ];
    }
    final plan = _plan;
    if (plan == null) return const [];
    final old = _currentHost;
    final preview = plan.preview;
    String notes(int n) => n == 1 ? '1 note' : '$n notes';
    String things(int n) =>
        n == 1 ? '1 photo or recording' : '$n photos and recordings';
    final reach = switch (plan.reach) {
      OldRelayReach.writable =>
        '$old answers, and this device is up to date with it.',
      OldRelayReach.readOnly =>
        '$old answers but is read-only. This device is up to date with it, '
            'and nothing is written there.',
      OldRelayReach.unreachable =>
        '$old does not answer. Whatever this device never received from it '
            'stays behind, unless another of your devices brings it.',
    };
    final go = '${notes(preview.notes)} ${preview.notes == 1 ? 'goes' : 'go'}';
    final counts = [
      switch (preview.shared) {
        0 => '$go to $host.',
        1 when preview.notes == 1 =>
          '$go to $host, and it is shared. A shared note keeps its people; '
              'whoever has not moved still sees it on $old.',
        final shared =>
          '$go to $host, $shared of them shared. Shared notes keep their '
              'people; whoever has not moved still sees them on $old.',
      },
      if (preview.unreachable > 0)
        '${notes(preview.unreachable)} shared with you cannot be opened on '
            'this device. Another of your devices that has them brings them.',
    ].join(' ');
    final left = _fetchLeft ?? preview;
    final missing = left.missingAttachments;
    final size = formatSize(left.missingBytes);
    final canFetch = plan.reach != OldRelayReach.unreachable;
    final tried = _fetchLeft != null || _fetchFailed;
    final them = missing == 1 ? 'it' : 'them';
    return [
      const SizedBox(height: 16),
      Text(reach, key: const Key('relay-move-old-relay')),
      const SizedBox(height: 8),
      Text(counts, key: const Key('relay-move-counts')),
      if (_fetching) ...[
        const SizedBox(height: 16),
        const LinearProgressIndicator(),
        const SizedBox(height: 8),
        Text(
          'Downloading from $old: ${things(missing)} left ($size).',
          key: const Key('relay-move-fetching'),
        ),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton(
            key: const Key('relay-move-fetch-stop'),
            onPressed: _stopFetching
                ? null
                : () => setState(() => _stopFetching = true),
            child: const Text('Stop'),
          ),
        ),
      ] else if (_fetchLeft != null && missing == 0) ...[
        const SizedBox(height: 8),
        const Text(
          'Every photo and recording is on this device now, and goes too.',
          key: Key('relay-move-fetched'),
        ),
      ] else if (missing > 0) ...[
        const SizedBox(height: 8),
        Text(
          [
            tried
                ? '${things(missing)} could not be downloaded ($size).'
                : '${things(missing)} in your notes '
                      '${missing == 1 ? 'is' : 'are'} not on this device '
                      '($size).',
            canFetch
                ? 'Download $them first to take $them along, or leave $them '
                      'for another of your devices to bring.'
                : '${missing == 1 ? 'It stays' : 'They stay'} behind unless '
                      'another of your devices has $them.',
          ].join(' '),
          key: const Key('relay-move-missing'),
        ),
        if (canFetch) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const Key('relay-move-fetch'),
            onPressed: _busy ? null : _fetchAttachments,
            icon: const Icon(Icons.cloud_download_outlined),
            label: Text(tried ? 'Try again' : 'Download first ($size)'),
          ),
        ],
      ],
    ];
  }

  /// How the move went, and what is left for the person to do.
  Widget _movedBody() {
    final report = _report;
    final host = _host ?? 'the new server';
    String notes(int n) => n == 1 ? '1 note' : '$n notes';
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Icon(
          Icons.cloud_done_outlined,
          size: 48,
          color: Theme.of(context).colorScheme.primary,
        ),
        const SizedBox(height: 16),
        Text(
          report?.merged == true
              ? 'Your notes are on $host'
              : 'Your notes are moving to $host',
          key: const Key('relay-move-done'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 16),
        Text(
          [
            if (report?.merged == true)
              'They are in the notes this device already had there. The old '
                  'collection is still on this device, under $_currentHost, '
                  'until you remove it.'
            else
              'They upload in the background and stay available offline here. '
                  'Sync & devices shows when everything has arrived.',
            if (report != null && report.unreachable > 0)
              '${notes(report.unreachable)} shared with you could not be '
                  'opened on this device. Another of your devices that has '
                  'them brings them when it moves.',
            if (report != null && report.tooLarge > 0)
              '${notes(report.tooLarge)} ${report.tooLarge == 1 ? 'is' : 'are'} too large to send in one piece. '
                  'The changes this device still had to send go; the rest '
                  'comes with another of your devices.',
            'Now move your other devices too, from Sync & devices on each of '
                'them.',
          ].join('\n\n'),
          key: const Key('relay-move-report'),
        ),
        if (report?.merged == true &&
            widget.onRemoveCollection != null &&
            _movedFrom != null)
          ..._removeOldSection(),
        if (_offersClear) ..._clearSection(),
        const SizedBox(height: 24),
        FilledButton(
          key: const Key('relay-move-close'),
          onPressed: _busy ? null : () => Navigator.of(context).pop(true),
          child: const Text('Done'),
        ),
      ],
    );
  }

  /// The offer to delete the copy on the server just left, and how it went.
  List<Widget> _clearSection() {
    final old = _hostOf(_movedFrom!.url!);
    final cleared = _cleared;
    String count(int n, String one, String many) =>
        n == 1 ? '1 $one' : '$n $many';
    return [
      const SizedBox(height: 24),
      const Divider(),
      const SizedBox(height: 16),
      Text('The copy on $old', style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 8),
      Text(
        cleared == null
            ? '$old still has a copy of your notes. Once all your devices '
                  'have moved, you can delete it there. Lists you share with '
                  'others stay there for them.'
            : [
                'Deleted from $old: '
                    '${count(cleared.deleted, 'note', 'notes')}'
                    '${cleared.account ? ' and your account' : ''}.',
                if (cleared.copied > 0)
                  '${count(cleared.copied, 'attachment file', 'attachment files')} '
                      'the new server was missing went there first.',
                if (cleared.shared > 0)
                  '${count(cleared.shared, 'shared list stays', 'shared lists stay')} '
                      'on $old for the people you share '
                      '${cleared.shared == 1 ? 'it' : 'them'} with.',
                if (cleared.tooLarge > 0)
                  '${count(cleared.tooLarge, 'note stays', 'notes stay')} on '
                      '$old: too large to send to the new server in one piece.',
              ].join('\n\n'),
        key: const Key('relay-clear-old-report'),
      ),
      if (_clearError != null) ...[
        const SizedBox(height: 8),
        Text(
          _clearError!,
          key: const Key('relay-clear-old-error'),
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      ],
      if (cleared == null) ...[
        const SizedBox(height: 16),
        OutlinedButton(
          key: const Key('relay-clear-old'),
          onPressed: _busy ? null : _clearOldRelay,
          child: _busy
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text('Delete the copy on $old'),
        ),
      ],
    ];
  }

  /// The offer to remove the old collection from this device, after its
  /// notes went into another collection of the same account.
  List<Widget> _removeOldSection() => [
    const SizedBox(height: 16),
    if (_removedOld)
      const Text(
        'The old collection was removed from this device.',
        key: Key('relay-move-removed-old'),
      )
    else
      OutlinedButton(
        key: const Key('relay-move-remove-old'),
        onPressed: _busy ? null : _removeOld,
        child: const Text('Remove the old collection from this device'),
      ),
    if (_removeError != null) ...[
      const SizedBox(height: 8),
      Text(
        _removeError!,
        key: const Key('relay-move-remove-old-error'),
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
    ],
  ];

  Future<void> _removeOld() async {
    final from = _movedFrom;
    if (from == null || _busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        key: const Key('relay-move-remove-old-confirm'),
        title: const Text('Remove the old collection?'),
        content: Text(
          'Its notes are in the collection on ${_host ?? 'the new server'} '
          'now. This removes the old copy from this device only; nothing on '
          '$_currentHost or any other device changes.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('relay-move-remove-old-yes'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _removeError = null;
    });
    try {
      await widget.onRemoveCollection!(from);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _removedOld = true;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _removeError = error is StateError
            ? error.message.toString()
            : '$error';
      });
    }
  }
}
