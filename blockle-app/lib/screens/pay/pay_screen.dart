// pay_screen.dart — Blockle Pay: request a payment (printable/shareable QR),
// pay one (scan / paste / deep-link → review + sign), and prove wallet ownership
// by signing.
//
// Three surfaces, one tab:
//   • REQUEST — pick any supported asset (native or token) + optional amount +
//     label, and render a QR of PayUri.encode(...). The request carries only
//     WHAT is owed, NEVER a price (pay_uri.dart) — safe to print and share.
//   • PAY     — a scanned / pasted / deep-linked Blockle Pay string is decoded
//     (PayUri.decode), its LIVE fiat value resolved SERVER-SIDE via PriceService
//     (BLOCK-denominated assets show NO fiat — the app rule), then routed into
//     the EXISTING Send review (MultiSendScreen) pre-filled, where the payer
//     reviews and SIGNS. Nothing auto-sends.
//   • PROVE   — sign an ownership / age attestation with the wallet's EXISTING
//     ML-DSA signer, and check a proof someone else presents. No new crypto; the
//     verifier binds the key to the address it claims (pay_verify.dart).

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../../multichain/chains/chain_adapter.dart' show AssetRef;
import '../../multichain/pay_fiat.dart';
import '../../multichain/pay_uri.dart';
import '../../multichain/pay_verify.dart';
import '../../multichain/prices.dart' show PriceService;
import '../../state/app_state.dart';
import '../../state/multichain_controller.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import '../accounts_screen.dart' show MultiSendScreen;
import 'pay_inbox.dart';
import 'pay_scan.dart';

enum _Mode { request, pay, prove }

class PayScreen extends StatefulWidget {
  const PayScreen({super.key});

  @override
  State<PayScreen> createState() => _PayScreenState();
}

class _PayScreenState extends State<PayScreen> {
  _Mode _mode = _Mode.request;
  final GlobalKey<_PayViewState> _payKey = GlobalKey<_PayViewState>();

