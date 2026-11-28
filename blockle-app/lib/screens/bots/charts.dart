// charts.dart — the Bots dataviz: the deal-ladder preview and the Arena
// simulation chart.
//
// THERE IS NO SPARKLINE HERE. The one sparkline in the app is the kit's
// `BkSparkline` (lib/ui/charts/sparkline.dart), which makes `semanticsLabel`
// required so a trend is never carried by colour alone; this file used to ship
// a third copy of the same painter with no semantics at all.
//
// Colour now comes from the shared kit (`Bk`'s semantic roles) rather than a
// local palette, so a chart reads as part of the same app as the card it sits
// in: ONE value axis, hairline gridlines (`Bk.borderHair`), the diverging
// good/bad pair for P&L, and a three-colour categorical set for the ladder
// marks taken from the kit's status hues (info = base order, warn = safety
// orders, good = take-profit). Every number on an axis is drawn in the kit's
// tabular/mono style so digits never jitter, and the stat rows beside each
// chart carry the same figures as a table fallback.
//
// The deal-ladder preview is computed with the REAL engine helpers (bots.dart:
// qtyForUsd floors, valueOf/avgEntryOf round half-away, applyBps, scaledUsdUc) so
// the picture is the exact math a paper/live deal would execute — never a mock.

import 'package:flutter/material.dart';

import '../../agent/bots.dart' as b;
import '../../theme.dart';
import '../../ui/components.dart' show BkFiat;
import '../../ui/tokens.dart';

/// The ladder's categorical marks. Three kit status hues, deliberately distinct
/// from the violet brand so "this is a take-profit" never reads as "selected".
const Color kMarkBase = Bk.statusInfo;
const Color kMarkSafety = Bk.statusWarn;
const Color kMarkTakeProfit = Bk.statusGood;

// ===========================================================================
// Deal-ladder preview — engine-exact projection of a DCA config at [priceUsd].
// ===========================================================================
class DealLeg {
  final String kind; // 'base' | 'safety'
  final double priceUsd;
  final double usd;
  const DealLeg(this.kind, this.priceUsd, this.usd);
}

class DealPreview {
  final List<DealLeg> legs;
  final double avgEntryUsd;
  final double takeProfitUsd;
  final double maxDealUsd;
  final double dipPct; // how far the ladder covers below the entry
  final double lowUsd; // lowest safety price (chart floor)
  final double highUsd; // take-profit (chart ceiling)
  const DealPreview({
    required this.legs,
    required this.avgEntryUsd,
    required this.takeProfitUsd,
    required this.maxDealUsd,
    required this.dipPct,
    required this.lowUsd,
    required this.highUsd,
  });

  /// Compute the ladder from a DCA config, using the engine's integer math.
  static DealPreview fromDca({
    required double baseOrderUsd,
    required int safetyOrders,
    required double stepPct,
    required double volumeScale,
    required double takeProfitPct,
    required double priceUsd,
    int decimals = 9,
  }) {
    final bd = decimals;
    final priceUc = b.microUsd(priceUsd);
    final legs = <DealLeg>[];
    var totalQty = BigInt.zero;
    var totalCost = BigInt.zero;
    var maxDealUc = BigInt.zero;

    // base order
    final baseUc = b.microUsd(baseOrderUsd);
    final baseQty = b.qtyForUsd(baseUc, priceUc, bd);
    final baseCost = b.valueOf(baseQty, priceUc, bd);
    legs.add(DealLeg('base', priceUsd, baseOrderUsd));
    totalQty += baseQty;
    totalCost += baseCost;
    maxDealUc += baseUc;

    final stepBps = b.pctToBps(stepPct);
    var p = priceUc;
    for (var k = 1; k <= safetyOrders; k++) {
      p = b.applyBps(p, -stepBps);
      final sizeUc = b.scaledUsdUc(baseOrderUsd, volumeScale, k);
      final qty = b.qtyForUsd(sizeUc, p, bd);
      totalQty += qty;
      totalCost += b.valueOf(qty, p, bd);
      maxDealUc += sizeUc;
      legs.add(DealLeg('safety', (b.ucToUsd(p) ?? 0), (b.ucToUsd(sizeUc) ?? 0)));
    }

    final avgUc = b.avgEntryOf(totalCost, totalQty, bd);
    final tpUc = b.applyBps(avgUc, b.pctToBps(takeProfitPct));
    final lastUc = p;
    final dip = priceUc > BigInt.zero
        ? (priceUc - lastUc).toDouble() / priceUc.toDouble() * 100
        : 0.0;
    return DealPreview(
      legs: legs,
      avgEntryUsd: b.ucToUsd(avgUc) ?? 0,
      takeProfitUsd: b.ucToUsd(tpUc) ?? 0,
      maxDealUsd: b.ucToUsd(maxDealUc) ?? 0,
      dipPct: dip,
      lowUsd: b.ucToUsd(lastUc) ?? 0,
      highUsd: b.ucToUsd(tpUc) ?? 0,
    );
  }
}

