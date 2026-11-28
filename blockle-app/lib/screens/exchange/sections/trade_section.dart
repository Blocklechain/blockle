// screens/exchange/sections/trade_section.dart — the book, the tape, the ticket.
//
// THE LADDER IS THE DEPTH CHART. Each level carries a background bar sized by
// the CUMULATIVE size from the best price outwards, scaled to the deepest side,
// so the shape of the book is readable without a second widget and without a
// chart library. Asks are drawn reversed — best ask at the bottom of its block —
// so the best ask abuts the best bid across the spread row, which is the way a
// book is read everywhere else.
//
// AND EVERY LEVEL IS TAPPABLE: a tap fills the limit price. It does NOT change
// the side. Hitting an ask is a buy and hitting a bid is a sell, so a ladder
// that set the side too would turn one misplaced thumb on a price into a
// reversed order, and the side is the one field on the ticket nobody should
// change without meaning to.
//
// `priceDecimals` IS THE TRAP ON THIS SCREEN. A price is quote base units per
// whole unit of base times 10^priceDecimals, and `priceDecimals` is per market
// — 0 on the twenty-four USDT/BLOCK markets and 1, 2, 4, 5 or 8 on the BTC- and
// USDC-quoted ones. Format or parse one with the quote's decimals alone and the
// figure is wrong by that power of ten in opposite directions on the way in and
// the way out. So no price, size, order value or fee on this screen is computed
// in a `double`: every one of them goes through [ExTicketQuote], which is the
// venue's own integer arithmetic ported field for field.
//
// LIMIT ORDERS ONLY. The venue has no market order — POST /v1/orders takes
// market/side/price/amount and nothing else — so there is no order-type picker,
// and the ticket says so rather than leaving a user looking for one.
//
// A CLOSED MARKET STILL OPENS HERE. The book, the tape and the cancels are
// intact on a closed market; what is refused is a NEW ORDER, with the venue's
// own sentence saying why. The ticket is replaced by that sentence instead of
// offering a button that answers 409.
//
// THE PLACE BUTTON IS PINNED TO THE BOTTOM, and that is the one structural
// change this screen needed. The order of the page is book, tape, ticket — the
// right reading order — which used to mean that the act of placing an order was
// three scrolls below the price you had just tapped, and that the venue's answer
// to it appeared at whatever scroll offset the button happened to be at. Now the
// fields scroll and the action does not: it sits in the thumb zone with the
// reason it is unavailable, and the venue's own outcome lands in the same place
// the thumb just was. Nothing else about the ticket moved, and there is still
// exactly ONE primary action on this screen.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../services/exchange_amount.dart';
import '../../../services/exchange_client.dart';
import '../../../state/exchange_controller.dart';
import '../../../theme.dart';
import '../../../ui/components.dart';
import '../../../ui/tokens.dart';
import '../../account_auth_screen.dart';
import '../exchange_ui.dart';
import 'price_chart.dart';

/// A ladder / tape column heading. The columns are LABELLED WITH THEIR ASSETS:
/// "Price" alone on a PERBUG-BTC ladder is the field people misread.
Widget _colHead(String t, {bool right = false}) => Text(
      t,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textAlign: right ? TextAlign.right : TextAlign.left,
      style: BkType.labelSm.copyWith(color: Bk.textTertiary),
    );

class TradeSection extends StatefulWidget {
  const TradeSection({super.key, required this.c, required this.onPickMarket});
  final ExchangeController c;
  final VoidCallback onPickMarket;

  @override
  State<TradeSection> createState() => _TradeSectionState();
}

class _TradeSectionState extends State<TradeSection> {
  /// THE TICKET'S FIELDS LIVE HERE, not in a ticket widget, because the LADDER
  /// writes to the price field and the PINNED BUTTON reads both of them. Two
  /// widgets that each own a TextEditingController for the same value is how a
  /// tapped level ends up filling a field the submit button cannot see.
  final _price = TextEditingController();
  final _amount = TextEditingController();
  String _side = 'buy';

  bool _busy = false;
  String? _error;
  String? _result;
  bool _resultOk = false;