  @override
  void initState() {
    super.initState();
    // A `blockle:pay?…` deep link drops its request here and we jump to Pay.
    PayInbox.instance.pending.addListener(_onInbox);
    if (PayInbox.instance.pending.value != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _onInbox());
    }
  }

  @override
  void dispose() {
    PayInbox.instance.pending.removeListener(_onInbox);
    super.dispose();
  }

  void _onInbox() {
    final raw = PayInbox.instance.pending.value;
    if (raw == null || !mounted) return;
    setState(() => _mode = _Mode.pay);
    // Hand it to the Pay view once it is built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _payKey.currentState?.loadRaw(raw);
      PayInbox.instance.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    return BkScaffold(
      title: 'Blockle Pay',
      subtitle: switch (_mode) {
        _Mode.request => 'Show a QR to be paid — any coin, any amount.',
        _Mode.pay => 'Scan or paste a request to pay it.',
        _Mode.prove => 'Prove this wallet is yours by signing.',
      },
      showBack: false,
      scrollable: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkSegmented<_Mode>(
            value: _mode,
            onChanged: (m) => setState(() => _mode = m),
            segments: const [
              BkSegment(value: _Mode.request, label: 'Request', icon: Icons.qr_code_2_rounded),
              BkSegment(value: _Mode.pay, label: 'Pay', icon: Icons.qr_code_scanner_rounded),
              BkSegment(value: _Mode.prove, label: 'Prove', icon: Icons.verified_user_outlined),
            ],
          ),
          BkSpace.gapXl,
          switch (_mode) {
            _Mode.request => const _RequestView(),
            _Mode.pay => _PayView(key: _payKey),
            _Mode.prove => const _ProveView(),
          },
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// REQUEST
// ---------------------------------------------------------------------------

class _RequestView extends StatefulWidget {
  const _RequestView();

  @override
  State<_RequestView> createState() => _RequestViewState();
}

class _RequestViewState extends State<_RequestView> {
  final _amt = TextEditingController();
  final _label = TextEditingController();

  String _chain = 'block';
  AssetRef? _asset; // null => the chain's native coin
  String? _toAddress; // my own receiving address on [_chain]
  bool _loadingAddr = false;
  String? _addrError;

  @override
  void initState() {
    super.initState();
    _amt.addListener(_onEdit);
    _label.addListener(_onEdit);
    WidgetsBinding.instance.addPostFrameCallback((_) => _resolveAddress());
  }

  @override
  void dispose() {
    _amt.dispose();
    _label.dispose();
    super.dispose();
  }

  void _onEdit() {
    if (mounted) setState(() {});
  }

  MultichainController get _c => context.read<MultichainController>();

  AssetRef get _nativeAsset => _c.registry.get(_chain).native;
  AssetRef get _selectedAsset => _asset ?? _nativeAsset;

  Future<void> _resolveAddress() async {
    setState(() {
      _loadingAddr = true;
      _addrError = null;
      _toAddress = null;
    });
    try {
      final acct = await _c.accounts.accountFor(_chain);
      if (!mounted) return;
      setState(() {
        _toAddress = acct.address;
        _loadingAddr = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingAddr = false;
        _addrError =
            'Could not load your ${_c.chainLabel(_chain)} address. Unlock your '
            'wallet, then try again.';
      });
    }
  }

  List<String> get _chains {
    // Deduped display order (kDisplayChains repeats a couple at the end).
    final seen = <String>{};
    return [
      for (final ch in kDisplayChains)
        if (_c.registry.adapters.containsKey(ch) && seen.add(ch)) ch
    ];
  }

  List<AssetRef> _assetsFor(String chain) =>
      [_c.registry.get(chain).native, ..._c.registry.tokensFor(chain)];

  Future<void> _pickAsset() async {
    final chain = await bkShowSheet<String>(
      context,
      title: 'Which network?',
      subtitle: 'The coin or token you want to be paid in lives on one network.',
      builder: (ctx) => BkTileGroup(children: [
        for (final ch in _chains)
          BkTile(
            title: _c.chainLabel(ch),
            subtitle: _c.chainTicker(ch),
            iconName: 'network',
            onTap: () => Navigator.of(ctx).pop(ch),
          ),
      ]),
    );
    if (chain == null || !mounted) return;

    final assets = _assetsFor(chain);
    AssetRef chosen = assets.first;
    if (assets.length > 1) {
      final picked = await bkShowSheet<String>(
        context,
        title: 'Which asset on ${_c.chainLabel(chain)}?',
        builder: (ctx) => BkTileGroup(children: [
          for (final a in assets)
            BkTile(
              title: a.symbol,
              subtitle: a.kind == 'native'
                  ? 'The network’s own coin'
                  : (a.name ?? 'Token on this network'),
              onTap: () => Navigator.of(ctx).pop(a.address ?? '@native'),
            ),
        ]),
      );
      if (picked == null || !mounted) return;
      chosen = assets.firstWhere((a) => (a.address ?? '@native') == picked,
          orElse: () => assets.first);
    }

    setState(() {
      _chain = chain;
      _asset = chosen.kind == 'native' ? null : chosen;
    });
    await _resolveAddress();
  }

  /// Build the request from the current inputs, or null if not ready / invalid.
  PayRequest? _build() {
    final to = _toAddress;
    if (to == null || to.isEmpty) return null;
    final a = _selectedAsset;
    final amt = _amt.text.trim();
    final label = _label.text.trim();
    try {
      return PayRequest(
        chain: _chain,
        to: to,
        symbol: a.symbol,
        token: a.kind == 'native' ? null : a.address,
        decimals: a.kind == 'native' ? null : a.decimals,
        amount: amt.isEmpty ? null : amt,
        label: label.isEmpty ? null : label,
      );
    } catch (_) {
      return null;
    }
  }

  String? get _encoded {
    final r = _build();
    if (r == null) return null;
    try {
      return PayUri.encode(r);
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final a = _selectedAsset;
    final encoded = _encoded;
    final amtInvalid = _amt.text.trim().isNotEmpty && encoded == null && !_loadingAddr && _addrError == null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkTile(
          title: a.symbol,
          subtitle: '${_c.chainLabel(_chain)} · ${a.kind == 'native' ? 'Native coin' : 'Token'}',
          iconName: 'coin',
          value: 'Change',
          chevron: true,
          onTap: _pickAsset,
        ),
        BkSpace.gapLg,
        BkField(
          label: 'Amount (optional)',
          controller: _amt,
          hintText: '0.0',
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
          errorText: amtInvalid ? 'Enter a plain amount, for example 1.5.' : null,
          helper: amtInvalid
              ? null
              : 'Leave blank for an open request — the payer types the amount.',
          trailing: Padding(
            padding: const EdgeInsets.only(right: BkSpace.md),
            child: Text(a.symbol.toUpperCase(), style: BkType.ticker),
          ),
        ),
        BkSpace.gapLg,
        BkField(
          label: 'Label (optional)',
          controller: _label,
          hintText: 'What is this for?',
          helper: 'Shown to whoever pays you, e.g. “Table 4” or “Invoice 128”.',
          maxLines: 1,
        ),
        BkSpace.gapXl,
        if (_addrError != null)
          BkErrorBanner(
            message: 'Could not load your address',
            fix: _addrError!,
            onDismiss: () => _resolveAddress(),
          )
        else if (_loadingAddr)
          const BkCard(
            tone: BkCardTone.sunken,
            child: Row(children: [
              SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2)),
              BkSpace.hMd,
              Expanded(child: Text('Loading your address…', style: BkType.bodySm)),
            ]),
          )
        else if (encoded != null)
          _RequestQr(
            encoded: encoded,
            chain: _chain,
            chainLabel: _c.chainLabel(_chain),
            symbol: a.symbol,
            toAddress: _toAddress!,
          ),
      ],
    );
  }
}