/// Lay out a short label in the kit's mono/tabular style for a chart axis.
TextPainter _axisLabel(String s, Color c, {double size = 11}) => TextPainter(
      text: TextSpan(
        text: s,
        style: BkType.mono.copyWith(color: c, fontSize: size, height: 1),
      ),
      textDirection: TextDirection.ltr,
    )..layout();

// ===========================================================================
// Deal-ladder chart — one price axis; base (diamond), safety (circle), TP (tri).
// ===========================================================================

/// The ladder as a picture. ONE value axis, and WHICH axis is not the caller's
/// choice.
///
/// THE RULE IS STRUCTURAL HERE, like the kit's `BkAmount`: the widget derives the
/// denomination from the asset it is drawing ([baseSymbol] / [chain]) through
/// the one shared guard, so no caller — present or future — can hand it a
/// BLOCK or BLOCK-20 pair and get a dollar axis. For a BLOCK-denominated base
/// the axis becomes PERCENTAGES of the starting price, which is what the
/// engine's ladder maths actually is (step %, volume scale, take-profit %) and
/// is true at any scale. [priceRef] is then only the arbitrary unit the
/// percentages are measured against and is never printed.
class LadderChart extends StatelessWidget {
  const LadderChart({
    super.key,
    required this.preview,
    required this.priceRef,
    required this.baseSymbol,
    this.chain,
  });

  final DealPreview preview;

  /// The reference the ladder was computed at. Printed as a price ONLY when
  /// [fiat] is true; otherwise it is just the 100% line.
  final double priceRef;

  /// The asset being laddered, and its chain when known. These decide the axis.
  final String baseSymbol;
  final String? chain;

  /// True when this asset may carry a dollar axis at all.
  bool get fiat => BkFiat.allowed(chain: chain, symbol: baseSymbol);

  @override
  Widget build(BuildContext context) => Semantics(
        label: fiat
            ? 'Order ladder: base order, safety orders and the take-profit '
                'target. The same figures are listed under the chart.'
            : 'Order ladder as percentages of the starting price: base order, '
                'safety orders and the take-profit target. The same figures '
                'are listed under the chart.',
        child: SizedBox(
          height: 300,
          width: double.infinity,
          child: CustomPaint(
              painter: _LadderPainter(preview, priceRef, fiat: fiat)),
        ),
      );
}

class _LadderPainter extends CustomPainter {
  _LadderPainter(this.p, this.price, {required this.fiat});

  /// Whether the axis is a dollar axis. Set by [LadderChart] from the asset —
  /// never passed in from a screen.
  final bool fiat;

  final DealPreview p;
  final double price;

