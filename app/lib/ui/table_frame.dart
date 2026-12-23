/// A table with room around it for the handles of a row and a column.
library;

import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../core/note_view.dart';

enum TableFrameSlot { table, rowHandle, columnHandle }

/// A row or column on its way somewhere else: it would land in front of the
/// line at [gap], which is one past the last for the end.
typedef TableDrag = ({TableAxis axis, int line, int gap});

/// Lays [table] out and the handles along it, which only its layout can say the
/// place of. A widget would know it a frame late.
class TableFrame
    extends SlottedMultiChildRenderObjectWidget<TableFrameSlot, RenderBox> {
  const TableFrame({
    super.key,
    required this.table,
    this.rowHandle,
    this.columnHandle,
    this.active,
    this.drag,
    required this.scroll,
    required this.colour,
  });

  /// How much room there is above and beside the table. The handles reach over
  /// it into the padding of the cells, or they would be too small to hit.
  static const margin = 16.0;
  static const _handle = 24.0;

  final Table table;
  final Widget? rowHandle;
  final Widget? columnHandle;

  /// The row and column of the cell that is being edited.
  final ({int row, int column})? active;
  final TableDrag? drag;

  /// How far the table is scrolled sideways, so that the row's handle stays on
  /// the screen.
  final ScrollController scroll;
  final Color colour;

  @override
  Iterable<TableFrameSlot> get slots => TableFrameSlot.values;

  @override
  Widget? childForSlot(TableFrameSlot slot) => switch (slot) {
    TableFrameSlot.table => table,
    TableFrameSlot.rowHandle => rowHandle,
    TableFrameSlot.columnHandle => columnHandle,
  };

  @override
  RenderTableFrame createRenderObject(BuildContext context) => RenderTableFrame(
    active: active,
    drag: drag,
    scroll: scroll,
    colour: colour,
  );

  @override
  void updateRenderObject(BuildContext context, RenderTableFrame renderObject) {
    renderObject
      ..active = active
      ..drag = drag
      ..colour = colour;
  }
}