class _RequestQr extends StatelessWidget {
  const _RequestQr({
    required this.encoded,
    required this.chain,
    required this.chainLabel,
    required this.symbol,
    required this.toAddress,
  });

  final String encoded;
  final String chain;
  final String chainLabel;
  final String symbol;
  final String toAddress;

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final side = (width - (BkSpace.page * 2) - (BkSpace.lg * 2)).clamp(180.0, 300.0);
    final head = toAddress.length > 10 ? toAddress.substring(0, 10) : toAddress;
    final tail = toAddress.length > 16 ? toAddress.substring(toAddress.length - 6) : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Center(
          child: Container(
            padding: const EdgeInsets.all(BkSpace.lg),
            decoration: BoxDecoration(
              // White backing is a scanner requirement, not a palette choice.
              color: Colors.white,
              borderRadius: BkRadius.brXl,
              border: Border.all(color: Bk.borderHair),
            ),
            child: QrImageView(
              data: encoded,
              version: QrVersions.auto,
              size: side,
              backgroundColor: Colors.white,
              semanticsLabel: 'Blockle Pay QR for $symbol on $chainLabel',
            ),
          ),
        ),
        BkSpace.gapLg,
        BkCard(
          tone: BkCardTone.sunken,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Expanded(child: Text('Pays to your $symbol address', style: BkType.labelSm)),
                BkSpace.hSm,
                BkBadge(label: chainLabel, iconName: 'network'),
              ]),
              BkSpace.gapSm,
              SelectableText(toAddress, style: BkType.mono),
              if (tail.isNotEmpty) ...[
                BkSpace.gapMd,
                const BkDivider(),
                BkSpace.gapMd,
                Row(children: [
                  Expanded(child: BkKeyValue(label: 'Starts', text: head, mono: true)),
                  BkSpace.hMd,
                  Expanded(child: BkKeyValue(label: 'Ends', text: tail, mono: true)),
                ]),
              ],
            ],
          ),
        ),
        BkSpace.gapLg,
        Row(children: [
          Expanded(
            child: BkButton.secondary(
              label: 'Copy link',
              icon: Icons.copy_rounded,
              onPressed: () {
                Clipboard.setData(ClipboardData(text: encoded));
                bkSnack(context, 'Payment request copied',
                    tone: BkTone.good,
                    fix: 'Send it to whoever is paying you.');
              },
            ),
          ),
          BkSpace.hMd,
          Expanded(
            child: BkButton.primary(
              label: 'Share',
              icon: Icons.ios_share_rounded,
              onPressed: () =>
                  Share.share(encoded, subject: 'Blockle Pay request'),
            ),
          ),
        ]),
        BkSpace.gapLg,
        const BkNotice(
          tone: BkTone.info,
          icon: Icons.lock_outline_rounded,
          message:
              'This code holds only the asset, amount and your address — never a '
              'price and never a key. Safe to print or share.',
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// PAY
// ---------------------------------------------------------------------------

class _PayView extends StatefulWidget {
  const _PayView({super.key});

  @override
  State<_PayView> createState() => _PayViewState();
}

class _PayViewState extends State<_PayView> {
  final _input = TextEditingController();
  // Reuse the same hardened, server-first price feed the rest of the wallet uses.
  final PriceService _prices = PriceService(serverBase: 'https://blockle.org');

  PayRequest? _req;
  String? _error;
  PayFiatQuote? _quote;
  bool _loadingFiat = false;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  /// Entry point for a deep-linked request (called by the parent tab).
  void loadRaw(String raw) {
    _input.text = raw;
    _decode(raw);
  }

  void _decode(String raw) {
    setState(() {
      _error = null;
      _req = null;
      _quote = null;
    });
    final r = PayUri.tryDecode(raw);
    if (r == null) {
      setState(() => _error =
          'That is not a Blockle Pay request. Paste a blockle:pay… link, or scan a code.');
      return;
    }
    setState(() => _req = r);
    _loadFiat(r);
  }

  Future<void> _loadFiat(PayRequest r) async {
    // THE RULE: a BLOCK-denominated request is never given a fiat figure — skip
    // the network entirely and record the block-denominated quote.
    final blockQuote = payFiatQuote(r, const {});
    if (blockQuote.blockDenominated || !r.hasAmount) {
      setState(() => _quote = blockQuote);
      return;
    }
    setState(() => _loadingFiat = true);
    try {
      final prices = await _prices.fetchUsd([r.asset]);
      if (!mounted) return;
      setState(() {
        _quote = payFiatQuote(r, prices);
        _loadingFiat = false;
      });
    } catch (_) {
      if (!mounted) return;
      // Never fabricate a price — just show the amount with no fiat.
      setState(() {
        _quote = payFiatQuote(r, const {});
        _loadingFiat = false;
      });
    }
  }

  Future<void> _scan() async {
    final raw = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => PayScanScreen(onPaste: () {
          // Falls back to the paste field already on this screen.
        }),
        fullscreenDialog: true,
      ),
    );
    if (raw == null || !mounted) return;
    _input.text = raw;
    _decode(raw);
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData('text/plain');
    final t = data?.text?.trim() ?? '';
    if (t.isEmpty) {
      if (mounted) {
        bkSnack(context, 'Clipboard is empty',
            tone: BkTone.warn, fix: 'Copy a Blockle Pay link first.');
      }
      return;
    }
    _input.text = t;
    _decode(t);
  }

  void _continue(BuildContext context) {
    final r = _req;
    if (r == null) return;
    final c = context.read<MultichainController>();
    if (!c.registry.adapters.containsKey(r.chain)) {
      setState(() => _error =
          'This wallet does not support ${r.chain} payments yet.');
      return;
    }
    // Route into the EXISTING per-chain Send review, pre-filled. The payer
    // reviews the recipient, amount and fee, and SIGNS — nothing auto-sends.
    final initialAsset = r.isToken ? r.asset : null;
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => MultiSendScreen(
        chain: r.chain,
        prefillTo: r.to,
        prefillAmount: r.amount,
        initialAsset: initialAsset,
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<MultichainController>();
    final r = _req;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          Expanded(
            child: BkButton.primary(
              label: 'Scan a code',
              icon: Icons.qr_code_scanner_rounded,
              onPressed: _scan,
            ),
          ),
          BkSpace.hMd,
          Expanded(
            child: BkButton.secondary(
              label: 'Paste',
              icon: Icons.content_paste_rounded,
              onPressed: _paste,
            ),
          ),
        ]),
        BkSpace.gapLg,
        BkField(
          label: 'Or paste a Blockle Pay link',
          controller: _input,
          mono: true,
          hintText: 'blockle:pay?…',
          maxLines: 2,
          onChanged: (v) {
            if (v.trim().isEmpty) {
              setState(() {
                _req = null;
                _error = null;
                _quote = null;
              });
            } else {
              _decode(v);
            }
          },
        ),
        if (_error != null) ...[
          BkSpace.gapLg,
          BkErrorBanner(
            message: "That request can't be read",
            fix: _error!,
            onDismiss: () => setState(() => _error = null),
          ),
        ],
        if (r != null) ...[
          BkSpace.gapXl,
          _PayDetails(
            req: r,
            quote: _quote,
            loadingFiat: _loadingFiat,
            chainLabel: c.chainLabel(r.chain),
          ),
          BkSpace.gapLg,
          BkButton.primary(
            label: r.hasAmount ? 'Review & pay' : 'Enter amount & pay',
            icon: Icons.north_east_rounded,
            onPressed: () => _continue(context),
          ),
          BkSpace.gapMd,
          const BkNotice(
            tone: BkTone.info,
            icon: Icons.shield_outlined,
            message:
                'You will review the recipient, amount and network fee and sign '
                'on the next screen. Nothing is sent until you confirm.',
          ),
        ],
      ],
    );
  }
}

