// screens/exchange/sections/price_chart.dart — the traded-price line.
//
// The one thing the web's Trade page had that the app's did not: a price line
// above the ladder (app.html #chart). Same data, same sentence when there is
// nothing to draw.
//
// WHAT IT PLOTS, AND WHAT IT REFUSES TO.
//
// The venue publishes no candles and no OHLC — `/public/trades/:market` is the
// only price history there is. So this is the executed-trade price in order,
// and nothing more: no interpolation across gaps, no synthetic open/close, no
// moving average. A chart that invents a shape the venue never reported would
// be the prettiest lie in the app. The header says so in words, because a line
// chart with no axis labels implies a candle chart's worth of history.
//
// THE ONE PLACE A PRICE BECOMES A DOUBLE. Everywhere else in this app a price
// is the decimal STRING the API sent, because an 18-decimal amount does not
// survive a float. Plotting is the documented exception — the web's own header
// says it in the same words — because a pixel coordinate IS a double and
// nothing is settled from it.
//
// THE LABELS ARE WIDGETS, NOT CANVAS TEXT, and that is deliberate twice over.
// They carry the venue's own strings, so no figure a user can read off this
// chart came out of a float; and text painted into a canvas is invisible to
// screen readers and to the widget tests, so an axis drawn that way is both
// inaccessible and unverifiable.
//
// THREE FIGURES AND NO MORE: the high, the low, and the last trade. The last
// one is the only figure anyone acts on, so it is the one that gets the accent
// and a pill around it — which is also why it needs no word beside it. Adding a
// fourth figure (a "last" stat line, a midpoint) would put the same number on
// screen twice, which reads as a rendering fault.
//
// Fewer than two trades is not an empty chart, it is a different statement:
// "No trades yet on this market." — the web's exact sentence, so a user moving
// between the two surfaces is told the same thing.

import 'package:flutter/material.dart';

import '../../../services/exchange_client.dart';
import '../../../theme.dart';
import '../../../ui/components.dart';
import '../../../ui/tokens.dart';

/// Height of the plot. Tall enough to read a trend on a 390pt phone, short
/// enough that the ladder — which is what people actually trade off — is still
/// close to the fold under it.
const double kPriceChartHeight = 132;

/// Room on the right for the price labels, which is where the eye ends up.
const double _kGutter = 82;
const double _kPadV = BkSpace.md;

/// Half the height of a label, for centring it on its own y.
const double _kLabelHalf = 11;

class PriceChart extends StatelessWidget {
  const PriceChart({super.key, required this.market, required this.trades});

  final ExchangeMarket market;

  /// The tape as the venue returns it: NEWEST FIRST. Reversed before plotting.
  final List<Map<String, dynamic>> trades;

  @override
  Widget build(BuildContext context) {
    // Oldest -> newest, keeping only prices that parse. A row we cannot read is
    // DROPPED, never counted as zero: a zero would drag the low to 0 and
    // flatten every real price against the top of the plot — a wrong shape
    // presented with full confidence.
    final series = <double>[];
    final texts = <String>[];
    for (final t in trades.reversed) {
      final raw = t['price'];
      final s = raw is String ? raw : raw?.toString();
      if (s == null) continue;
      final v = double.tryParse(s);
      if (v == null || !v.isFinite) continue;
      series.add(v);
      texts.add(s);
    }

    if (series.length < 2) {
      return _Frame(
        market: market,
        child: const SizedBox(
          height: kPriceChartHeight,
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              'No trades yet on this market.',
              style: BkType.bodySm,
            ),
          ),
        ),
      );
    }

    var lo = series.first;
    var hi = series.first;
    var loIdx = 0;
    var hiIdx = 0;
    for (var i = 0; i < series.length; i++) {
      if (series[i] < lo) {
        lo = series[i];
        loIdx = i;
      }
      if (series[i] > hi) {
        hi = series[i];
        hiIdx = i;
      }
    }

    // A FLAT MARKET IS NOT A DIVIDE BY ZERO. Every trade at one price is a real
    // and common state on a thin market; it draws as a centre line, and it
    // prints its price ONCE — the same figure as high, low AND last reads like
    // a rendering fault.
    final flat = (hi - lo).abs() < 1e-18;
    final rising = series.last >= series.first;
    final accent = rising ? Bk.statusGood : Bk.statusBad;

    const plotH = kPriceChartHeight - _kPadV * 2;
    double yOf(double v) =>
        flat ? _kPadV + plotH / 2 : _kPadV + (1 - (v - lo) / (hi - lo)) * plotH;

    return _Frame(
      market: market,
      // VoiceOver gets the three figures in words; the canvas is decoration.
      semantics: flat
          ? 'Traded price, flat at ${texts.last} ${market.quote}'
          : 'Traded price in ${market.quote}. Last ${texts.last}, '
              'high ${texts[hiIdx]}, low ${texts[loIdx]}.',
      child: SizedBox(
        height: kPriceChartHeight,
        child: Stack(children: [
          Positioned.fill(
            right: _kGutter,
            child: CustomPaint(
              painter: _PriceLinePainter(
                series: series,
                lo: lo,
                hi: hi,
                flat: flat,
                accent: accent,
              ),
              child: const SizedBox.expand(),
            ),
          ),
          // High / low, only when there is a range to describe.
          if (!flat) ...[
            _AxisLabel(top: _kPadV - _kLabelHalf, text: texts[hiIdx]),
            _AxisLabel(
                top: _kPadV + plotH - _kLabelHalf, text: texts[loIdx]),
          ],
          // The last trade: the only figure on here people act on, so it is the
          // one that gets the accent and the weight.
          _AxisLabel(
            top: (yOf(series.last) - _kLabelHalf)
                .clamp(0.0, kPriceChartHeight - _kLabelHalf * 2),
            text: texts.last,
            color: accent,
            emphasis: true,
          ),
        ]),
      ),
    );
  }
}

