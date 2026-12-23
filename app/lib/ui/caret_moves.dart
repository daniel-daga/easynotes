/// Where the caret is in a text field, for an arrow key that leaves the field
/// for what stands beside it.
library;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

EditableTextState? _editable(FocusNode focus) =>
    focus.context?.findAncestorStateOfType<EditableTextState>();

/// Whether an input method is in the middle of a word, when keys are its own.
bool isComposing(TextEditingController controller) =>
    controller.value.isComposingRangeValid &&
    !controller.value.composing.isCollapsed;

/// Whether the caret of the field that has [focus] is on its first line, or on
/// its last: lines as they are drawn, wrapped ones too.
bool caretIsOnEdge(FocusNode focus, {required bool first}) {
  final state = _editable(focus);
  if (state == null) return false;
  final value = state.textEditingValue;
  if (!value.selection.isValid || !value.selection.isCollapsed) return false;
  final editable = state.renderEditable;
  double line(TextPosition at) => editable.getLocalRectForCaret(at).center.dy;
  final edge = line(TextPosition(offset: first ? 0 : value.text.length));
  final here = line(value.selection.extent);
  return (here - edge).abs() < editable.preferredLineHeight / 2;
}

/// Where the caret of the field that has [focus] is on the screen.
Offset? caretPosition(FocusNode focus) {
  final state = _editable(focus);
  if (state == null || !state.textEditingValue.selection.isValid) return null;
  final editable = state.renderEditable;
  return editable.localToGlobal(
    editable
        .getLocalRectForCaret(state.textEditingValue.selection.extent)
        .center,
  );
}

/// Put the caret of the field that has [focus] at [global] on the screen. Only
/// once the field has been laid out.
void putCaretAt(
  FocusNode focus,
  TextEditingController controller,
  Offset global,
) {
  final state = _editable(focus);
  if (state == null) return;
  controller.selection = TextSelection.fromPosition(
    state.renderEditable.getPositionForPoint(global),
  );
}

/// Bring the caret of the field that has [focus] onto the screen.
void showCaret(FocusNode focus) {
  final state = _editable(focus);
  if (state == null || !state.textEditingValue.selection.isValid) return;
  state.bringIntoView(state.textEditingValue.selection.extent);
}

/// Whether a key that moves the caret is held with one that changes what it
/// does, so that it is not a plain move.
bool isModified() {
  final keys = HardwareKeyboard.instance;
  return keys.isShiftPressed ||
      keys.isControlPressed ||
      keys.isAltPressed ||
      keys.isMetaPressed;
}
