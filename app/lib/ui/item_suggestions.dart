/// The lines offered back for the checklist row being typed in, and the two ways
/// they are shown: a bar above a phone's keyboard, and a menu under the row on
/// desktop ([ADR 0043](../../../docs/decisions.md#adr-0043)).
///
/// A suggestion only ever finishes the row that has the keyboard. The row says
/// what it holds, this asks the core, and accepting one hands the words back to
/// the row, which saves them as its own typing.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/semantics.dart';

/// Whether suggestions are shown in the toolbar's place: where the keyboard is
/// on the screen, which a phone's browser is as well. The window's width says
/// nothing about that. Everywhere else they are a menu.
bool get suggestionsAboveKeyboard =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

/// What is offered for the row that has the keyboard.
///
/// Rows are known by whatever object they pass in, not by item ID: a row Enter
/// has just made is typed into before the core has given it one.
class ItemSuggestions extends ChangeNotifier {
  ItemSuggestions(this._ask);

  final Future<List<String>> Function(String prefix) _ask;

  /// The row being added to, what it says so far, and how it takes a line.
  Object? _row;
  String _prefix = '';
  ValueChanged<String>? _accept;

  /// The row the person closed the suggestions on. They stay closed until
  /// another row takes the keyboard.
  Object? _closed;

  List<String> _lines = const [];

  /// The row [_lines] was asked for.
  Object? _linesFor;

  /// Whether the menu is open, and the line the arrow keys are on in it. The
  /// bar has neither: it is there whenever there are lines.
  bool _open = false;
  String? _chosen;

  bool _asking = false;
  bool _askAgain = false;
  bool _disposed = false;

  /// What to show, best first. Empty when there is nothing to offer.
  List<String> get lines => _lines;

  /// [row] has the keyboard and is being added, with [prefix] in it so far.
  void typing(Object row, String prefix, ValueChanged<String> accept) {
    if (row == _closed) return;
    _closed = null;
    if (row == _row && prefix == _prefix) return;
    _row = row;
    _prefix = prefix;
    _accept = accept;
    // A new blank row does not open the menu: it would cover the rows under it
    // on every Enter.
    _open = _key(prefix).isNotEmpty;
    _chosen = null;
    unawaited(_question());
    _changed();
  }

  /// [row] has the keyboard and there is nothing to finish in it: it had words
  /// already, or the caret is in the middle of them.
  void nothingFor(Object row) {
    if (row != _closed) _closed = null;
    _row = null;
    _show(const [], null);
  }

  /// [row] has lost the keyboard.
  void left(Object row) {
    if (row != _row) return;
    _row = null;
    // Not at once: when another row has taken the keyboard it is about to say
    // so, and clearing in between would flash the toolbar under the finger.
    scheduleMicrotask(() {
      if (_row == null) _show(const [], null);
    });
  }

  /// The note has changed, so what was offered for [row] may be on it now.
  void noteChanged(Object row) {
    if (row == _row) unawaited(_question());
  }

  /// Put [line] in the row it was offered for. Nothing happens if the keyboard
  /// has moved on since: the lines still showing are the last row's.
  void accept(String line) {
    if (_row == null || _row != _linesFor) return;
    _open = false;
    _chosen = null;
    _accept?.call(line);
    _changed();
  }

  // -- the menu -------------------------------------------------------------

  /// What the menu under [row] says: nothing while it is closed.
  ///
  /// Narrowed here as well as by the core, whose answer is a moment behind the
  /// letters: a menu that opened on the last answer would show lines that do
  /// not start with what was typed.
  List<String> menuFor(Object row) {
    if (!_open || row != _row || row != _linesFor) return const [];
    final typed = _key(_prefix);
    return [
      for (final line in _lines)
        if (_key(line).startsWith(typed)) line,
    ];
  }

  /// The line Enter would take in [row], if the arrow keys are on one.
  String? chosenFor(Object row) =>
      _chosen != null && menuFor(row).contains(_chosen) ? _chosen : null;

  /// Down: open the menu on a blank row, or move down in an open one. False
  /// when it is nothing to do with the menu.
  bool down(Object row) {
    if (row != _row) return false;
    if (!_open) {
      if (_key(_prefix).isNotEmpty) return false;
      if (row == _linesFor && _lines.isEmpty) return false;
      _open = true;
    } else {
      final lines = menuFor(row);
      if (lines.isEmpty) return false;
      final at = lines.indexOf(chosenFor(row) ?? '');
      _chosen = lines[math.min(at + 1, lines.length - 1)];
    }
    _changed();
    return true;
  }

