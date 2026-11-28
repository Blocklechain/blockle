// ui/charts/price_chart.dart — the app's reusable line/area price chart.
//
// WHAT IT PLOTS, AND WHAT IT REFUSES TO. Only the points it is given, in the
// order it is given them. No interpolation across a gap, no synthetic "now"
// point, no moving average, no smoothing spline that invents a shape between
// two reports. Fewer than two points is not an empty chart, it is a different
// statement, and the widget says it in words.
//
// THE READOUT IS THE CHART. A coloured line is not a reading: it is
// unavailable to a screen reader, to anyone who cannot separate the green from
// the red, and to anyone who just wants the number. So this widget always
// renders a LABELLED VALUE READOUT in real text widgets above the plot —
// "Latest · $59,812.44" normally, "4 Mar, 14:20 · $59,604.11" while a finger
// is on it — plus the high/low in the right gutter and the first/last
// timestamps underneath. Every one of those is a Text widget, never canvas
// text: text painted into a canvas is invisible to accessibility tools and to
// widget tests, so an axis drawn that way is both inaccessible and
// unverifiable.
//
// THE DIRECTION IS ALSO A WORD. `direction` tints the line, but the readout
// carries "up"/"down" via the caller's change label — colour is never the only
// channel.
//
// MOTION. There is none to reduce: the crosshair tracks the finger (that is
// not an animation, it is a cursor) and nothing grows, fades or sweeps on
// build. A Reduce Motion user sees exactly the same chart.
//
// SIZE. The plot always fits the width it is given — it is a fitted line
// chart, not a scrolling candle view — so a chart can never push the PAGE
// sideways. The one genuinely-unbounded string on a detail page (a token
// contract address) scrolls inside its own box; see `BkScrollRow` below.
//
// Drawn with CustomPainter. fl_chart is NOT in this app's pubspec and is not
// being added.
library;

import 'package:flutter/material.dart';

import '../../theme.dart';
import '../motion.dart';
import '../tokens.dart';

/// One plottable point: a reported time and a reported value.
class BkChartPoint {
  const BkChartPoint(this.ts, this.value);

  /// Epoch milliseconds.
  final int ts;
  final double value;
}

/// A line/area chart with a scrub crosshair and a labelled readout.
///
/// Use for: an asset's price over a selected range, any single real series.
/// When NOT to use it: for a shape beside a number with no scale (that is
/// [BkSparkline]), or for data you do not have — render an honest empty state
/// instead of handing this widget a fabricated series.
class BkPriceChart extends StatefulWidget {
  const BkPriceChart({
    super.key,
    required this.points,
    required this.formatValue,
    required this.formatTime,
    this.height = 180,
    this.color,
    this.readoutLabel = 'Latest',
    this.trailing,
    this.semanticsSummary,
    this.onScrub,
    this.emptyMessage = 'Not enough data to draw a chart.',
  });

  /// Oldest → newest. Two or more points, or the widget renders [emptyMessage].
  final List<BkChartPoint> points;

  /// Formats a value for the readout and the high/low gutter. Supply the
  /// caller's existing formatter — this widget does no number math beyond
  /// turning a value into a pixel.
  final String Function(double value) formatValue;

  /// Formats a point's timestamp for the readout and the time axis.
  final String Function(int ts) formatTime;

  /// Height of the PLOT only (labels add their own height). Keep it tall
  /// enough to read a trend, short enough that what is under the chart stays
  /// near the fold.
  final double height;

  /// Overrides the automatic up/down tint.
  final Color? color;

  /// The label shown beside the value when nothing is being scrubbed.
  final String readoutLabel;

  /// Optional widget pinned to the end of the readout row (e.g. the change
  /// over the range). Hidden while scrubbing so the two readings never
  /// contradict each other.
  final Widget? trailing;

  /// A one-line description of the whole series for screen readers, e.g.
  /// "Bitcoin, up 2.4 percent over the last 7 days".
  final String? semanticsSummary;

  /// Fires with the scrubbed index, and with null when the finger lifts.
  final ValueChanged<int?>? onScrub;

  final String emptyMessage;

  @override
  State<BkPriceChart> createState() => _BkPriceChartState();
}

class _BkPriceChartState extends State<BkPriceChart> {
  int? _scrub;
  double _plotWidth = 0;

  List<BkChartPoint> get _pts => widget.points;

  void _setScrub(int? i) {
    if (i == _scrub) return;
    setState(() => _scrub = i);
    widget.onScrub?.call(i);
  }

  int? _indexAt(double dx) {
    if (_pts.length < 2 || _plotWidth <= 0) return null;
    final t = (dx / _plotWidth).clamp(0.0, 1.0);
    return (t * (_pts.length - 1)).round();
  }

