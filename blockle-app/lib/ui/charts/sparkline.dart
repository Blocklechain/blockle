// ui/charts/sparkline.dart — the smallest honest chart in the app.
//
// A sparkline has no axes, no labels and no interaction: it is a SHAPE that
// sits beside a number, and the number is what the user reads. That is exactly
// why it needs guardrails:
//
//   • It never ships alone. [BkSparkline] takes a REQUIRED `semanticsLabel`
//     describing the shape in words ("Bitcoin, up 2.4% over 7 days"), so the
//     trend is available to a screen reader and to anyone who cannot separate
//     the up-green from the down-red. Colour is never the only reading.
//   • Fewer than two real points is not a flat line, it is a different
//     statement — the widget renders a quiet hairline rule and nothing else,
//     rather than inventing a shape.
//   • Nothing animates. A sparkline that grows on build is decoration, and it
//     would have to be undone for Reduce Motion anyway.
//
// Drawn with CustomPainter: no chart package is in this app's pubspec and none
// is being added.
library;

import 'package:flutter/material.dart';

import '../../theme.dart';

/// A tiny trend line for a list row or a stat tile.
///
/// Use for: a 7-day shape next to a holding, a net-worth trend in a header.
/// When NOT to use it: as the main chart of a screen (that is `BkPriceChart`,
/// which has a readout, axis labels and a scrub), or for anything the user has
/// to read a value off — a sparkline has no scale.
class BkSparkline extends StatelessWidget {
  const BkSparkline({
    super.key,
    required this.values,
    required this.semanticsLabel,
    this.height = 28,
    this.width,
    this.color,
    this.fill = true,
    this.strokeWidth = 1.6,
  });

  /// Oldest → newest. Pass the real series; this widget never pads it.
  final List<double> values;

  /// REQUIRED: the shape in words, for screen readers and as the non-colour
  /// reading of the trend. e.g. "Ethereum, down 1.2% over 24 hours".
  final String semanticsLabel;

  final double height;
  final double? width;

  /// Overrides the automatic up/down tint. Pass this when the sparkline sits
  /// next to a value that already carries the direction.
  final Color? color;

  /// Area tint under the line.
  final bool fill;

  final double strokeWidth;

  List<double> get _clean =>
      [for (final v in values) if (v.isFinite) v];

  @override
  Widget build(BuildContext context) {
    final pts = _clean;

    // Not enough to describe a trend: say so with a rule, draw no shape.
    if (pts.length < 2) {
      return Semantics(
        label: 'No trend data',
        child: SizedBox(
          width: width,
          height: height,
          child: Center(
            child: Container(height: 1, color: Bk.borderHair),
          ),
        ),
      );
    }

    final rising = pts.last >= pts.first;
    final tint = color ??
        (pts.last == pts.first
            ? Bk.textTertiary
            : (rising ? Bk.statusGood : Bk.statusBad));

    return Semantics(
      label: semanticsLabel,
      child: SizedBox(
        width: width,
        height: height,
        child: CustomPaint(
          painter: _SparkPainter(
            values: pts,
            color: tint,
            fill: fill,
            strokeWidth: strokeWidth,
          ),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }
}

class _SparkPainter extends CustomPainter {
  _SparkPainter({
    required this.values,
    required this.color,
    required this.fill,
    required this.strokeWidth,
  });

  final List<double> values;
  final Color color;
  final bool fill;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1 || size.height <= 2) return;

    var lo = values.first, hi = values.first;
    for (final v in values) {
      if (v < lo) lo = v;
      if (v > hi) hi = v;
    }
    // A FLAT SERIES IS NOT A DIVIDE BY ZERO. Every point at one value is a real
    // state; it draws as a centre line.
    final flat = (hi - lo).abs() < 1e-18;

    // Half a stroke of air top and bottom so the extremes are not clipped.
    final pad = strokeWidth;
    final plotH = size.height - pad * 2;
    double xAt(int i) => (i / (values.length - 1)) * size.width;
    double yAt(double v) =>
        flat ? pad + plotH / 2 : pad + (1 - (v - lo) / (hi - lo)) * plotH;

    final line = Path()..moveTo(xAt(0), yAt(values[0]));
    for (var i = 1; i < values.length; i++) {
      line.lineTo(xAt(i), yAt(values[i]));
    }

    if (fill) {
      final area = Path.from(line)
        ..lineTo(size.width, size.height)
        ..lineTo(0, size.height)
        ..close();
      canvas.drawPath(
        area,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [color.withValues(alpha: 0.18), color.withValues(alpha: 0)],
          ).createShader(Rect.fromLTWH(0, 0, size.width, size.height)),
      );
    }

    canvas.drawPath(
      line,
      Paint()
        ..color = color
        ..strokeWidth = strokeWidth
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(_SparkPainter old) =>
      old.values.length != values.length ||
      old.values.last != values.last ||
      old.values.first != values.first ||
      old.color != color ||
      old.fill != fill ||
      old.strokeWidth != strokeWidth;
}