  @override
  void dispose() {
    _price.dispose();
    _amount.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.c;
    final m = c.selectedMarket;
    if (m == null) {
      return ExBody(children: [
        const ExHeader(title: 'Trade'),
        if (c.marketsError != null) ...[
          ExError(
            what: 'the market list',
            message: c.marketsError!,
            onRetry: c.loadMarkets,
          ),
          BkSpace.gapLg,
        ],
        BkEmptyState(
          icon: Icons.storefront_outlined,
          headline: 'Pick a market to trade.',
          body: 'The book, the recent trades and the price line are public — '
              'you only need your account to place an order.',
          actionLabel: 'Choose a market',
          onAction: widget.onPickMarket,
        ),
      ]);
    }

    final buying = _side == 'buy';
    final fees = c.fees;
    final q = ExTicketQuote.of(
      market: m,
      buying: buying,
      priceText: _price.text,
      amountText: _amount.text,
      takerBps: fees?.takerBps,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ExBody(children: [
            ExHeader(
              title: m.pair,
              // IN ITS OWN QUOTE UNIT. No dollar sign and no conversion, which
              // is what lets a BLOCK market show a live price at all.
              note: m.last == null
                  ? 'No trades yet on this market.'
                  : 'Last traded at ${figStr(m.lastText, m.last)} ${m.quote}.',
              trailing: BkButton.secondary(
                label: 'Switch',
                size: BkButtonSize.compact,
                expand: false,
                onPressed: widget.onPickMarket,
              ),
            ),
            _MarketState(m: m),
            // THE PRICE LINE, above the ladder — matching the web's Trade page,
            // which had a chart here while the app had only the ladder. Same
            // source (/public/trades), same sentence when there is nothing to
            // draw.
            PriceChart(market: m, trades: c.trades),
            _Book(c: c, m: m, onPickPrice: _fillPrice),
            _Tape(c: c, m: m),
            _TicketFields(
              c: c,
              m: m,
              q: q,
              price: _price,
              amount: _amount,
              side: _side,
              onSide: (s) => setState(() {
                _side = s;
                _error = null;
                _result = null;
              }),
              onEdited: () => setState(() {}),
              onSignIn: _signIn,
            ),
            _OrdersHere(c: c),
          ]),
        ),
        // THE ONE PRIMARY ACTION, in the thumb zone, with the venue's answer
        // to the last one directly above it.
        _PlaceBar(
          c: c,
          m: m,
          q: q,
          buying: buying,
          busy: _busy,
          error: _error,
          result: _result,
          resultOk: _resultOk,
          priceEmpty: _price.text.trim().isEmpty,
          amountEmpty: _amount.text.trim().isEmpty,
          onSubmit: () => _submit(q),
        ),
      ],
    );
  }

  Future<void> _signIn() async {
    final c = widget.c;
    final ok = await requireAccount(context,
        reason: 'Sign in to place an order on the Blockle exchange.');
    if (ok) await c.loadAccount();
  }

  /// A tapped level fills the price, as the venue would render it — so what
  /// lands in the field is at the market's own [ExchangeMarket.priceScale] and
  /// not a reformatted double.
  void _fillPrice(ExchangeMarket m, OrderLevel l) {
    // The venue's string when it sent one; otherwise the parsed figure at this
    // market's OWN scale — never a bare `num.toString()`, which goes
    // exponential below 1e-6 and would put "1.2e-7" in the price field.
    final text = (l.priceText != null && l.priceText!.trim().isNotEmpty)
        ? l.priceText!.trim()
        : exFixed(l.price, m.priceScale);
    _price.text = text;
    _price.selection = TextSelection.collapsed(offset: text.length);
    setState(() {});
  }

  Future<void> _submit(ExTicketQuote q) async {
    final c = widget.c;
    final m = c.selectedMarket;
    if (m == null) return;
    setState(() {
      _busy = true;
      _error = null;
      _result = null;
    });
    // WHAT GOES ON THE WIRE IS WHAT WAS SHOWN. Both fields are re-rendered from
    // the parsed integers at the market's own scales, so a trailing dot, a
    // leading zero or an exponent in the text box cannot reach the venue, and
    // the price submitted is the price the ticket priced.
    final res = await c.placeOrder(
      market: m.id,
      side: _side,
      type: 'limit',
      size: exFormat(q.amount!, m.baseDecimals),
      price: exFormatPrice(m, q.price!),
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = res.ok ? null : res.summary;
      // THE VENUE'S OWN OUTCOME, not "order placed". "Filled 5 of 5" and
      // "resting on the book, 1 of 5 filled" are different things to hold.
      _result = res.ok ? res.summary : null;
      _resultOk = res.ok && res.complete;
    });
    if (res.ok) _amount.clear();
  }
}