class RenderTableFrame extends RenderBox
    with SlottedContainerRenderObjectMixin<TableFrameSlot, RenderBox> {
  RenderTableFrame({
    ({int row, int column})? active,
    TableDrag? drag,
    required this.scroll,
    required Color colour,
  }) : _active = active,
       _drag = drag,
       _colour = colour;

  final ScrollController scroll;

  ({int row, int column})? _active;
  set active(({int row, int column})? value) {
    if (value == _active) return;
    _active = value;
    markNeedsLayout();
  }

  TableDrag? _drag;
  set drag(TableDrag? value) {
    if (value == _drag) return;
    _drag = value;
    markNeedsPaint();
  }

  Color _colour;
  set colour(Color value) {
    if (value == _colour) return;
    _colour = value;
    markNeedsPaint();
  }

  static const _origin = Offset(TableFrame.margin, TableFrame.margin);

  RenderTable get _table => childForSlot(TableFrameSlot.table)! as RenderTable;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    scroll.addListener(_scrolled);
  }

  @override
  void detach() {
    scroll.removeListener(_scrolled);
    super.detach();
  }

  void _scrolled() {
    if (childForSlot(TableFrameSlot.rowHandle) != null) markNeedsLayout();
  }

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! BoxParentData) child.parentData = BoxParentData();
  }

  static BoxParentData _data(RenderBox child) =>
      child.parentData! as BoxParentData;

  /// Where a row or column begins and ends, in the table's own coordinates.
  (double, double) _span(TableAxis axis, int line) {
    if (axis == TableAxis.row) {
      final box = _table.getRowBox(line);
      return (box.top, box.bottom);
    }
    double left(int column) => _data(_table.row(0).elementAt(column)).offset.dx;
    final end = line + 1 < _table.columns ? left(line + 1) : _table.size.width;
    return (left(line), end);
  }

  int _count(TableAxis axis) => switch (axis) {
    TableAxis.row => _table.rows,
    TableAxis.column => _table.columns,
  };

  @override
  void performLayout() {
    final table = _table..layout(const BoxConstraints(), parentUsesSize: true);
    _data(table).offset = _origin;
    size = constraints.constrain(
      Size(
        table.size.width + 2 * TableFrame.margin,
        table.size.height + TableFrame.margin,
      ),
    );

    final active = _active;
    if (active == null) return;
    if (childForSlot(TableFrameSlot.rowHandle) case final handle?) {
      final (top, bottom) = _span(TableAxis.row, active.row);
      handle.layout(
        BoxConstraints.tight(Size(TableFrame._handle, bottom - top)),
      );
      _data(handle).offset = Offset(
        scroll.hasClients ? math.max(0, scroll.offset) : 0,
        _origin.dy + top,
      );
    }
    if (childForSlot(TableFrameSlot.columnHandle) case final handle?) {
      final (left, right) = _span(TableAxis.column, active.column);
      handle.layout(
        BoxConstraints.tight(Size(right - left, TableFrame._handle)),
      );
      _data(handle).offset = Offset(_origin.dx + left, 0);
    }
  }

  /// The cell at [position], or null beside the table.
  ({int row, int column})? cellAt(Offset position) {
    final at = position - _origin;
    int? line(TableAxis axis, double along) {
      for (var i = 0; i < _count(axis); i++) {
        final (start, end) = _span(axis, i);
        if (along >= start && along < end) return i;
      }
      return null;
    }

    final row = line(TableAxis.row, at.dy);
    final column = line(TableAxis.column, at.dx);
    return row == null || column == null ? null : (row: row, column: column);
  }

  /// The column at [x], or the one nearest to it.
  int columnNear(double x) {
    for (var i = 0; i < _table.columns; i++) {
      if (x - _origin.dx < _span(TableAxis.column, i).$2) return i;
    }
    return _table.columns - 1;
  }

  /// The place between two lines that is nearest to [position].
  int gapAt(TableAxis axis, Offset position) {
    final at = position - _origin;
    final along = axis == TableAxis.row ? at.dy : at.dx;
    for (var i = 0; i < _count(axis); i++) {
      final (start, end) = _span(axis, i);
      if (along < (start + end) / 2) return i;
    }
    return _count(axis);
  }

  Rect _line(TableAxis axis, double start, double end) => switch (axis) {
    TableAxis.row => Rect.fromLTRB(0, start, _table.size.width, end),
    TableAxis.column => Rect.fromLTRB(start, 0, end, _table.size.height),
  }.shift(_origin);

  @override
  void paint(PaintingContext context, Offset offset) {
    context.paintChild(_table, offset + _origin);
    final canvas = context.canvas;
    final drag = _drag;
    if (drag != null && drag.line < _count(drag.axis)) {
      final (start, end) = _span(drag.axis, drag.line);
      canvas.drawRect(
        _line(drag.axis, start, end).shift(offset),
        Paint()..color = _colour.withValues(alpha: 0.12),
      );
      final edge = drag.gap < _count(drag.axis)
          ? _span(drag.axis, drag.gap).$1
          : _span(drag.axis, _count(drag.axis) - 1).$2;
      canvas.drawRect(
        _line(drag.axis, edge - 1.5, edge + 1.5).shift(offset),
        Paint()..color = _colour,
      );
    } else if (_active case final active?) {
      final (top, bottom) = _span(TableAxis.row, active.row);
      final (left, right) = _span(TableAxis.column, active.column);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(left, top, right, bottom).shift(offset + _origin),
          const Radius.circular(3),
        ),
        Paint()
          ..color = _colour
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }
    for (final slot in [
      TableFrameSlot.columnHandle,
      TableFrameSlot.rowHandle,
    ]) {
      if (childForSlot(slot) case final handle?) {
        context.paintChild(handle, offset + _data(handle).offset);
      }
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    for (final slot in TableFrameSlot.values.reversed) {
      final child = childForSlot(slot);
      if (child == null) continue;
      final hit = result.addWithPaintOffset(
        offset: _data(child).offset,
        position: position,
        hitTest: (result, at) => child.hitTest(result, position: at),
      );
      if (hit) return true;
    }
    return false;
  }
}
