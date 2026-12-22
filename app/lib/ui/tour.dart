/// One stop of the tour: everything dimmed but the control it is about, and a
/// card beside it that says what the control is for.
///
/// It draws over the real screen rather than a picture of it, so what a person
/// learns is where things are. Which stops there are, and what moving between
/// them does to the screen, is the note list's.
library;

import 'package:flutter/material.dart';

@immutable
class TourStop {
  const TourStop({
    required this.title,
    required this.detail,
    this.icon,
    this.target,
    this.live = false,
  });

  final String title;
  final String detail;

  /// The icon to look for, where the control itself is not on this screen.
  final IconData? icon;

  /// The control this stop is about, or null for a stop about none.
  final GlobalKey? target;

  /// Whether a tap on the control reaches it. When not, it counts as "Next":
  /// the tour is pointing at a thing, and tapping it is an answer.
  final bool live;
}

class TourOverlay extends StatefulWidget {
  const TourOverlay({
    super.key,
    required this.stop,
    required this.number,
    required this.count,
    required this.onNext,
    required this.onSkip,
  });

  final TourStop stop;

  /// Which stop this is, from one, out of [count].
  final int number;
  final int count;
  final VoidCallback onNext;
  final VoidCallback onSkip;

  @override
  State<TourOverlay> createState() => _TourOverlayState();
}

class _TourOverlayState extends State<TourOverlay> {
  static const _margin = 12.0;

  /// Below this the card does not fit above or below the control, and stands
  /// beside it instead: a phone on its side.
  static const _leastHeight = 220.0;

  /// Where the control is, in this overlay's coordinates.
  Rect? _hole;
  bool _measured = false;

  @override
  void initState() {
    super.initState();
    _follow();
  }

  @override
  void didUpdateWidget(TourOverlay old) {
    super.didUpdateWidget(old);
    if (old.stop.target == widget.stop.target) return;
    // Never the last control's place beside this control's words.
    _hole = null;
    _measured = false;
  }

  /// Look again after every frame that is drawn anyway. The control can move
  /// under the tour — the note types unfold, the phone is turned — and nothing
  /// says so. This asks for no frame of its own, so a still screen stays still.
  void _follow() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final hole = _find();
      if (hole != _hole || !_measured) {
        setState(() {
          _hole = hole;
          _measured = true;
        });
      }
      _follow();
    });
  }

  Rect? _find() {
    final target = widget.stop.target?.currentContext?.findRenderObject();
    final self = context.findRenderObject();
    if (target is! RenderBox || !target.hasSize || self is! RenderBox) {
      return null;
    }
    return (self.globalToLocal(target.localToGlobal(Offset.zero)) & target.size)
        .inflate(8);
  }

  @override
  Widget build(BuildContext context) {
    final hole = widget.stop.target == null ? null : _hole;
    return BlockSemantics(
      child: Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            onTapUp: (tap) {
              if (hole?.contains(tap.localPosition) ?? false) widget.onNext();
            },
            child: CustomPaint(
              key: const Key('tour-scrim'),
              painter: _Scrim(
                hole: hole,
                live: widget.stop.live,
                colour: Colors.black.withValues(alpha: .6),
              ),
            ),
          ),
          if (_measured) SafeArea(child: _placed(hole)),
        ],
      ),
    );
  }

  Widget _placed(Rect? hole) => LayoutBuilder(
    builder: (context, constraints) {
      if (hole == null) return Center(child: _card());
      final inset = MediaQuery.paddingOf(context);
      final size = constraints.biggest;
      final box = hole.shift(-Offset(inset.left, inset.top));
      final onLeft = box.center.dx < size.width / 2;
      final above = box.top;
      final below = size.height - box.bottom;
      if (above < _leastHeight && below < _leastHeight) {
        return Padding(
          padding: EdgeInsets.only(
            left: onLeft ? box.right.clamp(0, size.width) : 0,
            right: onLeft ? 0 : (size.width - box.left).clamp(0, size.width),
          ),
          child: Center(child: _card()),
        );
      }
      return Padding(
        padding: above > below
            ? EdgeInsets.only(bottom: size.height - box.top)
            : EdgeInsets.only(top: box.bottom),
        child: Align(
          alignment: Alignment(onLeft ? -1 : 1, above > below ? 1 : -1),
          child: _card(),
        ),
      );
    },
  );

  Widget _card() {
    final theme = Theme.of(context);
    final stop = widget.stop;
    final last = widget.number == widget.count;
    return Padding(
      padding: const EdgeInsets.all(_margin),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: Semantics(
          key: ValueKey('tour-stop-${widget.number}'),
          scopesRoute: true,
          namesRoute: true,
          explicitChildNodes: true,
          label: stop.title,
          child: Card(
            margin: EdgeInsets.zero,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (stop.icon case final icon?) ...[
                    Icon(icon, size: 32),
                    const SizedBox(height: 12),
                  ],
                  Text(stop.title, style: theme.textTheme.titleLarge),
                  const SizedBox(height: 8),
                  Text(stop.detail, style: theme.textTheme.bodyMedium),
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      children: [
                        Text(
                          '${widget.number} of ${widget.count}',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        if (!last)
                          TextButton(
                            key: const Key('tour-skip'),
                            onPressed: widget.onSkip,
                            child: const Text('Skip tour'),
                          ),
                        FilledButton(
                          key: const Key('tour-next'),
                          onPressed: widget.onNext,
                          child: Text(last ? 'Done' : 'Next'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The dimming, with the control left out of it — and, while the control is
/// live, left out of its hit area too, so a tap there lands underneath.
class _Scrim extends CustomPainter {
  const _Scrim({required this.hole, required this.live, required this.colour});

  final Rect? hole;
  final bool live;
  final Color colour;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size);
    if (hole case final hole?) {
      path.addRRect(RRect.fromRectAndRadius(hole, const Radius.circular(24)));
    }
    canvas.drawPath(path, Paint()..color = colour);
  }

  @override
  bool hitTest(Offset position) =>
      !(live && (hole?.contains(position) ?? false));

  @override
  bool shouldRepaint(_Scrim old) =>
      old.hole != hole || old.live != live || old.colour != colour;
}
