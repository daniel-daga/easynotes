/// The lines offered back for the checklist row being typed in, and the bar
/// that shows them above a phone's keyboard
/// ([ADR 0043](../../../docs/decisions.md#adr-0043)).
///
/// A suggestion only ever finishes the row that has the keyboard. The row says
/// what it holds, this asks the core, and accepting one hands the words back to
/// the row, which saves them as its own typing.
library;

import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';

/// Whether suggestions are shown in the toolbar's place: where the keyboard is
/// on the screen, which a phone's browser is as well. The window's width says
/// nothing about that.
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
    unawaited(_question());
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
    if (_row != null && _row == _linesFor) _accept?.call(line);
  }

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
    notifyListeners();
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
