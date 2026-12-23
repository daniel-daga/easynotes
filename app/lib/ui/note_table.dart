/// A table in a note.
library;

import 'package:flutter/material.dart';

import '../core/note_view.dart';

/// One of a note's tables, drawn to be read.
///
/// Every column is as wide as what is in it, up to a point where the text wraps
/// instead, and a table wider than the screen scrolls sideways by itself. The
/// note does not: its text would go with it.
///
/// Cells are plain text and not fields, since a table can have two thousand.
class NoteTable extends StatefulWidget {
  const NoteTable(this.table, {super.key});

  final TableView table;

  @override
  State<NoteTable> createState() => _NoteTableState();
}

class _NoteTableState extends State<NoteTable> {
  static const _narrowest = 64.0;
  static const _widest = 280.0;

  final _scroll = ScrollController();

  /// The table as last drawn. A note is published whole on every keystroke in
  /// it, and handing Flutter the same widget again is what keeps typing beside
  /// a large table from building every cell of it.
  Widget? _grid;

  @override
  void didUpdateWidget(NoteTable oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.table.sameContent(oldWidget.table)) _grid = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _grid = null;
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Scrollbar(
      controller: _scroll,
      child: SingleChildScrollView(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        child: _grid ??= _draw(context),
      ),
    ),
  );

  Widget _draw(BuildContext context) {
    final theme = Theme.of(context);
    // Columns grow with the text, or larger text would only wrap more often.
    final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
    return RepaintBoundary(
      child: Table(
        border: TableBorder.all(
          color: theme.colorScheme.outlineVariant,
          borderRadius: BorderRadius.circular(4),
        ),
        defaultColumnWidth: MinColumnWidth(
          FixedColumnWidth(_widest * scale),
          MaxColumnWidth(
            FixedColumnWidth(_narrowest * scale),
            const IntrinsicColumnWidth(),
          ),
        ),
        children: [
          for (final row in widget.table.cells)
            TableRow(
              children: [
                for (final cell in row)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    child: Text(cell, style: theme.textTheme.bodyMedium),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}