class _PayDetails extends StatelessWidget {
  const _PayDetails({
    required this.req,
    required this.quote,
    required this.loadingFiat,
    required this.chainLabel,
  });

  final PayRequest req;
  final PayFiatQuote? quote;
  final bool loadingFiat;
  final String chainLabel;

  @override
  Widget build(BuildContext context) {
    final amt = double.tryParse(req.amount ?? '') ?? 0;
    final q = quote;
    final showFiat = q != null && q.showsFiat;

    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const Expanded(child: Text('You are paying', style: BkType.labelSm)),
            BkSpace.hSm,
            BkBadge(label: chainLabel, iconName: 'network'),
          ]),
          BkSpace.gapMd,
          if (req.hasAmount)
            BkAmount.value(
              amt,
              symbol: req.symbol,
              chain: req.chain,
              decimals: req.decimals ?? 8,
              size: BkAmountSize.title,
              // BkAmount drops USD for BLOCK-denominated assets structurally;
              // we still only pass it when the quote resolved one.
              usd: showFiat ? q.amountUsd : null,
            )
          else
            Text('Open request — you choose the amount',
                style: BkType.body.copyWith(color: Bk.textSecondary)),
          if (req.hasAmount && !(q?.blockDenominated ?? false)) ...[
            BkSpace.gapXs,
            if (loadingFiat)
              const Text('Fetching live value…', style: BkType.caption)
            else if (!showFiat)
              Text('Live value unavailable right now',
                  style: BkType.caption.copyWith(color: Bk.textTertiary)),
          ],
          BkSpace.gapMd,
          const BkDivider(),
          BkKeyValue(
            label: 'To',
            text: _short(req.to),
            mono: true,
          ),
          if (req.isToken) ...[
            const BkDivider(),
            BkKeyValue(label: 'Token', text: req.symbol, hint: 'On $chainLabel'),
          ],
          if (req.label != null) ...[
            const BkDivider(),
            BkKeyValue(label: 'For', text: req.label!),
          ],
          if (req.memo != null) ...[
            const BkDivider(),
            BkKeyValue(label: 'Memo', text: req.memo!, mono: true),
          ],
        ],
      ),
    );
  }

  static String _short(String s) {
    if (s.length <= 18) return s;
    return '${s.substring(0, 10)}…${s.substring(s.length - 6)}';
  }
}