  @override
  void paint(Canvas canvas, Size size) {
    const padL = 54.0, padR = BkSpace.lg, padT = BkSpace.lg, padB = BkSpace.xl;
    final lo = (p.lowUsd < p.avgEntryUsd ? p.lowUsd : p.avgEntryUsd) * 0.995;
    final hi = p.highUsd * 1.004;
    final rng = (hi - lo).abs() < 1e-9 ? 1.0 : (hi - lo);
    double yv(double v) => padT + (hi - v) / rng * (size.height - padT - padB);
    final plotW = size.width - padL - padR;

    // THE AXIS. Dollars for a priceable asset; percentages of the starting
    // price for a BLOCK-denominated one, where a dollar level would be a
    // number nobody can source.
    String axis(double v) => fiat
        ? '\$${v.toStringAsFixed(1)}'
        : '${(v / (price == 0 ? 1 : price) * 100).toStringAsFixed(1)}%';

    // gridlines + value labels (one axis)
    for (var g = 0; g <= 5; g++) {
      final val = lo + rng * g / 5, y = yv(val);
      canvas.drawLine(Offset(padL, y), Offset(size.width - padR, y),
          Paint()..color = Bk.borderHair..strokeWidth = 1);
      final lbl = _axisLabel(axis(val), Bk.textTertiary);
      lbl.paint(canvas, Offset(padL - 9 - lbl.width, y - lbl.height / 2));
    }

    // current price (dashed) + avg-entry band
    final cy = yv(price);
    _dashed(canvas, Offset(padL, cy), Offset(size.width - padR, cy),
        Bk.textSecondary, 1.2);
    _axisLabel(fiat ? 'now \$${price.toStringAsFixed(1)}' : 'start',
            Bk.textSecondary)
        .paint(canvas, Offset(padL + BkSpace.xs + 2, cy - BkSpace.xl + 4));
    final ay = yv(p.avgEntryUsd);
    canvas.drawRect(
      Rect.fromLTRB(padL, ay < cy ? ay : cy, padL + plotW, ay < cy ? cy : ay),
      Paint()..color = Bk.brandWash,
    );

    void marker(double y, Color color, String shape, String label, double? usd) {
      canvas.drawLine(Offset(padL, y), Offset(padL + plotW * 0.62, y),
          Paint()..color = color..strokeWidth = 2.5);
      final mx = padL + plotW * 0.62 + 10;
      final paint = Paint()..color = color;
      if (shape == 'diamond') {
        canvas.save();
        canvas.translate(mx, y);
        canvas.rotate(0.785398);
        canvas.drawRect(const Rect.fromLTWH(-4, -4, 8, 8), paint);
        canvas.restore();
      } else if (shape == 'tri') {
        final path = Path()
          ..moveTo(mx, y - 5)
          ..lineTo(mx + 5, y + 4)
          ..lineTo(mx - 5, y + 4)
          ..close();
        canvas.drawPath(path, paint);
      } else {
        canvas.drawCircle(Offset(mx, y), 4.2, paint);
      }
      _axisLabel(label, Bk.textSecondary)
          .paint(canvas, Offset(mx + 11, y - BkSpace.sm + 2));
      // The order SIZE is a dollar figure from the config, so it is withheld
      // on a BLOCK pair rather than relabelled — the rows under the chart say
      // it in the quote asset instead.
      if (usd != null && fiat) {
        final u = _axisLabel('\$${usd.round()}', Bk.textTertiary);
        u.paint(canvas, Offset(size.width - padR - u.width, y - u.height / 2));
      }
    }

    // take-profit (triangle, good)
    marker(yv(p.takeProfitUsd), kMarkTakeProfit, 'tri',
        'TP ${axis(p.takeProfitUsd)}', null);
    // avg-entry line (dashed, brand)
    _dashed(canvas, Offset(padL, ay), Offset(size.width - padR, ay), Bk.brand, 1.4);
    _axisLabel('avg ${axis(p.avgEntryUsd)}', Bk.brand)
        .paint(canvas, Offset(padL + BkSpace.xs + 2, ay + BkSpace.xxs));
    // orders
    for (var i = 0; i < p.legs.length; i++) {
      final lg = p.legs[i];
      if (lg.kind == 'base') {
        marker(yv(lg.priceUsd), kMarkBase, 'diamond', 'Base', lg.usd);
      } else {
        marker(yv(lg.priceUsd), kMarkSafety, 'circle', 'Safety $i', lg.usd);
      }
    }
  }