/// The venue's own sentence about this market's state. Shown in full here —
/// MARKETS clamps it to keep a 40-row list scannable, and this is where the
/// whole thing belongs, next to the ticket it governs.
class _MarketState extends StatelessWidget {
  const _MarketState({required this.m});
  final ExchangeMarket m;

  @override
  Widget build(BuildContext context) {
    final closed = m.closed;
    final caveat = m.caveat;
    if (closed == null && caveat == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: BkSpace.sm),
      child: Column(children: [
        if (closed != null)
          ExCard(
            tone: ExTone.bad,
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const ExPill('CLOSED TO NEW ORDERS', tone: ExTone.bad),
              BkSpace.gapSm,
              Text(closed, style: BkType.body),
              BkSpace.gapSm,
              const Text(
                'The book, the trade history and cancelling an order you '
                'already have are all unaffected.',
                style: BkType.bodySm,
              ),
            ]),
          ),
        if (closed != null && caveat != null) BkSpace.gapMd,
        if (caveat != null)
          ExCard(
            tone: ExTone.warn,
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const ExPill('KNOWN GAP', tone: ExTone.warn),
              BkSpace.gapSm,
              Text(caveat, style: BkType.body),
            ]),
          ),
      ]),
    );
  }
}

class _Book extends StatelessWidget {
  const _Book({required this.c, required this.m, required this.onPickPrice});
  final ExchangeController c;
  final ExchangeMarket m;
  final void Function(ExchangeMarket m, OrderLevel l) onPickPrice;

  /// How many levels a side shows. The venue publishes more; eight a side is
  /// what fits above the ticket without the ticket leaving the screen.
  static const int _depth = 8;

  @override
  Widget build(BuildContext context) {
    // A SKELETON ONLY WHILE A REQUEST IS ACTUALLY OUT. `loadingMarket` is
    // cleared on both paths out of selectMarket, so this cannot outlive it, and
    // it is never drawn over a book we already have — a 3s poll tick must not
    // blink the ladder.
    if (c.loadingMarket && c.book == null) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const BkSectionHeader(title: 'Order book'),
        ExCard(
          padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
          child: Semantics(
            label: 'Loading the order book',
            child: BkSkeleton.tiles(count: 5),
          ),
        ),
      ]);
    }
    final err = c.marketError;
    if (err != null) {
      return Padding(
        padding: const EdgeInsets.only(top: BkSpace.lg),
        child: ExError(
          what: 'the order book',
          message: err,
          onRetry: () => c.selectMarket(m.id),
        ),
      );
    }

    final b = c.book;
    if (b == null || b.isEmpty) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const BkSectionHeader(title: 'Order book'),
        BkEmptyState(
          compact: true,
          icon: Icons.layers_outlined,
          headline: 'Nothing resting here yet',
          body: 'No orders on ${m.pair} yet. An empty book is not a price — '
              'nothing here is quoting.',
        ),
      ]);
    }

    final asks = b.asks.take(_depth).toList();
    final bids = b.bids.take(_depth).toList();

    // CUMULATIVE FROM THE BEST PRICE OUTWARDS, per side, and both bars scaled
    // to the deeper of the two totals — so the two blocks are comparable and a
    // thin side looks thin.
    final askCum = _cumulative(asks);
    final bidCum = _cumulative(bids);
    final scale = [
      if (askCum.isNotEmpty) askCum.last,
      if (bidCum.isNotEmpty) bidCum.last,
    ].fold<double>(0, (a, v) => v > a ? v : a);

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const BkSectionHeader(
        title: 'Order book',
        subtitle: 'Tap a level to use its price. The side stays as you set it.',
      ),
      ExCard(
        padding: const EdgeInsets.symmetric(
            horizontal: BkSpace.sm, vertical: BkSpace.md),
        child: Column(children: [
          Row(children: [
            Expanded(flex: 4, child: _colHead('Price · ${m.quote}')),
            Expanded(
                flex: 4, child: _colHead('Amount · ${m.base}', right: true)),
            Expanded(flex: 3, child: _colHead('Total', right: true)),
          ]),
          const SizedBox(height: BkSpace.xs),
          for (var i = asks.length - 1; i >= 0; i--)
            _Level(
              m: m,
              l: asks[i],
              cumulative: askCum[i],
              scale: scale,
              isBid: false,
              onTap: () => onPickPrice(m, asks[i]),
            ),
          _Spread(b: b, m: m),
          for (var i = 0; i < bids.length; i++)
            _Level(
              m: m,
              l: bids[i],
              cumulative: bidCum[i],
              scale: scale,
              isBid: true,
              onTap: () => onPickPrice(m, bids[i]),
            ),
        ]),
      ),
    ]);
  }

  /// Running totals, index-aligned with [levels].
  ///
  /// A `double` is honest HERE and nowhere else on this screen: this feeds a
  /// bar's width in logical pixels, which is a drawing instruction and not a
  /// claim about money. Every figure a user could act on goes through the
  /// integer path.
  static List<double> _cumulative(List<OrderLevel> levels) {
    final out = <double>[];
    var run = 0.0;
    for (final l in levels) {
      run += l.size.toDouble();
      out.add(run);
    }
    return out;
  }
}