// ---------------------------------------------------------------------------
// PROVE (verify-by-signing)
// ---------------------------------------------------------------------------

class _ProveView extends StatefulWidget {
  const _ProveView();

  @override
  State<_ProveView> createState() => _ProveViewState();
}

class _ProveViewState extends State<_ProveView> {
  final _checkInput = TextEditingController();

  bool _signing = false;
  String? _signError;
  PaySignedAttestation? _signed;

  PayVerifyResult? _checkResult;
  PayAttestation? _checkedAtt;
  String? _checkError;
  bool _checking = false;

  @override
  void dispose() {
    _checkInput.dispose();
    super.dispose();
  }

  Future<void> _signOwnership() async {
    final app = context.read<AppState>();
    final addr = app.store.address;
    if (addr == null || !app.store.isUnlocked) {
      setState(() => _signError = 'Unlock your wallet first, then try again.');
      return;
    }
    setState(() {
      _signing = true;
      _signError = null;
      _signed = null;
    });
    try {
      final att = PayAttestation.ownership(
        addr,
        issuedAt: DateTime.now().millisecondsSinceEpoch,
      );
      final res = await app.store.signMessage(att.canonicalMessage());
      final signed = PaySignedAttestation.fromSignResult(att, res);
      if (!mounted) return;
      setState(() {
        _signed = signed;
        _signing = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _signing = false;
        _signError = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _check() async {
    final raw = _checkInput.text.trim();
    if (raw.isEmpty) {
      setState(() => _checkError = 'Paste a proof to check.');
      return;
    }
    setState(() {
      _checking = true;
      _checkError = null;
      _checkResult = null;
      _checkedAtt = null;
    });
    PaySignedAttestation signed;
    try {
      signed = PaySignedAttestation.decode(raw);
    } catch (e) {
      setState(() {
        _checking = false;
        _checkError = e.toString().replaceFirst('FormatException: ', '');
      });
      return;
    }
    try {
      final verifier = PayVerifier.fromStore(context.read<AppState>().store);
      final result = await verifier.verify(signed);
      if (!mounted) return;
      setState(() {
        _checkResult = result;
        _checkedAtt = signed.attestation;
        _checking = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _checkError = 'Could not check that proof.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const BkSectionHeader(
          title: 'Prove this wallet is yours',
          subtitle:
              'Signs a short statement with your wallet key. A site or merchant '
              'checks it to confirm you control this address — no funds move.',
        ),
        if (_signError != null) ...[
          BkErrorBanner(
            message: "Couldn't sign",
            fix: _signError!,
            onDismiss: () => setState(() => _signError = null),
          ),
          BkSpace.gapLg,
        ],
        if (_signed == null)
          BkButton.primary(
            label: 'Sign ownership proof',
            icon: Icons.verified_user_outlined,
            loading: _signing,
            onPressed: _signing ? null : _signOwnership,
          )
        else
          _SignedProofCard(signed: _signed!),
        BkSpace.gapXxl,
        const BkDivider(),
        BkSpace.gapXl,
        const BkSectionHeader(
          title: 'Check a proof',
          subtitle: 'Paste a Blockle proof someone gave you to verify it.',
        ),
        BkField(
          label: 'Proof',
          controller: _checkInput,
          mono: true,
          hintText: '{"type":"blockle-attestation",…}',
          maxLines: 4,
        ),
        BkSpace.gapLg,
        BkButton.secondary(
          label: 'Check proof',
          icon: Icons.fact_check_outlined,
          loading: _checking,
          onPressed: _checking ? null : _check,
        ),
        if (_checkError != null) ...[
          BkSpace.gapLg,
          BkErrorBanner(
            message: "That proof can't be read",
            fix: _checkError!,
            onDismiss: () => setState(() => _checkError = null),
          ),
        ],
        if (_checkResult != null) ...[
          BkSpace.gapLg,
          _VerifyResultCard(result: _checkResult!, att: _checkedAtt),
        ],
      ],
    );
  }
}

class _SignedProofCard extends StatelessWidget {
  const _SignedProofCard({required this.signed});

  final PaySignedAttestation signed;

  @override
  Widget build(BuildContext context) {
    final encoded = signed.encode();
    return BkCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkBadge(label: 'Signed', tone: BkTone.good, iconName: 'check'),
          BkSpace.gapMd,
          Text(signed.attestation.statement, style: BkType.body),
          BkSpace.gapMd,
          const BkDivider(),
          BkKeyValue(
            label: 'Address',
            text: signed.attestation.address,
            mono: true,
          ),
          const BkDivider(),
          BkKeyValue(label: 'Scheme', text: signed.scheme),
          BkSpace.gapLg,
          Row(children: [
            Expanded(
              child: BkButton.secondary(
                label: 'Copy',
                icon: Icons.copy_rounded,
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: encoded));
                  bkSnack(context, 'Proof copied',
                      tone: BkTone.good,
                      fix: 'Give it to the site or merchant that asked.');
                },
              ),
            ),
            BkSpace.hMd,
            Expanded(
              child: BkButton.primary(
                label: 'Share',
                icon: Icons.ios_share_rounded,
                onPressed: () =>
                    Share.share(encoded, subject: 'Blockle ownership proof'),
              ),
            ),
          ]),
        ],
      ),
    );
  }
}