  void _dashed(Canvas c, Offset a, Offset bPt, Color color, double w) {
    final paint = Paint()..color = color..strokeWidth = w;
    const dash = 4.0, gap = 4.0;
    final total = (bPt - a).distance;
    final dir = (bPt - a) / total;
    var d = 0.0;
    while (d < total) {
      final s = a + dir * d;
      final e = a + dir * (d + dash).clamp(0, total);
      c.drawLine(s, e, paint);
      d += dash + gap;
    }
  }

  @override
  bool shouldRepaint(_LadderPainter old) =>
      old.p != p || old.price != price || old.fiat != fiat;
}

// ===========================================================================
// Arena sim chart — price path (area+line) with buy (diamond) / sell (triangle)
// fills up to [upto]. The equity numbers live in the stat rows (table fallback).
// ===========================================================================
class SimChart extends StatelessWidget {
  const SimChart({
    super.key,
    required this.path,
    required this.fills,
    this.upto,
  });
  final List<double> path;
  final List<Map<String, dynamic>> fills; // {t, side, priceUsd}
  final int? upto;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 280,
        width: double.infinity,
        child: CustomPaint(painter: _SimPainter(path, fills, upto)),
      );
}

class _SimPainter extends CustomPainter {
  _SimPainter(this.path, this.fills, this.upto);
  final List<double> path;
  final List<Map<String, dynamic>> fills;
  final int? upto;

  @override
  void paint(Canvas canvas, Size size) {
    if (path.length < 2) return;
    const padL = 46.0, padR = BkSpace.lg - 2, padT = BkSpace.md, padB = BkSpace.lg;
    var lo = path.reduce((a, c) => a < c ? a : c);
    var hi = path.reduce((a, c) => a > c ? a : c);
    var rng = (hi - lo).abs() < 1e-9 ? 1.0 : (hi - lo);
    lo -= rng * 0.08;
    hi += rng * 0.08;
    rng = hi - lo;
    double x(int i) => padL + i / (path.length - 1) * (size.width - padL - padR);
    double yv(double v) => padT + (hi - v) / rng * (size.height - padT - padB);

    for (var g = 0; g <= 4; g++) {
      final val = lo + rng * g / 4, y = yv(val);
      canvas.drawLine(Offset(padL, y), Offset(size.width - padR, y),
          Paint()..color = Bk.borderHair..strokeWidth = 1);
      final lbl =
          _axisLabel('\$${val.toStringAsFixed(0)}', Bk.textTertiary, size: 10);
      lbl.paint(canvas, Offset(padL - 7 - lbl.width, y - lbl.height / 2));
    }

    final up = (upto ?? path.length - 1).clamp(0, path.length - 1);
    final line = Path()..moveTo(x(0), yv(path[0]));
    for (var i = 1; i <= up; i++) {
      line.lineTo(x(i), yv(path[i]));
    }
    final area = Path.from(line)
      ..lineTo(x(up), size.height - padB)
      ..lineTo(x(0), size.height - padB)
      ..close();
    canvas.drawPath(
      area,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Bk.brand.withValues(alpha: 0.2), Bk.brand.withValues(alpha: 0)],
        ).createShader(Offset.zero & size),
    );
    canvas.drawPath(
      line,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round
        ..color = Bk.brand,
    );

    for (final f in fills) {
      final ti = f['t'] as int;
      if (ti > up) continue;
      final px = x(ti), py = yv((f['priceUsd'] as num).toDouble());
      final buy = f['side'] == 'buy';
      final paint = Paint()..color = buy ? kMarkBase : kMarkTakeProfit;
      if (buy) {
        canvas.save();
        canvas.translate(px, py);
        canvas.rotate(0.785398);
        canvas.drawRect(const Rect.fromLTWH(-3.5, -3.5, 7, 7), paint);
        canvas.restore();
      } else {
        final tri = Path()
          ..moveTo(px, py - 5)
          ..lineTo(px + 5, py + 4)
          ..lineTo(px - 5, py + 4)
          ..close();
        canvas.drawPath(tri, paint);
      }
    }
    final hx = x(up), hy = yv(path[up]);
    canvas.drawCircle(Offset(hx, hy), 3.5, Paint()..color = Bk.brand);
  }

  @override
  bool shouldRepaint(_SimPainter old) =>
      old.path != path || old.upto != upto || old.fills != fills;
}