class _Level extends StatelessWidget {
  const _Level({
    required this.m,
    required this.l,
    required this.cumulative,
    required this.scale,
    required this.isBid,
    required this.onTap,
  });
  final ExchangeMarket m;
  final OrderLevel l;
  final double cumulative;
  final double scale;
  final bool isBid;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tone = isBid ? Bk.statusGood : Bk.statusBad;
    final factor = scale <= 0 ? 0.0 : (cumulative / scale).clamp(0.0, 1.0);
    return Semantics(
      button: true,
      label: '${isBid ? 'Bid' : 'Ask'} ${figStr(l.priceText, l.price)} '
          '${m.quote}, ${figStr(l.sizeText, l.size)} ${m.base}. '
          'Use this price.',
      child: InkWell(
        onTap: onTap,
        borderRadius: BkRadius.brSm,
        // A LADDER ROW IS DELIBERATELY DENSER THAN THE 44pt FLOOR. Eight levels
        // a side at 44pt is 700pt of book and no ticket; the depth shape is the
        // product here. Nothing is only reachable this way — the price can be
        // typed, and the row has a full VoiceOver label.
        child: Stack(children: [
          // THE DEPTH BAR. Grown from the right so the numbers stay legible
          // over their own side's wash and the two blocks read as one shape.
          Positioned.fill(
            child: Align(
              alignment: Alignment.centerRight,
              child: FractionallySizedBox(
                widthFactor: factor,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: tone.withValues(alpha: 0.13),
                    borderRadius: BkRadius.brSm,
                  ),
                  child: const SizedBox.expand(),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(
                vertical: BkSpace.sm, horizontal: BkSpace.xs),
            child: Row(children: [
              Expanded(
                flex: 4,
                child: Text(
                  // The venue's own decimal string for the level, which is
                  // already at this market's price scale. Reformatting it
                  // through a double is how `0.00000012` becomes `1.2e-7`.
                  figStr(l.priceText, l.price),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: BkType.mono.copyWith(color: tone),
                ),
              ),
              Expanded(
                flex: 4,
                child: Text(
                  figStr(l.sizeText, l.size),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: BkType.mono,
                ),
              ),
              Expanded(
                flex: 3,
                child: Text(
                  exFixed(cumulative, _cumDecimals(m)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: BkType.mono.copyWith(color: Bk.textTertiary),
                ),
              ),
            ]),
          ),
        ]),
      ),
    );
  }

  /// A running total is a SUM OF SIZES, so it is shown at a human number of
  /// places rather than at an 18-decimal asset's full scale — which would not
  /// fit the column and which nobody trades on. It is a summary, and the exact
  /// figure per level is in the column beside it.
  static int _cumDecimals(ExchangeMarket m) => m.baseDecimals >= 8 ? 4 : 2;
}

class _Spread extends StatelessWidget {
  const _Spread({required this.b, required this.m});
  final OrderBook b;
  final ExchangeMarket m;

  @override
  Widget build(BuildContext context) {
    // IN INTEGERS, from the venue's own price strings. See [exBookMid]: the
    // double average is a float artefact on a 16-place market, and this row
    // prints its figure beside a quote ticker, where it reads as a price.
    final mid = exBookMid(m, b);
    final spread = _spread(b);
    return Container(
      margin: const EdgeInsets.symmetric(vertical: BkSpace.sm),
      padding: const EdgeInsets.symmetric(
          vertical: BkSpace.sm, horizontal: BkSpace.sm),
      decoration: BoxDecoration(
        color: Bk.bgRaised2,
        borderRadius: BkRadius.brSm,
        border: Border.all(color: Bk.borderHair),
      ),
      // Flexible, and every figure ellipsizes: a 16-place mid plus "spread N%"
      // is wider than the ladder gets on a 390pt phone, and the spread row is
      // the one line in the book nobody should have to decode around an
      // overflow stripe.
      child: Row(children: [
        Flexible(
          child: Text(
            mid == null
                ? 'one-sided book — no mid'
                : 'mid ${exFormatPrice(m, mid)} ${m.quote}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: BkType.mono.copyWith(fontWeight: FontWeight.w700),
          ),
        ),
        const Spacer(),
        if (spread != null)
          Text('spread $spread%',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: BkType.amountSm),
      ]),
    );
  }