  /// Dragging: follow the finger.
  void _dragTo(double dx) {
    final i = _indexAt(dx);
    if (i == null || i == _scrub) return;
    BkHaptics.select();
    _setScrub(i);
  }

  /// Tapping: pin a point, and tapping it again releases back to "Latest" —
  /// so a one-handed read does not need a held finger.
  void _tapAt(double dx) {
    final i = _indexAt(dx);
    if (i == null) return;
    BkHaptics.select();
    _setScrub(i == _scrub ? null : i);
  }

  @override
  void didUpdateWidget(BkPriceChart old) {
    super.didUpdateWidget(old);
    // A new series invalidates any index into the old one.
    if (old.points != widget.points) _scrub = null;
  }

  @override
  Widget build(BuildContext context) {
    if (_pts.length < 2) {
      return _NotEnough(height: widget.height, message: widget.emptyMessage);
    }

    var lo = _pts.first.value, hi = _pts.first.value;
    var loI = 0, hiI = 0;
    for (var i = 0; i < _pts.length; i++) {
      final v = _pts[i].value;
      if (v < lo) {
        lo = v;
        loI = i;
      }
      if (v > hi) {
        hi = v;
        hiI = i;
      }
    }
    final flat = (hi - lo).abs() < 1e-18;
    final rising = _pts.last.value >= _pts.first.value;
    final tint = widget.color ??
        (flat
            ? Bk.textSecondary
            : (rising ? Bk.statusGood : Bk.statusBad));

    final active = _scrub == null ? _pts.length - 1 : _scrub!;
    final point = _pts[active];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ---- the reading, in words and digits ------------------------------
        _Readout(
          label: _scrub == null
              ? widget.readoutLabel
              : widget.formatTime(point.ts),
          value: widget.formatValue(point.value),
          valueColor: _scrub == null ? Bk.textPrimary : tint,
          trailing: _scrub == null ? widget.trailing : null,
        ),
        BkSpace.gapSm,

        // ---- the plot ------------------------------------------------------
        Semantics(
          label: widget.semanticsSummary,
          child: SizedBox(
            height: widget.height,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, c) {
                      _plotWidth = c.maxWidth;
                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapUp: (d) => _tapAt(d.localPosition.dx),
                        onHorizontalDragStart: (d) =>
                            _dragTo(d.localPosition.dx),
                        onHorizontalDragUpdate: (d) =>
                            _dragTo(d.localPosition.dx),
                        onHorizontalDragEnd: (_) => _setScrub(null),
                        onHorizontalDragCancel: () => _setScrub(null),
                        child: CustomPaint(
                          painter: _LinePainter(
                            points: _pts,
                            lo: lo,
                            hi: hi,
                            flat: flat,
                            color: tint,
                            scrub: _scrub,
                            highIndex: hiI,
                            lowIndex: loI,
                          ),
                          child: const SizedBox.expand(),
                        ),
                      );
                    },
                  ),
                ),
                // High / low live in a gutter as TEXT, so the scale is
                // readable without touching the chart.
                if (!flat) ...[
                  BkSpace.hSm,
                  SizedBox(
                    width: 84,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        _GutterLabel(
                          label: 'High',
                          value: widget.formatValue(hi),
                        ),
                        const Spacer(),
                        _GutterLabel(
                          label: 'Low',
                          value: widget.formatValue(lo),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),

        // ---- the time axis, two honest ends --------------------------------
        BkSpace.gapSm,
        Row(
          children: [
            Expanded(
              child: Text(
                widget.formatTime(_pts.first.ts),
                style: BkType.caption,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Expanded(
              child: Text(
                widget.formatTime(_pts.last.ts),
                textAlign: TextAlign.right,
                style: BkType.caption,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        BkSpace.gapXs,
        const Text(
          'Drag across the chart to read any point, or tap one to pin it.',
          style: BkType.caption,
        ),
      ],
    );
  }
}

class _Readout extends StatelessWidget {
  const _Readout({
    required this.label,
    required this.value,
    required this.valueColor,
    this.trailing,
  });

  final String label;
  final String value;
  final Color valueColor;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: BkType.labelSm, maxLines: 1),
                const SizedBox(height: BkSpace.xxs),
                Text(
                  value,
                  style: BkType.amountTitle.copyWith(color: valueColor),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          if (trailing != null) ...[BkSpace.hSm, trailing!],
        ],
      );
}

class _GutterLabel extends StatelessWidget {
  const _GutterLabel({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Text(label, style: BkType.caption, maxLines: 1),
          Text(
            value,
            style: BkType.amountSm,
            textAlign: TextAlign.right,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      );
}

/// Fewer than two points is a sentence, not a flat line.
class _NotEnough extends StatelessWidget {
  const _NotEnough({required this.height, required this.message});
  final double height;
  final String message;

  @override
  Widget build(BuildContext context) => Container(
        height: height,
        alignment: Alignment.center,
        padding: const EdgeInsets.all(BkSpace.lg),
        decoration: BoxDecoration(
          color: Bk.bgSunken,
          borderRadius: BkRadius.brMd,
          border: Border.all(color: Bk.borderHair),
        ),
        child: Text(
          message,
          textAlign: TextAlign.center,
          style: BkType.bodySm,
        ),
      );
}

class _LinePainter extends CustomPainter {
  _LinePainter({
    required this.points,
    required this.lo,
    required this.hi,
    required this.flat,
    required this.color,
    required this.scrub,
    required this.highIndex,
    required this.lowIndex,
  });

  final List<BkChartPoint> points;
  final double lo;
  final double hi;
  final bool flat;
  final Color color;
  final int? scrub;
  final int highIndex;
  final int lowIndex;

  static const double _padV = 10;

  @override
  void paint(Canvas canvas, Size size) {
    final plotH = size.height - _padV * 2;
    if (size.width <= 1 || plotH <= 1) return;

    double xAt(int i) => (i / (points.length - 1)) * size.width;
    // A FLAT MARKET IS NOT A DIVIDE BY ZERO — it draws as a centre line.
    double yAt(double v) =>
        flat ? _padV + plotH / 2 : _padV + (1 - (v - lo) / (hi - lo)) * plotH;

    // Three grid lines. Enough to read a level against; more becomes texture.
    final grid = Paint()
      ..color = Bk.borderHair
      ..strokeWidth = 1;
    for (final f in const [0.0, 0.5, 1.0]) {
      final y = _padV + f * plotH;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }

    final line = Path()..moveTo(xAt(0), yAt(points[0].value));
    for (var i = 1; i < points.length; i++) {
      line.lineTo(xAt(i), yAt(points[i].value));
    }

    // Area under the line, so the direction reads before the digits do.
    final area = Path.from(line)
      ..lineTo(size.width, _padV + plotH)
      ..lineTo(0, _padV + plotH)
      ..close();
    canvas.drawPath(
      area,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [color.withValues(alpha: 0.20), color.withValues(alpha: 0)],
        ).createShader(Rect.fromLTWH(0, 0, size.width, size.height)),
    );

    canvas.drawPath(
      line,
      Paint()
        ..color = color
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke,
    );

    // High / low ticks, so the gutter labels have something to point at.
    if (!flat) {
      final tick = Paint()
        ..color = Bk.textTertiary
        ..strokeWidth = 1;
      for (final i in [highIndex, lowIndex]) {
        final x = xAt(i);
        final y = yAt(points[i].value);
        canvas.drawLine(Offset(x - 4, y), Offset(x + 4, y), tick);
      }
    }

    // The last point: where the eye lands when no finger is on the chart.
    if (scrub == null) {
      final x = xAt(points.length - 1);
      final y = yAt(points.last.value);
      canvas.drawCircle(Offset(x, y), 3.5, Paint()..color = color);
    } else {
      final i = scrub!.clamp(0, points.length - 1);
      final x = xAt(i);
      final y = yAt(points[i].value);
      canvas.drawLine(
        Offset(x, _padV),
        Offset(x, _padV + plotH),
        Paint()
          ..color = Bk.borderStrong
          ..strokeWidth = 1,
      );
      canvas.drawCircle(Offset(x, y), 5, Paint()..color = Bk.bgBase);
      canvas.drawCircle(
        Offset(x, y),
        4,
        Paint()
          ..color = color
          ..strokeWidth = 2
          ..style = PaintingStyle.fill,
      );
    }
  }

  @override
  bool shouldRepaint(_LinePainter old) =>
      old.points != points ||
      old.points.length != points.length ||
      old.lo != lo ||
      old.hi != hi ||
      old.flat != flat ||
      old.color != color ||
      old.scrub != scrub;
}

/// A row whose content may be wider than the screen (a contract address, a
/// hash), scrolling INSIDE its own box so the page itself never moves
/// sideways. The kit has no horizontal-overflow primitive, and a detail page
/// needs exactly one.
class BkScrollRow extends StatelessWidget {
  const BkScrollRow({super.key, required this.child, this.reverse = false});

  final Widget child;

  /// Start scrolled to the END (useful for long ids where the tail matters).
  final bool reverse;

  @override
  Widget build(BuildContext context) => ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          reverse: reverse,
          physics: const ClampingScrollPhysics(),
          child: child,
        ),
      );
}