class _VerifyResultCard extends StatelessWidget {
  const _VerifyResultCard({required this.result, required this.att});

  final PayVerifyResult result;
  final PayAttestation? att;

  @override
  Widget build(BuildContext context) {
    final ok = result.ok;
    return BkCard(
      tone: ok ? BkCardTone.raised : BkCardTone.sunken,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkBadge(
            label: ok ? 'Valid proof' : 'Not valid',
            tone: ok ? BkTone.good : BkTone.bad,
            iconName: ok ? 'check' : 'warning',
          ),
          BkSpace.gapMd,
          if (att != null) ...[
            Text(att!.statement, style: BkType.body),
            BkSpace.gapMd,
            const BkDivider(),
            BkKeyValue(label: 'Address', text: att!.address, mono: true),
            if (att!.domain != null) ...[
              const BkDivider(),
              BkKeyValue(label: 'For site', text: att!.domain!),
            ],
            const BkDivider(),
          ],
          BkKeyValue(
            label: 'Signature',
            text: result.signatureValid ? 'Valid' : 'Invalid',
          ),
          const BkDivider(),
          BkKeyValue(
            label: 'Key matches address',
            text: result.addressBound ? 'Yes' : 'No',
            hint: !result.addressBound && result.derivedAddress != null
                ? 'Key belongs to ${_short(result.derivedAddress!)}'
                : null,
          ),
          if (!ok && result.reason != null) ...[
            BkSpace.gapMd,
            BkNotice(
              tone: BkTone.warn,
              iconName: 'warning',
              message: result.reason!,
            ),
          ],
          if (att?.purpose == 'age') ...[
            BkSpace.gapMd,
            const BkNotice(
              tone: BkTone.info,
              icon: Icons.info_outline_rounded,
              message:
                  'This is a self-signed statement from the address-holder — it '
                  'proves who signed it, not that the claim is independently true.',
            ),
          ],
        ],
      ),
    );
  }

  static String _short(String s) {
    if (s.length <= 18) return s;
    return '${s.substring(0, 10)}…${s.substring(s.length - 6)}';
  }
}