  static String? _spread(OrderBook b) {
    if (b.bids.isEmpty || b.asks.isEmpty) return null;
    final bid = b.bids.first.price, ask = b.asks.first.price;
    final mid = (bid + ask) / 2;
    if (mid <= 0) return null;
    return ((ask - bid) / mid * 100).toStringAsFixed(2);
  }
}

class _Tape extends StatelessWidget {
  const _Tape({required this.c, required this.m});
  final ExchangeController c;
  final ExchangeMarket m;

  @override
  Widget build(BuildContext context) {
    final empty = c.trades.isEmpty;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const BkSectionHeader(
        title: 'Recent trades',
        subtitle: 'Green is a buy taking the offer, red is a sell hitting the '
            'bid.',
      ),
      if (empty)
        BkEmptyState(
          compact: true,
          icon: Icons.receipt_long_outlined,
          headline: 'No trades yet',
          body: c.marketError == null
              ? 'No trades yet on ${m.pair}.'
              : 'The trade history could not be read: ${c.marketError}',
        )
      else
        ExCard(
          padding: const EdgeInsets.symmetric(
              horizontal: BkSpace.sm, vertical: BkSpace.md),
          child: Column(children: [
            Row(children: [
              Expanded(flex: 5, child: _colHead('Price · ${m.quote}')),
              Expanded(
                  flex: 5, child: _colHead('Amount · ${m.base}', right: true)),
            ]),
            const SizedBox(height: BkSpace.xs),
            for (final t in c.trades.take(15))
              Padding(
                padding: const EdgeInsets.symmetric(
                    vertical: BkSpace.xxs, horizontal: BkSpace.xs),
                child: Row(children: [
                  Expanded(
                    flex: 5,
                    child: Text(
                      fig(t['price']),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BkType.mono.copyWith(
                        color: (t['takerSide'] ?? '').toString() == 'buy'
                            ? Bk.statusGood
                            : Bk.statusBad,
                      ),
                    ),
                  ),
                  Expanded(
                    flex: 5,
                    // `base`, the venue's key for a tape amount. The WEB
                    // reads `amount` here and renders nothing; that is not
                    // a bug to port.
                    child: Text(
                      fig(t['base']),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                      style: BkType.mono,
                    ),
                  ),
                ]),
              ),
          ]),
        ),
    ]);
  }
}

/// The ticket's fields — side, price, amount, the two floors and the
/// economics. The BUTTON is not here: it is pinned to the bottom of the
/// section, which is the only reason this is a separate widget.
class _TicketFields extends StatelessWidget {
  const _TicketFields({
    required this.c,
    required this.m,
    required this.q,
    required this.price,
    required this.amount,
    required this.side,
    required this.onSide,
    required this.onEdited,
    required this.onSignIn,
  });

  final ExchangeController c;
  final ExchangeMarket m;
  final ExTicketQuote q;
  final TextEditingController price;
  final TextEditingController amount;
  final String side;
  final ValueChanged<String> onSide;
  final VoidCallback onEdited;
  final Future<void> Function() onSignIn;