  /// Up: move up, and from the first line back to nothing chosen.
  bool up(Object row) {
    final chosen = chosenFor(row);
    if (chosen == null) return false;
    final lines = menuFor(row);
    final at = lines.indexOf(chosen);
    _chosen = at == 0 ? null : lines[at - 1];
    _changed();
    return true;
  }

  /// Escape: close the menu until what the row says changes.
  bool escape(Object row) {
    if (menuFor(row).isEmpty) return false;
    _open = false;
    _chosen = null;
    _changed();
    return true;
  }

  /// A line as the core compares it.
  static String _key(String text) =>
      text.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

  /// Give the toolbar back for as long as this row has the keyboard.
  void close() {
    _closed = _row;
    _row = null;
    _show(const [], null);
  }

  /// Ask the core about the row as it is now. One question at a time: while
  /// one is out, only the newest waits, and an answer about a row or a prefix
  /// that is no longer there is dropped.
  Future<void> _question() async {
    _askAgain = true;
    if (_asking) return;
    _asking = true;
    while (_askAgain && _row != null && !_disposed) {
      _askAgain = false;
      final row = _row;
      final prefix = _prefix;
      List<String> found;
      try {
        found = await _ask(prefix);
      } catch (_) {
        // A convenience: a note that has just left the device has no
        // suggestions, and that is not worth a message.
        found = const [];
      }
      if (row == _row && prefix == _prefix) _show(found, row);
    }
    _asking = false;
  }

  void _show(List<String> lines, Object? row) {
    if (_disposed) return;
    _linesFor = row;
    if (lines.isEmpty && _lines.isEmpty) return;
    _lines = lines;
    _changed();
  }

  /// Somebody else's edit reaches the row, and so this, while the note is being
  /// built, which is too late to ask for another build of the same frame.
  void _changed() {
    if (_disposed) return;
    final scheduler = SchedulerBinding.instance;
    if (scheduler.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      scheduler.addPostFrameCallback((_) {
        if (!_disposed) notifyListeners();
      });
    } else {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// [toolbar], or the suggestions in its place while there are any.
///
/// The toolbar is laid out either way and gives both their height, so nothing
/// above it moves when one takes over from the other.
class SuggestionBar extends StatelessWidget {
  const SuggestionBar({
    super.key,
    required this.suggestions,
    required this.toolbar,
  });

  final ItemSuggestions suggestions;
  final Widget toolbar;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: suggestions,
    child: toolbar,
    builder: (context, toolbar) {
      final lines = suggestions.lines;
      return Stack(
        children: [
          Visibility(
            visible: lines.isEmpty,
            maintainState: true,
            maintainAnimation: true,
            maintainSize: true,
            child: toolbar!,
          ),
          if (lines.isNotEmpty) Positioned.fill(child: _bar(lines)),
        ],
      );
    },
  );

  // Part of the text field as far as a tap is concerned: one outside it can
  // close the keyboard, and this is a tap on what is being typed.
  Widget _bar(List<String> lines) => TextFieldTapRegion(
    child: SafeArea(
      child: Material(
        key: const Key('suggestion-bar'),
        type: MaterialType.transparency,
        child: Row(
          children: [
            Expanded(
              // As large as fits the toolbar's height.
              child: MediaQuery.withClampedTextScaling(
                maxScaleFactor: 2,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: lines.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (_, index) => _chip(lines[index]),
                ),
              ),
            ),
            IconButton(
              key: const Key('close-suggestions'),
              tooltip: 'Hide suggestions',
              icon: const Icon(Icons.close),
              onPressed: suggestions.close,
            ),
            const SizedBox(width: 8),
          ],
        ),
      ),
    ),
  );

  Widget _chip(String line) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 240),
      child: ActionChip(
        key: Key('suggestion:$line'),
        padding: const EdgeInsets.symmetric(horizontal: 4),
        label: Text(line, maxLines: 1, overflow: TextOverflow.ellipsis),
        onPressed: () => suggestions.accept(line),
      ),
    ),
  );
}