/// The chart's card and its one honest sentence about what the line is.
class _Frame extends StatelessWidget {
  const _Frame({required this.market, required this.child, this.semantics});

  final ExchangeMarket market;
  final Widget child;
  final String? semantics;

  @override
  Widget build(BuildContext context) {
    final body = BkCard(
      tone: BkCardTone.nested,
      padding: const EdgeInsets.fromLTRB(
          BkSpace.md, BkSpace.sm, BkSpace.md, BkSpace.sm),
      child: child,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkSectionHeader(
          title: 'Traded price',
          // NAMES THE UNIT AND THE LIMIT in one line: the figures are in the
          // quote currency, and they are trades rather than candles.
          subtitle: 'Every executed trade, in ${market.quote} — '
              'this venue publishes no candles.',
          padding: const EdgeInsets.only(top: BkSpace.lg, bottom: BkSpace.sm),
        ),
        semantics == null
            ? body
            : Semantics(label: semantics, container: true, child: body),
      ],
    );
  }
}

class _AxisLabel extends StatelessWidget {
  const _AxisLabel({
    required this.top,
    required this.text,
    this.color,
    this.emphasis = false,
  });

  final double top;
  final String text;
  final Color? color;

  /// The last trade. Gets a washed pill as well as the accent, so it is
  /// distinguishable from the high and the low without a word beside it — and
  /// still distinguishable with the colour removed.
  final bool emphasis;

  @override
  Widget build(BuildContext context) {
    final c = color ?? Bk.textTertiary;
    final label = Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textAlign: TextAlign.right,
      style: BkType.mono.copyWith(
        color: c,
        fontWeight: emphasis ? FontWeight.w700 : FontWeight.w400,
      ),
    );
    return Positioned(
      top: top,
      right: 0,
      width: _kGutter - BkSpace.sm,
      child: emphasis
          ? Container(
              padding: const EdgeInsets.symmetric(
                  horizontal: BkSpace.xs, vertical: BkSpace.xxs),
              decoration: BoxDecoration(
                color: c.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(BkRadius.sm),
                border: Border.all(color: c.withValues(alpha: 0.4)),
              ),
              child: label,
            )
          : label,
    );
  }
}

class _PriceLinePainter extends CustomPainter {
  _PriceLinePainter({
    required this.series,
    required this.lo,
    required this.hi,
    required this.flat,
    required this.accent,
  });

  final List<double> series;
  final double lo;
  final double hi;
  final bool flat;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final plotH = size.height - _kPadV * 2;
    if (size.width <= 1 || plotH <= 1) return;

    double xAt(int i) => (i / (series.length - 1)) * size.width;
    double yAt(double v) =>
        flat ? _kPadV + plotH / 2 : _kPadV + (1 - (v - lo) / (hi - lo)) * plotH;

    // Faint grid: top, middle, bottom. Three lines is enough to read a level
    // against; more turns into texture.
    final grid = Paint()
      ..color = Bk.borderHair
      ..strokeWidth = 1;
    for (final f in const [0.0, 0.5, 1.0]) {
      final y = _kPadV + f * plotH;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }

    // Area under the line, so the direction reads before the numbers do.
    final fill = Path()..moveTo(xAt(0), yAt(series[0]));
    for (var i = 1; i < series.length; i++) {
      fill.lineTo(xAt(i), yAt(series[i]));
    }
    fill
      ..lineTo(xAt(series.length - 1), _kPadV + plotH)
      ..lineTo(xAt(0), _kPadV + plotH)
      ..close();
    canvas.drawPath(fill, Paint()..color = accent.withValues(alpha: 0.12));

    final path = Path()..moveTo(xAt(0), yAt(series[0]));
    for (var i = 1; i < series.length; i++) {
      path.lineTo(xAt(i), yAt(series[i]));
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = accent
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke,
    );

    canvas.drawCircle(
      Offset(xAt(series.length - 1), yAt(series.last)),
      3,
      Paint()..color = accent,
    );
  }

  @override
  bool shouldRepaint(_PriceLinePainter old) =>
      old.series.length != series.length ||
      old.series.last != series.last ||
      old.lo != lo ||
      old.hi != hi ||
      old.accent != accent;
}