  @override
  Widget build(BuildContext context) {
    // THREE SEPARATE REASONS THE TICKET CAN BE UNAVAILABLE, each said out loud,
    // because they need three different things from the user. The fourth —
    // the order itself being invalid — belongs on the fields and on the
    // pinned button, not here.
    if (!m.open) {
      // The sentence itself is already on screen in _MarketState; repeating it
      // here would be the same paragraph twice.
      return Padding(
        padding: const EdgeInsets.only(top: BkSpace.xl),
        child: ExCard(
          tone: ExTone.bad,
          child: Text(
            'New orders on ${m.pair} are refused by the venue right now — the '
            'reason is above. Cancelling an order you already have still works.',
            style: BkType.body,
          ),
        ),
      );
    }
    if (!c.tradable) {
      return Padding(
        padding: const EdgeInsets.only(top: BkSpace.xl),
        child: ExCard(
          tone: ExTone.warn,
          child: Text(
            'Trading on ${m.pair} opens when the venue does. The venue reports '
            'it is not open for business yet, so an order placed now would be '
            'refused.',
            style: BkType.body,
          ),
        ),
      );
    }
    if (!c.signedIn) {
      return BkEmptyState(
        icon: Icons.lock_outline,
        headline: 'Sign in to place an order',
        body: 'Sign in to your Blockle account to place an order. The exchange '
            'uses your Blockle account — it has no separate login.',
        actionLabel: 'Sign in',
        onAction: onSignIn,
      );
    }

    final buying = side == 'buy';
    final fees = c.fees;

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      BkSectionHeader(
        title: 'Place an order',
        subtitle: buying
            ? 'You spend ${m.quote} and receive ${m.base}.'
            : 'You spend ${m.base} and receive ${m.quote}.',
      ),
      ExCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SegmentedButton<String>(
            segments: [
              ButtonSegment(value: 'buy', label: Text('Buy ${m.base}')),
              ButtonSegment(value: 'sell', label: Text('Sell ${m.base}')),
            ],
            selected: {side},
            showSelectedIcon: false,
            onSelectionChanged: (s) => onSide(s.first),
          ),
          BkSpace.gapMd,
          const BkNotice(
            message: 'LIMIT ONLY — this venue has no market order, so an order '
                'sits on the book until it fills at your price or you cancel '
                'it.',
            tone: BkTone.neutral,
            icon: Icons.schedule_rounded,
          ),
          BkSpace.gapLg,
          TextField(
            controller: price,
            onChanged: (_) => onEdited(),
            // Decimal TEXT, not a number field: a price is sent as a STRING and
            // must never pass through a double.
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
            ],
            style: BkType.mono,
            decoration: InputDecoration(
              labelText: 'Limit price (${m.quote})',
              helperText: 'up to ${m.priceScale} decimal '
                  '${m.priceScale == 1 ? 'place' : 'places'} on this market',
              helperMaxLines: 2,
              errorMaxLines: 3,
              errorText: price.text.trim().isEmpty ? null : q.priceError,
            ),
          ),
          BkSpace.gapMd,
          TextField(
            controller: amount,
            onChanged: (_) => onEdited(),
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
            ],
            style: BkType.mono,
            decoration: InputDecoration(
              labelText: 'Amount (${m.base})',
              helperText: 'how much ${m.base} this order is for',
              helperMaxLines: 2,
              errorMaxLines: 3,
              errorText: amount.text.trim().isEmpty ? null : q.amountError,
            ),
          ),
          BkSpace.gapLg,
          _Minimums(m: m, q: q),
          BkSpace.gapMd,
          const BkDivider(),
          _Economics(c: c, m: m, q: q, fees: fees),
        ]),
      ),
    ]);
  }
}

/// BOTH FLOORS, ALWAYS BOTH.
///
/// The venue enforces a minimum SIZE (`minBase`) and a minimum ORDER VALUE
/// (`minNotional`) and they are independent: 1,000 RTM clears the size floor on
/// RTM-USDT and is still refused if it prices under 5 USDT. Showing one sends
/// someone to fix the wrong constraint — they raise the amount a little, get the
/// same refusal, and have no idea which number the venue is objecting to.
class _Minimums extends StatelessWidget {
  const _Minimums({required this.m, required this.q});
  final ExchangeMarket m;
  final ExTicketQuote q;

  @override
  Widget build(BuildContext context) {
    final minBase = m.minBase;
    final minNotional = m.minNotional;
    if ((minBase == null || minBase.isEmpty) &&
        (minNotional == null || minNotional.isEmpty)) {
      return const SizedBox.shrink();
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('BOTH MINIMUMS APPLY',
          style: BkType.labelSm.copyWith(color: Bk.textTertiary)),
      const SizedBox(height: BkSpace.xs),
      if (minBase != null && minBase.isNotEmpty)
        _row('Smallest size', '$minBase ${m.base}', q.belowMinBase),
      if (minNotional != null && minNotional.isNotEmpty)
        _row('Smallest order value', '$minNotional ${m.quote}',
            q.belowMinNotional),
    ]);
  }

  static Widget _row(String label, String value, bool failing) => Padding(
        padding: const EdgeInsets.only(bottom: BkSpace.xxs),
        child: Row(children: [
          Icon(
              failing
                  ? Icons.error_outline_rounded
                  : Icons.check_circle_outline_rounded,
              size: 14,
              color: failing ? Bk.statusBad : Bk.textTertiary),
          BkSpace.hXs,
          Expanded(
            child: Text(
              failing
                  ? '$label $value — this order is under it'
                  : '$label $value',
              style: failing
                  ? BkType.bodySm.copyWith(color: Bk.statusBad)
                  : BkType.bodySm,
            ),
          ),
        ]),
      );
}