/// [child], a row's text field, with the menu of suggestions under it while it
/// is open.
///
/// The menu lies over the rows below and is not one of them. The keyboard focus
/// stays in the field: the row passes the arrow keys on, and what they reach is
/// announced, since focus never gets there for a screen reader to follow.
class SuggestionMenu extends StatefulWidget {
  const SuggestionMenu({
    super.key,
    required this.suggestions,
    required this.row,
    required this.child,
  });

  /// Null for a row nothing is offered in.
  final ItemSuggestions? suggestions;

  /// What the row calls itself to [suggestions].
  final Object row;
  final Widget child;

  @override
  State<SuggestionMenu> createState() => _SuggestionMenuState();
}

class _SuggestionMenuState extends State<SuggestionMenu> {
  static const double _maxWidth = 360;
  static const double _lineHeight = 40;
  static const double _padding = 8;

  final _portal = OverlayPortalController();
  final _link = LayerLink();
  List<String> _lines = const [];
  String? _chosen;

  @override
  void initState() {
    super.initState();
    widget.suggestions?.addListener(_update);
  }

  @override
  void didUpdateWidget(SuggestionMenu old) {
    super.didUpdateWidget(old);
    if (old.suggestions == widget.suggestions) return;
    old.suggestions?.removeListener(_update);
    widget.suggestions?.addListener(_update);
    // Not now: showing or hiding is not allowed while building.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _update();
    });
  }

  @override
  void dispose() {
    widget.suggestions?.removeListener(_update);
    super.dispose();
  }

  void _update() {
    final lines = widget.suggestions?.menuFor(widget.row) ?? const [];
    final chosen = widget.suggestions?.chosenFor(widget.row);
    // Every row listens, and all but one have nothing to do.
    if (lines.isEmpty && _lines.isEmpty) return;
    if (lines.isNotEmpty && _lines.isEmpty) {
      _announce(
        lines.length == 1 ? '1 suggestion' : '${lines.length} suggestions',
      );
    } else if (chosen != null && chosen != _chosen) {
      _announce('$chosen, ${lines.indexOf(chosen) + 1} of ${lines.length}');
    }
    setState(() {
      _lines = lines;
      _chosen = chosen;
    });
    lines.isEmpty ? _portal.hide() : _portal.show();
  }

  void _announce(String message) => unawaited(
    SemanticsService.sendAnnouncement(
      View.of(context),
      message,
      Directionality.of(context),
    ),
  );

  @override
  Widget build(BuildContext context) => OverlayPortal(
    controller: _portal,
    overlayChildBuilder: _menu,
    child: CompositedTransformTarget(link: _link, child: widget.child),
  );

  Widget _menu(BuildContext overlay) {
    final field = context.findRenderObject()! as RenderBox;
    final window = MediaQuery.sizeOf(overlay);
    final top = field.localToGlobal(Offset.zero).dy;
    final below = window.height - top - field.size.height;
    final line = math.max(
      _lineHeight,
      MediaQuery.textScalerOf(overlay).scale(20) + 16,
    );
    // Over the rows above instead, for a row at the foot of the window.
    final above = below < _lines.length * line + 2 * _padding && top > below;
    final scheme = Theme.of(overlay).colorScheme;
    return Positioned(
      width: math.min(field.size.width, _maxWidth),
      child: CompositedTransformFollower(
        link: _link,
        showWhenUnlinked: false,
        targetAnchor: above ? Alignment.topLeft : Alignment.bottomLeft,
        followerAnchor: above ? Alignment.bottomLeft : Alignment.topLeft,
        // A click here is not one outside the field, which would take the
        // keyboard away before the click lands; and Tab does not stop here.
        child: TextFieldTapRegion(
          child: ExcludeFocus(
            child: Material(
              key: const Key('suggestion-menu'),
              elevation: 3,
              color: scheme.surfaceContainer,
              borderRadius: BorderRadius.circular(4),
              clipBehavior: Clip.antiAlias,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: above ? top : below),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(vertical: _padding),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final text in _lines) _line(overlay, text, line),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _line(BuildContext overlay, String text, double height) {
    final scheme = Theme.of(overlay).colorScheme;
    final chosen = text == _chosen;
    return Semantics(
      button: true,
      selected: chosen,
      child: Ink(
        color: chosen ? scheme.secondaryContainer : null,
        child: InkWell(
          key: Key('suggestion:$text'),
          onTap: () => widget.suggestions?.accept(text),
          child: Container(
            height: height,
            alignment: AlignmentDirectional.centerStart,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: chosen
                  ? TextStyle(color: scheme.onSecondaryContainer)
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}