/// Available, order value, and the fee — in the assets they are actually in.
class _Economics extends StatelessWidget {
  const _Economics({
    required this.c,
    required this.m,
    required this.q,
    required this.fees,
  });
  final ExchangeController c;
  final ExchangeMarket m;
  final ExTicketQuote q;
  final ExchangeFees? fees;

  @override
  Widget build(BuildContext context) {
    final spending = q.spendAsset;
    final bal = _balance(spending);

    // AVAILABLE, NOT TOTAL — and an unknown balance is an em dash, never a
    // zero. "You have 0 USDT" because a request failed is a claim about
    // someone's money that we have not got evidence for.
    final availText =
        bal?.available ?? (c.accountError == null ? null : kEmDash);

    final short = _short(bal, q);

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      BkKeyValue(
        label: 'Available to spend',
        text: availText == null ? kEmDash : '$availText $spending',
        valueColor: short ? Bk.statusWarn : null,
        hint: c.accountError != null
            ? 'your balance could not be read: ${c.accountError}'
            : (bal == null ? 'the venue reports no $spending balance' : null),
      ),
      BkKeyValue(
        label: 'Order value',
        text: q.notionalText == null
            ? kEmDash
            : '${q.notionalText} ${m.quote}',
      ),
      BkKeyValue(
        label: 'Estimated fee',
        text: q.feeText == null ? kEmDash : '${q.feeText} ${q.feeAsset}',
        hint: fees == null
            ? 'the venue\'s fee schedule has not been read, so this is not an '
                'estimate yet'
            : 'taker ${fees!.takerPct}, taken from the ${q.feeAsset} you '
                    'receive'
                '${fees!.makerBps == fees!.takerBps ? ' — maker is the same '
                    'rate today, so resting on the book costs the same' : ''}',
      ),
      BkKeyValue(
        label: 'You receive',
        text: q.receiveText == null
            ? kEmDash
            : '${q.receiveText} ${q.receiveAsset}',
        hint: 'if it fills in full at this price',
        emphasize: true,
      ),
      if (short) ...[
        BkSpace.gapSm,
        BkNotice(
          tone: BkTone.warn,
          icon: Icons.account_balance_wallet_outlined,
          message: 'That is more ${q.spendAsset} than you have available '
              'here. The venue will refuse it — deposit first, or lower the '
              'order.',
        ),
      ],
    ]);
  }

  ExchangeBalance? _balance(String asset) {
    for (final b in c.balances) {
      if (b.asset.toUpperCase() == asset.toUpperCase()) return b;
    }
    return null;
  }

  /// True only when BOTH figures are known and the order is bigger. An unknown
  /// balance must not render as "you cannot afford this".
  static bool _short(ExchangeBalance? bal, ExTicketQuote q) {
    final spend = q.spendUnits;
    if (bal == null || spend == null) return false;
    try {
      final have =
          exParse(bal.available, symbol: bal.asset, decimals: q.spendDecimals);
      return spend > have;
    } on ExAmountError catch (_) {
      return false;
    }
  }
}

/// The pinned action bar: the venue's answer to the last order, the reason this
/// one cannot be sent, and the one primary button.
///
/// It renders NOTHING at all when the venue has refused the market, is not open
/// for business, or has no session — a disabled button in those states would
/// imply that filling the form is what is missing.
class _PlaceBar extends StatelessWidget {
  const _PlaceBar({
    required this.c,
    required this.m,
    required this.q,
    required this.buying,
    required this.busy,
    required this.error,
    required this.result,
    required this.resultOk,
    required this.priceEmpty,
    required this.amountEmpty,
    required this.onSubmit,
  });

  final ExchangeController c;
  final ExchangeMarket m;
  final ExTicketQuote q;
  final bool buying;
  final bool busy;
  final String? error;
  final String? result;
  final bool resultOk;
  final bool priceEmpty;
  final bool amountEmpty;
  final VoidCallback onSubmit;

  /// Why the button is dead, in words, where the thumb is. Never a repeat of a
  /// sentence already on screen — it points at the one that is.
  String? get _reason {
    if (q.submittable) return null;
    if (priceEmpty || amountEmpty) {
      return 'Enter a limit price and an amount — or tap a level in the book '
          'to use its price.';
    }
    if (q.priceError != null) return 'Check the limit price above.';
    if (q.amountError != null) return 'Check the amount above.';
    if (q.belowMinBase || q.belowMinNotional) {
      return 'This order is under one of the venue\'s two minimums, listed '
          'above.';
    }
    return 'This order cannot be sent yet.';
  }

  @override
  Widget build(BuildContext context) {
    if (!m.open || !c.tradable || !c.signedIn) return const SizedBox.shrink();
    final reason = _reason;
    return BkFooterBar(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (error != null) ...[
            BkNotice(
              message: error!,
              tone: BkTone.bad,
              icon: Icons.error_outline_rounded,
            ),
            BkSpace.gapSm,
          ] else if (result != null) ...[
            BkNotice(
              message: result!,
              tone: resultOk ? BkTone.good : BkTone.warn,
              icon: resultOk
                  ? Icons.check_circle_outline_rounded
                  : Icons.schedule_rounded,
            ),
            BkSpace.gapSm,
          ] else if (reason != null) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: BkSpace.sm),
              child: Text(reason, style: BkType.caption),
            ),
          ],
          // KEPT AS A FilledButton: this is the one control on the tab whose
          // enabled/disabled state is asserted by type in the order-ticket
          // tests, and the app theme already gives it the primary button's
          // exact fill, height, radius and label weight.
          FilledButton(
            onPressed: busy || !q.submittable ? null : onSubmit,
            child: Text(busy
                ? 'Placing…'
                : '${buying ? 'Buy' : 'Sell'} ${m.base}'),
          ),
        ],
      ),
    );
  }
}

/// Your orders ON THIS MARKET — the subset the trade view can act on.
class _OrdersHere extends StatelessWidget {
  const _OrdersHere({required this.c});
  final ExchangeController c;

  @override
  Widget build(BuildContext context) {
    if (!c.signedIn) return const SizedBox.shrink();
    final mine =
        c.orders.where((o) => o.market == c.selected && o.open).toList();
    if (mine.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      BkSectionHeader(
        title: 'Your orders here',
        subtitle: '${mine.length} working on this market',
      ),
      for (final o in mine) ...[
        ExCard(
          padding: const EdgeInsets.fromLTRB(
              BkSpace.md, BkSpace.sm, BkSpace.xs, BkSpace.sm),
          child: Row(children: [
            Expanded(
              child:
                  Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                // The venue's own strings. `o.size` used to read 0 on every
                // order because the client read the wrong key; it reads `total`
                // now, and this prints what the venue sent rather than a
                // reformatted double.
                Text(
                  '${o.side.toUpperCase()} ${figStr(o.sizeText, o.size)} '
                  'at ${figStr(o.priceText, o.price)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: BkType.mono,
                ),
                const SizedBox(height: BkSpace.xxs),
                Text(
                  'filled ${figStr(o.filledText, o.filled)}'
                  '${o.status == null ? '' : '  ·  ${o.status}'}',
                  style: BkType.caption,
                ),
              ]),
            ),
            BkIconButton(
              icon: Icons.close_rounded,
              tooltip: 'Cancel this order',
              destructive: true,
              onPressed: () => _cancel(context, o),
            ),
          ]),
        ),
        BkSpace.gapSm,
      ],
    ]);
  }

  /// CANCELLING IS CONFIRMED. It is irreversible in the only way that matters
  /// on a book: the order loses its place in the queue, and on a thin market
  /// that place is most of what it is worth.
  Future<void> _cancel(BuildContext context, OpenOrder o) async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Cancel this order?',
      message: 'The ${o.side} of ${figStr(o.sizeText, o.size)} at '
          '${figStr(o.priceText, o.price)} comes off the book.',
      consequence: 'Anything it has already filled is a real trade and is not '
          'reversed. Placing it again puts you at the back of the queue.',
      confirmLabel: 'Cancel the order',
      cancelLabel: 'Leave it on the book',
    );
    if (!ok || !context.mounted) return;
    final err = await c.cancelOrder(o.id);
    if (!context.mounted) return;
    if (err == null) {
      bkSnack(context, 'Order cancelled', tone: BkTone.good);
    } else {
      bkSnack(context, 'Could not cancel: $err',
          tone: BkTone.bad, fix: 'The order is still on the book. Try again.');
    }
  }
}
