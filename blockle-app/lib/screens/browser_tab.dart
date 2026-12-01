import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_inappwebview/flutter_inappwebview.dart' hide AndroidOptions;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';

import '../multichain/chains/evm.dart' show EvmAdapter;
import '../multichain/chains/solana.dart' show SolanaAdapter;
import '../multichain/chains/tron.dart' show TronAdapter;
import '../multichain/chains/ton.dart' show TonAdapter;
import '../multichain/security.dart' as sec;
import '../multichain/walletconnect.dart' show decodePersonalSign;
import '../services/agent_service.dart' show AgentService, SiteScreening;
import '../state/app_state.dart';
import '../state/multichain_controller.dart';
import '../services/open_url.dart';
import '../browser/delivery.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/tokens.dart';
import 'browser/delivery_screen.dart';
import 'wallet/security_sheet.dart';

const _home = 'https://blockle.org';

/// Origin the curated dApp directory + open-counter are served from (#129).
const _dappsBase = 'https://blockle.org';

class BrowserTab extends StatefulWidget {
  const BrowserTab({super.key});
  @override
  State<BrowserTab> createState() => _BrowserTabState();
}

class _BrowserTabState extends State<BrowserTab> {
  InAppWebViewController? _ctrl;
  final _urlBar = TextEditingController(text: _home);
  String _origin = _home;
  String? _title;
  bool _loading = true;
  String? _inpage;
  bool _canBack = false, _canFwd = false;

  /// Shows the one-tap "fill my details" banner, set when the browser was
  /// opened to finish a checkout.
  bool _offerAutofill = false;

  // EVM (EIP-1193) dApp session state for the injected window.ethereum.
  final Set<String> _evmConnected = {};
  String _evmChainId = '0x1'; // default Ethereum mainnet; dApp may switch it

  // Solana (window.solana + Wallet Standard) dApp session state.
  final Set<String> _solConnected = {};
  // Tron (window.tronLink/tronWeb) + TON (TON Connect) dApp session state.
  final Set<String> _tronConnected = {};
  final Set<String> _tonConnected = {};

  // Curated trusted-dApp homepage (#129): a Blockle-vetted directory shown in
  // place of a blank URL page. `_atHome` is an explicit home state (toolbar home
  // button ⇒ true; a tile tap / URL nav ⇒ false) layered over the live webview.
  bool _atHome = true;
  List<_Dapp> _dapps = const [];
  bool _dappsLoading = true;
  final _store = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  static const _kDappsCache = 'bk_dapps_cache';

  @override
  void initState() {
    super.initState();
    _loadProvider();
    _loadDapps();
  }

  Future<void> _loadProvider() async {
    final src = await rootBundle.loadString('assets/provider/inpage.js');
    if (mounted) setState(() => _inpage = src);
  }

  /// Load the curated directory: render the disk cache immediately (offline-ok),
  /// then refresh from GET /account/api/dapps (popularity-ranked server-side) and
  /// re-cache. Both steps are best-effort — a failure just keeps the last list.
  Future<void> _loadDapps() async {
    try {
      final raw = await _store.read(key: _kDappsCache);
      if (raw != null && raw.isNotEmpty) {
        final list = _parseDapps(jsonDecode(raw));
        if (list.isNotEmpty && mounted) setState(() => _dapps = list);
      }
    } catch (_) {}
    try {
      final r = await http.get(Uri.parse('$_dappsBase/account/api/dapps'));
      if (r.statusCode >= 200 && r.statusCode < 300) {
        final decoded = jsonDecode(r.body);
        final list = _parseDapps(decoded);
        if (list.isNotEmpty) {
          await _store.write(key: _kDappsCache, value: r.body);
          if (mounted) setState(() => _dapps = list);
        }
      }
    } catch (_) {}
    if (mounted) setState(() => _dappsLoading = false);
  }

  List<_Dapp> _parseDapps(dynamic decoded) {
    if (decoded is! List) return const [];
    final out = <_Dapp>[];
    for (final e in decoded) {
      if (e is Map) out.add(_Dapp.fromJson(e));
    }
    return out;
  }

  /// Open a curated dApp: leave the home state, navigate, and fire the
  /// pseudonymous open-counter bump (fire-and-forget) so the server can rank by
  /// in-app popularity. No uid/PII is sent — just {id}.
  void _openDapp(_Dapp d) {
    setState(() => _atHome = false);
    _go(d.url);
    _bumpOpen(d.id);
  }

  void _bumpOpen(String id) {
    http
        .post(Uri.parse('$_dappsBase/account/api/dapps/open'),
            headers: const {'content-type': 'application/json'},
            body: jsonEncode({'id': id}))
        .catchError((_) => http.Response('', 599));
  }

  /// Quick-scan (#127): run the READ-ONLY connect screening (rules gate + the
  /// user's local on-device AI as protector) and show the combined result in the
  /// shared security sheet WITHOUT connecting. No approval is acted on.
  Future<void> _quickScan() async {
    if (_atHome) return;
    final agent = context.read<MultichainController>().agent;
    final cfg = await buildSiteScreeningConfig(agent, _origin, _title, forConnect: false);
    if (!mounted) return;
    await showSecuritySheet(context, cfg);
  }

  /// Connect (#127): drive the existing injected-provider connect RPC. It routes
  /// through AppState.handleRpc('blockle_connect') → onApproval → the approval
  /// sheet, whose connect branch now runs the mandatory screening + the
  /// non-bypassable security-sheet confirm BEFORE the site is recorded.
  Future<void> _connect() async {
    if (_atHome) return;
    final res = await context.read<AppState>().handleRpc('blockle_connect', const [], _origin);
    if (!mounted) return;
    final err = res['error'];
    final ok = res['result'] != null && err == null;
    if (ok) {
      bkSnack(context, 'Connected to ${Uri.tryParse(_origin)?.host ?? _origin}',
          tone: BkTone.good);
    } else {
      bkSnack(
        context,
        err is Map
            ? '${err['message'] ?? 'Not connected'}'
            : 'Not connected',
        tone: BkTone.bad,
        fix: 'Nothing was shared. Try the site\'s own Connect button, '
            'or run a security scan first.',
      );
    }
  }

  /// The prominent toolbar Connect button: ask the current dApp to connect
  /// through the injected provider, so the user only approves. Works for EVM
  /// dApps (window.ethereum) and the BLOCK-native provider (window.blockle).
  void _connectEvm() {
    if (_atHome) return;
    _ctrl?.evaluateJavascript(source: '''
      try {
        if (window.solana && window.solana.connect) {
          window.solana.connect().catch(function(){});
        } else if (window.ethereum && window.ethereum.request) {
          window.ethereum.request({method:'eth_requestAccounts'}).catch(function(){});
        } else if (window.blockle && window.blockle.connect) {
          window.blockle.connect().catch(function(){});
        }
      } catch (e) {}
    ''');
  }

  /// personal_sign messages arrive as 0x-hex of UTF-8 text — decode for display
  /// + signing (so the user sees exactly what they authorize).
  String _decodeEvmMessage(String raw) {
    if (raw.startsWith('0x') && raw.length > 2) {
      try {
        final bytes = <int>[];
        for (var i = 2; i + 1 < raw.length; i += 2) {
          bytes.add(int.parse(raw.substring(i, i + 2), radix: 16));
        }
        return utf8.decode(bytes, allowMalformed: true);
      } catch (_) {}
    }
    return raw;
  }

  /// The signature gate. A signature moves no funds BY ITSELF, which is
  /// exactly why people wave it through — so the sheet says that plainly, shows
  /// the full message verbatim, and keeps "Cancel" bottom-most under the thumb.
  Future<bool> _confirmEvmSign(String origin, String message) async {
    final host = Uri.tryParse(origin)?.host ?? origin;
    final res = await bkShowSheet<bool>(
      context,
      title: 'Signature request',
      subtitle: host,
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkNotice(
            tone: BkTone.info,
            icon: Icons.draw_outlined,
            message: 'Signing proves you control this wallet. No funds move '
                'from this signature alone.',
          ),
          BkSpace.gapLg,
          const Text('What you are signing', style: BkType.labelSm),
          BkSpace.gapSm,
          BkCard(
            tone: BkCardTone.sunken,
            padding: const EdgeInsets.all(BkSpace.md),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: SingleChildScrollView(
                child: SelectableText(
                  message.isEmpty ? 'The site sent an empty message.' : message,
                  style: BkType.mono,
                ),
              ),
            ),
          ),
          BkSpace.gapMd,
          const Text(
            'Read it before you sign. A message you do not recognise is the '
            'most common way a site takes an account over.',
            style: BkType.caption,
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        // The safe option sits bottom-most, where the thumb rests.
        builder: (sheetCtx) => Column(
          children: [
            BkButton.primary(
              label: 'Sign this message',
              onPressed: () => Navigator.of(sheetCtx).pop(true),
            ),
            BkSpace.gapSm,
            BkButton.secondary(
              label: 'Cancel',
              onPressed: () => Navigator.of(sheetCtx).pop(false),
            ),
          ],
        ),
      ),
    );
    return res ?? false;
  }

  String _chainIdToName(String hexChainId) {
    final s = hexChainId.startsWith('0x') ? hexChainId.substring(2) : hexChainId;
    final id = int.tryParse(s, radix: 16) ?? 1;
    switch (id) {
      case 1:
        return 'ethereum';
      case 8453:
        return 'base';
      case 42161:
        return 'arbitrum';
      case 10:
        return 'optimism';
      case 137:
        return 'polygon';
      case 56:
        return 'bnb';
      case 43114:
        return 'avalanche';
      default:
        return 'ethereum';
    }
  }

  String _weiToEth(dynamic v) {
    BigInt wei;
    final s = '$v';
    try {
      wei = s.startsWith('0x')
          ? BigInt.parse(s.substring(2), radix: 16)
          : BigInt.parse(s.isEmpty ? '0' : s);
    } catch (_) {
      wei = BigInt.zero;
    }
    if (wei == BigInt.zero) return '0';
    final unit = BigInt.from(10).pow(18);
    final whole = wei ~/ unit;
    final frac = (wei % unit)
        .toString()
        .padLeft(18, '0')
        .substring(0, 6)
        .replaceAll(RegExp(r'0+$'), '');
    return frac.isEmpty ? '$whole' : '$whole.$frac';
  }

  /// Display-only native-asset ticker for an EVM chain name. Used so the
  /// amount row says BNB on BNB Chain instead of labelling everything "ETH" —
  /// on a signing surface the unit has to be the real one.
  static String _nativeSymbol(String chain) => switch (chain) {
        'bnb' => 'BNB',
        'polygon' => 'POL',
        'avalanche' => 'AVAX',
        _ => 'ETH',
      };

  /// Transaction confirm sheet — the non-bypassable gate before a dApp tx signs
  /// and broadcasts. Shows the network, who receives it, how much, and whether
  /// there is contract data, in plain words, so the user sees exactly what they
  /// authorize. Cancel is bottom-most; Confirm never auto-focuses.
  Future<bool> _confirmEvmTx(String origin, String chain, Map tx) async {
    final host = Uri.tryParse(origin)?.host ?? origin;
    final to = '${tx['to'] ?? ''}';
    final value = _weiToEth(tx['value'] ?? '0x0');
    final symbol = _nativeSymbol(chain);
    final data = '${tx['data'] ?? '0x'}';
    final dataBytes = (data.startsWith('0x') ? data.length - 2 : data.length) ~/ 2;
    final network = chain.isEmpty
        ? 'Unknown'
        : chain[0].toUpperCase() + chain.substring(1);

    final res = await bkShowSheet<bool>(
      context,
      title: 'Confirm transaction',
      subtitle: host,
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The one prominent number on the sheet: what leaves the wallet.
          BkCard(
            child: BkAmount(
              amount: value,
              symbol: symbol,
              chain: chain,
              size: BkAmountSize.title,
              label: 'You send',
            ),
          ),
          BkSpace.gapLg,
          const BkSectionHeader(
            title: 'Details',
            padding: EdgeInsets.only(bottom: BkSpace.xs),
          ),
          BkKeyValue(label: 'Network', text: network),
          BkKeyValue(
            label: 'Sends to',
            text: to.isEmpty ? 'Not specified' : to,
            mono: true,
            hint: 'Check this against the address the site showed you.',
          ),
          BkKeyValue(
            label: 'Contract data',
            text: dataBytes == 0 ? 'None' : '$dataBytes bytes',
            hint: dataBytes == 0
                ? 'A plain transfer — no contract is being called.'
                : 'This calls a contract, which can do more than transfer.',
          ),
          BkSpace.gapMd,
          const BkNotice(
            tone: BkTone.warn,
            icon: Icons.warning_amber_rounded,
            message: 'This can move funds or give a contract permission over '
                'them. Once it is broadcast it cannot be reversed — only '
                'confirm if you trust this site.',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => Column(
          children: [
            BkButton.primary(
              label: 'Confirm and send',
              onPressed: () => Navigator.of(sheetCtx).pop(true),
            ),
            BkSpace.gapSm,
            BkButton.secondary(
              label: 'Cancel',
              onPressed: () => Navigator.of(sheetCtx).pop(false),
            ),
          ],
        ),
      ),
    );
    return res ?? false;
  }

  /// Fill the delivery fields of the checkout the user is looking at.
  ///
  /// EXPLICIT, CONFIRMED, AND NEVER SUBMITTED. The user taps the menu item,
  /// is shown exactly which address is about to be typed and onto which
  /// site, and only then is the script run. It fills inputs and stops — the
  /// order is reviewed and placed by the user, in their own browser. The
  /// rules about what it refuses to touch (cards, passwords, seed phrases)
  /// live in browser/delivery.dart with the tests that execute them.
  Future<void> _autofill() async {
    final book = context.read<DeliveryBook>();
    await book.load();
    if (!mounted) return;

    final p = book.profile;
    if (p.isEmpty) {
      final go = await bkShowSheet<bool>(
        context,
        title: 'Nothing saved yet',
        builder: (_) => const BkEmptyState(
          compact: true,
          icon: Icons.badge_outlined,
          headline: 'No delivery details saved',
          body: 'Save your name and address once, on this device, and Blockle '
              'can fill them in at any checkout — never card or password '
              'fields, and never the order itself.',
        ),
        actions: Builder(
          builder: (sheetCtx) => Column(
            children: [
              BkButton.primary(
                label: 'Add my details',
                onPressed: () => Navigator.of(sheetCtx).pop(true),
              ),
              BkSpace.gapSm,
              BkButton.secondary(
                label: 'Not now',
                onPressed: () => Navigator.of(sheetCtx).pop(false),
              ),
            ],
          ),
        ),
      );
      if (go == true && mounted) {
        await Navigator.push(context,
            MaterialPageRoute(builder: (_) => const DeliveryScreen()));
      }
      return;
    }

    // NAME THE SITE. The user must see which third party is about to receive
    // their home address — that is the whole decision being made here.
    final host = Uri.tryParse(_origin)?.host ?? _origin;
    final ok = await bkShowSheet<bool>(
      context,
      title: 'Fill your details on $host?',
      subtitle: 'This names the site that is about to receive your home '
          'address — that is the whole decision here.',
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkCard(
            tone: BkCardTone.sunken,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Will be typed into the page',
                    style: BkType.labelSm),
                BkSpace.gapSm,
                Text(p.fullName, style: BkType.titleSm),
                if (p.summary.isNotEmpty) ...[
                  const SizedBox(height: BkSpace.xxs),
                  Text(p.summary, style: BkType.bodySm),
                ],
                if (p.email.isNotEmpty) ...[
                  const SizedBox(height: BkSpace.xxs),
                  Text(p.email, style: BkType.bodySm),
                ],
              ],
            ),
          ),
          BkSpace.gapMd,
          const BkNotice(
            tone: BkTone.good,
            icon: Icons.verified_user_outlined,
            message: 'Delivery fields only. Never card, password or '
                'recovery-phrase fields — and the order is never submitted '
                'for you.',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => Column(
          children: [
            BkButton.primary(
              label: 'Fill my details',
              onPressed: () => Navigator.of(sheetCtx).pop(true),
            ),
            BkSpace.gapSm,
            BkButton.secondary(
              label: 'Cancel',
              onPressed: () => Navigator.of(sheetCtx).pop(false),
            ),
          ],
        ),
      ),
    );
    if (ok != true || _ctrl == null || !mounted) return;

    final raw = await _ctrl!.evaluateJavascript(source: Autofill.script(p));
    if (!mounted) return;
    // REPORT WHAT ACTUALLY HAPPENED. A checkout this does not understand is
    // common, and a silent no-op reads as a broken feature.
    var n = 0;
    try {
      final r = raw is String ? jsonDecode(raw) : raw;
      n = (r is Map ? r['filled'] : 0) as int? ?? 0;
    } catch (_) {}
    if (n == 0) {
      bkSnack(
        context,
        'No delivery fields found on this page',
        tone: BkTone.warn,
        fix: 'This checkout uses a layout Blockle does not recognise — '
            'type the address in yourself.',
      );
    } else {
      bkSnack(
        context,
        'Filled $n field${n == 1 ? '' : 's'}',
        tone: BkTone.good,
        fix: 'Check them before you place the order.',
      );
    }
  }

  void _emitEvm(String event, dynamic data) {
    _ctrl?.evaluateJavascript(
        source:
            'window.__blockleEmit && window.__blockleEmit(${jsonEncode(event)}, ${jsonEncode(data)})');
  }

  /// Solana (window.solana + Wallet Standard) dApp bridge. connect returns the
  /// base58 address + base64 pubkey so Jupiter/Raydium can show + select
  /// "Blockle"; signMessage / signTransaction / signAndSendTransaction each route
  /// through the wallet's ed25519 key after an explicit approval. signTx verifies
  /// our key is a required signer before inserting the signature (solana.dart).
  Future<Map<String, dynamic>> _handleSolanaRpc(
      String method, List params, String origin) async {
    Map<String, dynamic> err(int code, String msg) => {
          'error': {'code': code, 'message': msg}
        };
    final mc = context.read<MultichainController>();
    final adapter = mc.accounts.registry.adapters['solana'];
    if (adapter is! SolanaAdapter) {
      return err(4901, 'Solana isn\'t available in this wallet build.');
    }
    String b64FromHex(String hex) {
      final h = hex.startsWith('0x') ? hex.substring(2) : hex;
      final bytes = <int>[];
      for (var i = 0; i + 1 < h.length; i += 2) {
        bytes.add(int.parse(h.substring(i, i + 2), radix: 16));
      }
      return base64.encode(bytes);
    }

    switch (method) {
      case 'sol_connect':
        {
          final a = await mc.addressFor('solana');
          if (a == null) {
            return err(4100,
                'Unlock your multi-chain accounts (Accounts tab) to connect a Solana dApp.');
          }
          if (!_solConnected.contains(origin)) {
            final dec = await _approve(ApprovalRequest('connect', origin));
            if (!dec.approved) return err(4001, 'Connection request rejected.');
            _solConnected.add(origin);
          }
          return {
            'result': {'address': a.address, 'publicKey': b64FromHex(a.publicKey)}
          };
        }
      case 'sol_disconnect':
        _solConnected.remove(origin);
        return {'result': null};
      case 'sol_signMessage':
        {
          if (!_solConnected.contains(origin)) return err(4100, 'Connect first.');
          final a = await mc.addressFor('solana');
          if (a == null) return err(4100, 'Unlock your Solana account first.');
          final raw = params.isNotEmpty ? '${params[0]}' : '';
          List<int> msg;
          try {
            msg = base64.decode(raw);
          } catch (_) {
            return err(4200, 'Invalid message payload.');
          }
          final text = utf8.decode(msg, allowMalformed: true);
          final ok = await _confirmEvmSign(origin, text);
          if (!ok) return err(4001, 'Signature request rejected.');
          try {
            final sig = adapter.signMessage(a, Uint8List.fromList(msg));
            return {
              'result': {'signature': base64.encode(sig)}
            };
          } catch (e) {
            return err(4200,
                'Could not sign: ${e.toString().replaceFirst('Exception: ', '')}');
          }
        }
      case 'sol_signTransaction':
      case 'sol_signAndSendTransaction':
        {
          if (!_solConnected.contains(origin)) return err(4100, 'Connect first.');
          final a = await mc.addressFor('solana');
          if (a == null) return err(4100, 'Unlock your Solana account first.');
          final txB64 = params.isNotEmpty ? '${params[0]}' : '';
          if (txB64.isEmpty) return err(4200, 'Missing transaction.');
          final send = method == 'sol_signAndSendTransaction';
          final host = Uri.tryParse(origin)?.host ?? origin;
          final ok = await _confirmEvmSign(origin,
              'Solana transaction from $host.\n\n${send ? 'Sign AND submit' : 'Sign'} this transaction. '
              'It may move SOL or tokens — review in the dApp before approving.');
          if (!ok) return err(4001, 'Transaction rejected.');
          try {
            // signTx verifies OUR key is a required signer before signing (it
            // throws otherwise — a dApp can't get us to sign a tx we don't sign).
            final built = await adapter.signTx(a, txB64);
            if (send) {
              final res = await adapter.broadcast(built);
              return {
                'result': {'signature': res.txid}
              };
            }
            return {
              'result': {'signedTransaction': built.raw}
            };
          } catch (e) {
            return err(4200,
                'Could not sign: ${e.toString().replaceFirst('Exception: ', '')}');
          }
        }
    }
    return err(4200, 'Unsupported Solana method: $method');
  }

  /// Tron (window.tronLink + window.tronWeb) dApp bridge. requestAccounts returns
  /// the base58 address so TronLink-style dApps DETECT + CONNECT "Blockle";
  /// signTransaction signs a dApp-built tx object (appends the 65-byte sig after
  /// re-deriving + asserting its txID), signMessageV2 signs a message. Both via the
  /// wallet's secp256k1 key, after an explicit approval.
  Future<Map<String, dynamic>> _handleTronRpc(
      String method, List params, String origin) async {
    Map<String, dynamic> err(int code, String msg) => {
          'error': {'code': code, 'message': msg}
        };
    final mc = context.read<MultichainController>();
    final adapter = mc.accounts.registry.adapters['tron'];
    if (adapter is! TronAdapter) {
      return err(4901, 'Tron isn\'t available in this wallet build.');
    }
    switch (method) {
      case 'tron_requestAccounts':
        {
          final a = await mc.addressFor('tron');
          if (a == null) {
            return err(4100, 'Unlock your multi-chain accounts (Accounts tab) to connect a Tron dApp.');
          }
          if (!_tronConnected.contains(origin)) {
            final dec = await _approve(ApprovalRequest('connect', origin));
            if (!dec.approved) return err(4001, 'Connection request rejected.');
            _tronConnected.add(origin);
          }
          return {'result': {'address': a.address}};
        }
      case 'tron_disconnect':
        _tronConnected.remove(origin);
        return {'result': null};
      case 'tron_signMessageV2':
        {
          if (!_tronConnected.contains(origin)) return err(4100, 'Connect first.');
          final a = await mc.addressFor('tron');
          if (a == null) return err(4100, 'Unlock your Tron account first.');
          final msg = params.isNotEmpty ? '${params[0]}' : '';
          final ok = await _confirmEvmSign(origin, _decodeEvmMessage(msg));
          if (!ok) return err(4001, 'Signature request rejected.');
          try {
            return {'result': adapter.signMessageV2(a, msg)};
          } catch (e) {
            return err(4200, 'Could not sign: ${e.toString().replaceFirst('Exception: ', '')}');
          }
        }
      case 'tron_signTransaction':
        {
          if (!_tronConnected.contains(origin)) return err(4100, 'Connect first.');
          final a = await mc.addressFor('tron');
          if (a == null) return err(4100, 'Unlock your Tron account first.');
          final tx = (params.isNotEmpty && params[0] is Map)
              ? Map<String, dynamic>.from(params[0] as Map)
              : <String, dynamic>{};
          final host = Uri.tryParse(origin)?.host ?? origin;
          final ok = await _confirmEvmSign(origin,
              'Tron transaction from $host.\n\nSign this transaction — it may move TRX or TRC-20 tokens. Review in the dApp before approving.');
          if (!ok) return err(4001, 'Transaction rejected.');
          try {
            return {'result': adapter.signTransaction(a, tx)};
          } catch (e) {
            return err(4200, 'Could not sign: ${e.toString().replaceFirst('Exception: ', '')}');
          }
        }
    }
    return err(4200, 'Unsupported Tron method: $method');
  }

  /// TON Connect injected-bridge host. connect/restore return the ton_addr
  /// (raw address + public key + walletStateInit) so TON Connect dApps DETECT +
  /// CONNECT "Blockle". sendTransaction (arbitrary BOC messages) is not yet wired —
  /// it returns a clear notice so the user sends from the wallet meanwhile.
  Future<Map<String, dynamic>> _handleTonRpc(
      String method, List params, String origin) async {
    Map<String, dynamic> err(int code, String msg) => {
          'error': {'code': code, 'message': msg}
        };
    final mc = context.read<MultichainController>();
    final adapter = mc.accounts.registry.adapters['ton'];
    if (adapter is! TonAdapter) {
      return err(4901, 'TON isn\'t available in this wallet build.');
    }
    Future<Map<String, dynamic>> addrItem() async {
      final a = await mc.addressFor('ton');
      if (a == null) return {};
      final info = adapter.tonConnectInfo(a);
      return {
        'address': info['rawAddress'],
        'publicKey': info['publicKey'],
        'walletStateInit': info['walletStateInit'],
        'network': '-239', // TON mainnet
      };
    }

    switch (method) {
      case 'ton_connect':
        {
          final a = await mc.addressFor('ton');
          if (a == null) {
            return err(4100, 'Unlock your multi-chain accounts (Accounts tab) to connect a TON dApp.');
          }
          if (!_tonConnected.contains(origin)) {
            final dec = await _approve(ApprovalRequest('connect', origin));
            if (!dec.approved) return err(4001, 'Connection request rejected.');
            _tonConnected.add(origin);
          }
          return {'result': await addrItem()};
        }
      case 'ton_restore':
        if (!_tonConnected.contains(origin)) return err(4100, 'Not connected.');
        return {'result': await addrItem()};
      case 'ton_disconnect':
        _tonConnected.remove(origin);
        return {'result': null};
      case 'ton_sendTransaction':
        {
          if (!_tonConnected.contains(origin)) return err(4100, 'Connect first.');
          final a = await mc.addressFor('ton');
          if (a == null) return err(4100, 'Unlock your TON account first.');
          // TON Connect sends the request JSON-stringified as params[0] (or a Map).
          Map<String, dynamic> req;
          try {
            final raw = params.isNotEmpty ? params[0] : null;
            req = raw is String
                ? (jsonDecode(raw) as Map).cast<String, dynamic>()
                : (raw as Map).cast<String, dynamic>();
          } catch (_) {
            return err(4200, 'Invalid sendTransaction payload.');
          }
          final msgs = (req['messages'] as List?) ?? const [];
          if (msgs.isEmpty) return err(4200, 'No messages to send.');
          // Sum the nanoton value across messages for a human total in the sheet.
          var totalNano = BigInt.zero;
          for (final m in msgs) {
            if (m is Map && m['amount'] != null) {
              totalNano += BigInt.tryParse('${m['amount']}') ?? BigInt.zero;
            }
          }
          final totalTon = (totalNano / BigInt.from(1000000000)).toStringAsFixed(4);
          final host = Uri.tryParse(origin)?.host ?? origin;
          final ok = await _confirmEvmSign(origin,
              'TON transaction from $host.\n\n${msgs.length} message${msgs.length == 1 ? '' : 's'}, '
              'total $totalTon TON (+ network fees). Review in the dApp before approving.');
          if (!ok) return err(4001, 'Transaction rejected.');
          try {
            final built = await adapter.buildTonConnect(a, req);
            await adapter.broadcast(built);
            return {'result': built.raw}; // TON Connect expects the signed BOC
          } catch (e) {
            return err(4200, 'Could not send: ${e.toString().replaceFirst('Exception: ', '')}');
          }
        }
    }
    return err(4200, 'Unsupported TON method: $method');
  }

  /// EVM (EIP-1193) dApp bridge for the injected window.ethereum. Connection +
  /// chain + read-state are handled here; the dApp's handshake is automatic and
  /// the user only approves the single connect prompt. Message/transaction
  /// signing is the next increment (returns a clear notice until then).
  Future<Map<String, dynamic>> _handleEvmRpc(
      String method, List params, String origin) async {
    Map<String, dynamic> err(int code, String msg) => {
          'error': {'code': code, 'message': msg}
        };
    String? evmAddr() {
      try {
        return context.read<MultichainController>().accounts.evmHostedSigner()?.address;
      } catch (_) {
        return null;
      }
    }

    switch (method) {
      case 'eth_chainId':
        return {'result': _evmChainId};
      case 'net_version':
        return {'result': '${int.parse(_evmChainId.substring(2), radix: 16)}'};
      case 'eth_accounts':
        final a = evmAddr();
        return {
          'result': (a != null && _evmConnected.contains(origin)) ? [a] : []
        };
      case 'eth_requestAccounts':
        final a = evmAddr();
        if (a == null) {
          return err(4100,
              'Unlock your multi-chain accounts (Accounts tab) to connect an EVM dApp.');
        }
        if (_evmConnected.contains(origin)) return {'result': [a]};
        final dec = await _approve(ApprovalRequest('connect', origin));
        if (!dec.approved) return err(4001, 'Connection request rejected.');
        _evmConnected.add(origin);
        _emitEvm('accountsChanged', [a]);
        _emitEvm('connect', {'chainId': _evmChainId});
        return {'result': [a]};
      case 'wallet_switchEthereumChain':
        final cid = (params.isNotEmpty && params[0] is Map)
            ? params[0]['chainId']?.toString()
            : null;
        if (cid != null && cid.startsWith('0x')) {
          setState(() => _evmChainId = cid);
          _emitEvm('chainChanged', cid);
        }
        return {'result': null};
      case 'wallet_addEthereumChain':
        return {'result': null};
      case 'personal_sign':
        final signer = context.read<MultichainController>().accounts.evmHostedSigner();
        if (signer == null || !_evmConnected.contains(origin)) {
          return err(4100, 'Connect first.');
        }
        // params: [message, address]. The message is usually 0x-hex of UTF-8.
        final rawMsg = params.isNotEmpty ? '${params[0]}' : '';
        final text = _decodeEvmMessage(rawMsg);
        final ok = await _confirmEvmSign(origin, text);
        if (!ok) return err(4001, 'Signature request rejected.');
        try {
          final sig = await signer.sign(text);
          return {'result': sig};
        } catch (e) {
          return err(4200, 'Could not sign: ${e.toString().replaceFirst('Exception: ', '')}');
        }
      case 'eth_sign':
        return err(4100,
            'Blind signing (eth_sign) is disabled for your safety. A legitimate '
            'dApp uses personal_sign or typed-data instead.');
      case 'eth_signTypedData':
      case 'eth_signTypedData_v3':
      case 'eth_signTypedData_v4':
        {
          final mc = context.read<MultichainController>();
          if (!_evmConnected.contains(origin)) return err(4100, 'Connect first.');
          final raw = params.length > 1 ? params[1] : (params.isNotEmpty ? params[0] : null);
          Map<String, dynamic> td;
          try {
            td = raw is String
                ? (jsonDecode(raw) as Map).cast<String, dynamic>()
                : (raw as Map).cast<String, dynamic>();
          } catch (_) {
            return err(4200, 'Invalid typed-data payload.');
          }
          final dName = (td['domain'] is Map ? td['domain']['name'] : null) ?? 'this dApp';
          final ok = await _confirmEvmSign(origin,
              'EIP-712 typed-data signature for "$dName".\n\nThis is often a token-approval (e.g. Uniswap Permit2) or an order. No funds move from this signature alone — only from a transaction you also confirm.');
          if (!ok) return err(4001, 'Signature request rejected.');
          final sig = mc.accounts.evmSignTypedData(td);
          if (sig == null) return err(4100, 'Unlock your EVM account first.');
          return {'result': sig};
        }
      case 'eth_sendTransaction':
        {
          final mc = context.read<MultichainController>();
          if (!_evmConnected.contains(origin)) return err(4100, 'Connect first.');
          final chain = _chainIdToName(_evmChainId);
          final adapter = mc.accounts.registry.adapters[chain];
          if (adapter is! EvmAdapter) {
            return err(4901, 'This EVM chain isn\'t supported in the wallet yet.');
          }
          final account = await mc.addressFor(chain);
          if (account == null) return err(4100, 'Unlock your EVM account first.');
          final tx = (params.isNotEmpty && params[0] is Map)
              ? Map<String, dynamic>.from(params[0] as Map)
              : <String, dynamic>{};
          if (tx['to'] == null) return err(4200, 'Transaction is missing a recipient.');
          final ok = await _confirmEvmTx(origin, chain, tx);
          if (!ok) return err(4001, 'Transaction rejected.');
          try {
            final built = await adapter.signArbitraryTx(account, {
              'to': tx['to'],
              'data': tx['data'] ?? '0x',
              'value': tx['value'] ?? 0,
              if (tx['gas'] != null) 'gas': tx['gas'],
              if (tx['gasLimit'] != null) 'gasLimit': tx['gasLimit'],
            });
            final res = await adapter.broadcast(built);
            return {'result': res.txid};
          } catch (e) {
            return err(4200,
                'Transaction failed: ${e.toString().replaceFirst('Exception: ', '')}');
          }
        }
      default:
        return err(4200, 'Unsupported method: $method');
    }
  }

  void _wireAppState(AppState app) {
    app.onApproval = _approve;
    app.emitEvent = (origin, event, data) {
      if (origin == _origin && _ctrl != null) {
        _ctrl!.evaluateJavascript(
            source: 'window.__blockleEmit && window.__blockleEmit(${jsonEncode(event)}, ${jsonEncode(data)})');
      }
    };
  }

  Future<ApprovalResult> _approve(ApprovalRequest req) async {
    final app = context.read<AppState>();
    final agent = context.read<MultichainController>().agent;
    // Presented exactly the way `bkShowSheet` does (transparent background,
    // the kit scrim, safe-area aware) — the sheet body itself is a [BkSheet].
    // It cannot go through `bkShowSheet` because its content is stateful AND
    // owns the action row.
    final result = await showModalBottomSheet<ApprovalResult>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      barrierColor: Bk.scrim,
      builder: (_) => _ApprovalSheet(req: req, app: app, agent: agent, title: _title),
    );
    return result ?? ApprovalResult(false);
  }

  void _go([String? raw]) {
    var u = (raw ?? _urlBar.text).trim();
    if (u.isEmpty) return;
    if (!u.startsWith('http://') && !u.startsWith('https://')) {
      u = u.contains('.') && !u.contains(' ') ? 'https://$u' : 'https://blockle.org/explorer/search?q=${Uri.encodeComponent(u)}';
    }
    if (_atHome) setState(() => _atHome = false);
    _ctrl?.loadUrl(urlRequest: URLRequest(url: WebUri(u)));
  }

  /// The browser's overflow actions, as a sheet of full-width rows instead of
  /// a cramped popup menu: every item keeps a 44pt target and gets a line
  /// saying what it does. Nothing moved out of reach — all four actions that
  /// were in the popup are here.
  Future<void> _moreActions() async {
    final onPage = !_atHome;
    await bkShowSheet<void>(
      context,
      title: 'Browser actions',
      subtitle: onPage
          ? Uri.tryParse(_origin)?.host ?? _origin
          : 'You are on the trusted-dApp directory.',
      builder: (sheetCtx) => BkTileGroup(
        children: [
          BkTile(
            icon: Icons.verified_user_outlined,
            title: 'Trusted dApps',
            subtitle: 'Back to the Blockle-vetted directory',
            onTap: () {
              Navigator.of(sheetCtx).pop();
              setState(() => _atHome = true);
            },
          ),
          if (onPage)
            BkTile(
              icon: Icons.security_outlined,
              title: 'Security scan',
              subtitle: 'Check this site without connecting anything',
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _quickScan();
              },
            ),
          if (onPage)
            BkTile(
              icon: Icons.link_rounded,
              title: 'Connect this dApp',
              subtitle: 'Share your address after a security check',
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _connect();
              },
            ),
          // Checkout autofill. Behind an explicit tap, never a page hook —
          // see browser/delivery.dart.
          if (onPage)
            BkTile(
              icon: Icons.badge_outlined,
              title: 'Fill delivery details',
              subtitle: 'Types your saved address into this checkout',
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _autofill();
              },
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // The in-app dApp browser (InAppWebView) isn't supported on Flutter web;
    // offer a new-tab link instead.
    if (kIsWeb) return const _WebBrowserPlaceholder();

    final app = context.watch<AppState>();
    _wireAppState(app);
    // deep-link request from elsewhere (e.g. Buy/Sell button)
    if (app.pendingBrowserUrl != null && _ctrl != null) {
      final target = app.pendingBrowserUrl!;
      app.consumedBrowserUrl();
      WidgetsBinding.instance.addPostFrameCallback((_) => _go(target));
    }

    if (_inpage == null) {
      // The webview cannot exist until the injected provider is loaded; show
      // the SHAPE of the browser rather than a bare spinner.
      return const SafeArea(
        child: Padding(
          padding: EdgeInsets.all(BkSpace.page),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              BkSkeleton(height: 40, radius: BkRadius.full),
              BkSpace.gapXl,
              Expanded(child: _DappHomeSkeleton()),
            ],
          ),
        ),
      );
    }

    return SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
                BkSpace.xs, BkSpace.xs, BkSpace.xs, BkSpace.xs),
            child: Row(
              children: [
                BkIconButton(
                  icon: Icons.arrow_back_ios_new_rounded,
                  tooltip: 'Back',
                  onPressed: _canBack ? () => _ctrl?.goBack() : null,
                ),
                BkIconButton(
                  icon: Icons.arrow_forward_ios_rounded,
                  tooltip: 'Forward',
                  onPressed: _canFwd ? () => _ctrl?.goForward() : null,
                ),
                Expanded(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Bk.bgRaised2,
                      borderRadius: BkRadius.brFull,
                      border: Border.all(color: Bk.borderStrong),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: BkSpace.md, vertical: BkSpace.xs),
                      child: Row(
                        children: [
                          // Padlock or not, stated rather than implied: a
                          // person has to be able to see which site they are on.
                          Icon(
                            _origin.startsWith('https://')
                                ? Icons.lock_outline_rounded
                                : Icons.lock_open_rounded,
                            size: 14,
                            color: _origin.startsWith('https://')
                                ? Bk.statusGood
                                : Bk.statusWarn,
                          ),
                          BkSpace.hSm,
                          Expanded(
                            child: TextField(
                              controller: _urlBar,
                              textInputAction: TextInputAction.go,
                              onSubmitted: _go,
                              onTapOutside: (_) => FocusManager
                                  .instance.primaryFocus
                                  ?.unfocus(),
                              style: BkType.bodySm
                                  .copyWith(color: Bk.textPrimary),
                              cursorColor: Bk.brand,
                              decoration: InputDecoration(
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                                filled: false,
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                    vertical: BkSpace.sm),
                                hintText: 'Search or enter a site',
                                hintStyle: BkType.bodySm
                                    .copyWith(color: Bk.textTertiary),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                BkIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: 'Reload this page',
                  onPressed: () => _ctrl?.reload(),
                ),
                // The one prominent action while on a dApp page: taps the
                // site's own connect through the injected provider, so the
                // user only has to approve once.
                if (!_atHome)
                  BkButton.primary(
                    label: 'Connect',
                    icon: Icons.link_rounded,
                    size: BkButtonSize.compact,
                    expand: false,
                    onPressed: _connectEvm,
                  ),
                BkIconButton(
                  icon: Icons.more_horiz_rounded,
                  tooltip: 'More browser actions',
                  color: Bk.textSecondary,
                  onPressed: _moreActions,
                ),
              ],
            ),
          ),
          if (_loading && !_atHome)
            const LinearProgressIndicator(
                minHeight: 2,
                color: Bk.brand,
                backgroundColor: Bk.bgRaised2),
          if (_offerAutofill && !_atHome)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  BkSpace.page, 0, BkSpace.page, BkSpace.sm),
              child: BkNotice(
                tone: BkTone.brand,
                icon: Icons.badge_outlined,
                message: 'Fill your saved delivery details on this page?',
                actionLabel: 'Fill them in',
                onAction: () {
                  setState(() => _offerAutofill = false);
                  _autofill();
                },
                onDismiss: () => setState(() => _offerAutofill = false),
              ),
            ),
          Expanded(
            child: Stack(children: [
            InAppWebView(
              initialUrlRequest: URLRequest(url: WebUri(_home)),
              initialUserScripts: UnmodifiableListView([
                UserScript(
                    source: _inpage!,
                    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
                    forMainFrameOnly: true),
              ]),
              initialSettings: InAppWebViewSettings(
                javaScriptEnabled: true,
                transparentBackground: true,
              ),
              onWebViewCreated: (c) {
                _ctrl = c;
                c.addJavaScriptHandler(
                  handlerName: 'blockleRpc',
                  callback: (args) async {
                    final arg = (args.isNotEmpty && args[0] is Map)
                        ? Map<String, dynamic>.from(args[0] as Map)
                        : <String, dynamic>{};
                    final method = (arg['method'] ?? '').toString();
                    final params = (arg['params'] as List?) ?? [];
                    // EVM / EIP-1193 methods (Uniswap et al.) are handled by the
                    // EVM bridge; everything else is the BLOCK-native provider.
                    if (method.startsWith('eth_') ||
                        method.startsWith('wallet_') ||
                        method == 'personal_sign' ||
                        method == 'net_version') {
                      return await _handleEvmRpc(method, params, _origin);
                    }
                    if (method.startsWith('sol_')) {
                      return await _handleSolanaRpc(method, params, _origin);
                    }
                    if (method.startsWith('tron_')) {
                      return await _handleTronRpc(method, params, _origin);
                    }
                    if (method.startsWith('ton_')) {
                      return await _handleTonRpc(method, params, _origin);
                    }
                    return await context.read<AppState>().handleRpc(method, params, _origin);
                  },
                );
              },
              onLoadStart: (c, url) => setState(() => _loading = true),
              onLoadStop: (c, url) async {
                _canBack = await c.canGoBack();
                _canFwd = await c.canGoForward();
                if (url != null) {
                  _urlBar.text = url.toString();
                  _origin = '${url.scheme}://${url.host}${url.hasPort ? ':${url.port}' : ''}';
                }
                try {
                  _title = await c.getTitle();
                } catch (_) {}
                if (mounted) setState(() => _loading = false);
                // Arrived here from a checkout flow: raise the offer rather
                // than making them find it in a menu mid-payment. Still an
                // offer — _autofill names the site and asks.
                if (mounted && context.read<AppState>().pendingCheckoutAutofill) {
                  context.read<AppState>().consumedCheckoutAutofill();
                  setState(() => _offerAutofill = true);
                }
              },
              onReceivedError: (c, req, err) {
                if (mounted) setState(() => _loading = false);
              },
            ),
            if (_atHome)
              Positioned.fill(
                child: _DappHome(
                  dapps: _dapps,
                  loading: _dappsLoading,
                  onOpen: _openDapp,
                  onRefresh: () {
                    setState(() => _dappsLoading = true);
                    _loadDapps();
                  },
                ),
              ),
          ]),
          ),
        ],
      ),
    );
  }
}

class _WebBrowserPlaceholder extends StatelessWidget {
  const _WebBrowserPlaceholder();
  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        child: BkEmptyState(
          icon: Icons.public_off_rounded,
          headline: 'The dApp browser runs in the app',
          body: 'Flutter web cannot host the in-app webview. Open blockle.org '
              'in a new tab instead — the wallet, swap and queue tabs all work '
              'here.',
          actionLabel: 'Open blockle.org',
          onAction: () => openExternal('https://blockle.org'),
        ),
      ),
    );
  }
}

class _ApprovalSheet extends StatefulWidget {
  const _ApprovalSheet({required this.req, required this.app, required this.agent, this.title});
  final ApprovalRequest req;
  final AppState app;
  final AgentService agent;
  final String? title;
  @override
  State<_ApprovalSheet> createState() => _ApprovalSheetState();
}

class _ApprovalSheetState extends State<_ApprovalSheet> {
  final _pw = TextEditingController();
  bool _busy = false;
  String? _error;

  Future<void> _approve() async {
    final app = widget.app;
    final req = widget.req;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // unlock if needed for signing/deploying
      if ((req.type == 'sign' || req.type == 'deploy') && !app.store.isUnlocked) {
        if (_pw.text.isEmpty) {
          setState(() {
            _busy = false;
            _error = 'Enter your password to approve.';
          });
          return;
        }
        await app.store.unlock(_pw.text);
      }
      // SECURITY GATE (#127): a dApp CONNECT is screened BEFORE the site is
      // recorded. The screening = the rules scam/denylist + host heuristics PLUS
      // the user's LOCAL on-device AI acting as a protector (never the hosted
      // gateway). The combined verdict is shown in the SHARED security confirm
      // sheet; any red flag is a DANGER that forces the explicit "I understand
      // the risk" confirm. A reject aborts WITHOUT connecting — this is the
      // non-bypassable gate, mirroring the sign/deploy pattern below.
      if (req.type == 'connect') {
        final cfg = await buildSiteScreeningConfig(
            widget.agent, req.origin, widget.title, forConnect: true);
        if (!mounted) return;
        final ok = await showSecuritySheet(context, cfg);
        if (!ok) {
          if (mounted) Navigator.pop(context, ApprovalResult(false));
          return;
        }
      }
      dynamic payload;
      if (req.type == 'sign') {
        // SECURITY GATE (docs/WALLET-SECURITY.md §4): a dApp signMessage must be
        // decoded (decodePersonalSign — detects EIP-712 / raw-tx blobs smuggled
        // as "text") and cleared through the SHARED security confirm sheet BEFORE
        // the existing signer signs. A reject aborts WITHOUT signing. The
        // security module stays read-only; app.store.signMessage still signs,
        // only after this returns true.
        final decoded = decodePersonalSign(req.message ?? '');
        if (!mounted) return;
        final ok = await showSecuritySheet(
          context,
          SecuritySheetConfig.fromDecoded(
            decoded,
            title: 'Signature request',
            dappName: req.origin,
            dappUrl: req.origin,
            dappIcon: 'network',
          ),
        );
        if (!ok) {
          if (mounted) Navigator.pop(context, ApprovalResult(false));
          return;
        }
        payload = await app.store.signMessage(req.message ?? '');
      } else if (req.type == 'deploy') {
        // SECURITY GATE: a contract deploy is a value-moving on-chain action, so
        // it runs security.inspectTransaction + the SHARED confirm sheet BEFORE
        // anything is built or broadcast (a DANGER — e.g. a denylisted entity —
        // forces the explicit confirm; a reject aborts without broadcasting). A
        // clean deploy simply shows the uniform preview with no warnings.
        final bytes = (req.code ?? '').length ~/ 2;
        final insp = await sec.inspectTransaction(
          sec.buildInspectTx('block', const {
            'to': null,
            'amount': '0',
            'asset': {'chain': 'block', 'kind': 'native', 'symbol': 'BLOCK', 'decimals': 8},
          }),
          sec.SecCtx(chain: 'block', config: sec.defaultSecurityConfig()),
        );
        if (!mounted) return;
        final ok = await showSecuritySheet(
          context,
          SecuritySheetConfig.fromInspection(
            insp,
            title: 'Deploy contract',
            dappName: req.origin,
            dappUrl: req.origin,
            dappIcon: 'network',
            previewHeader: 'Deploy contract · $bytes bytes · gas ${req.gas ?? '200000'}',
          ),
        );
        if (!ok) {
          if (mounted) Navigator.pop(context, ApprovalResult(false));
          return;
        }
        final addr = app.store.address!;
        final u = await app.chain.utxos(addr);
        final utxos = (u?['utxos'] as List?) ?? [];
        final gasLimit = req.gas ?? '200000';
        final built = await app.store.buildDeploy(jsonEncode(utxos), req.code ?? '', gasLimit, '1');
        final raw = built['raw'] as String?;
        if (raw == null) throw Exception('could not build deployment');
        await app.chain.submit(raw);
        await app.addPending(built['txid']?.toString(), 'Deploy');
        payload = {'txid': built['txid'], 'contractId': built['contractId']};
      }
      if (mounted) Navigator.pop(context, ApprovalResult(true, payload));
    } catch (e) {
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  /// What each request type actually permits, in plain words. A person has to
  /// be able to read this faster than they can tap Approve.
  List<({IconData icon, String title, String body})> _permissions(String type) =>
      switch (type) {
        'connect' => const [
            (
              icon: Icons.visibility_outlined,
              title: 'See your BLOCK address',
              body: 'Your public address and its on-chain history.',
            ),
            (
              icon: Icons.draw_outlined,
              title: 'Ask you to sign things',
              body: 'It can REQUEST signatures and transactions. Each one '
                  'still needs your approval here.',
            ),
            (
              icon: Icons.block_outlined,
              title: 'It cannot move funds on its own',
              body: 'No permission granted here spends anything.',
            ),
          ],
        'sign' => const [
            (
              icon: Icons.draw_outlined,
              title: 'Sign this exact message',
              body: 'Once. It is not a standing permission.',
            ),
            (
              icon: Icons.block_outlined,
              title: 'No funds move',
              body: 'A signature alone cannot transfer anything.',
            ),
          ],
        'deploy' => const [
            (
              icon: Icons.rocket_launch_outlined,
              title: 'Publish a contract from your wallet',
              body: 'The code below is written to the Blockle chain under your '
                  'address.',
            ),
            (
              icon: Icons.local_gas_station_outlined,
              title: 'Spend a network fee',
              body: 'Paid in BLOCK, and not refundable once broadcast.',
            ),
          ],
        _ => const [],
      };

  @override
  Widget build(BuildContext context) {
    final req = widget.req;
    final locked =
        (req.type == 'sign' || req.type == 'deploy') && !widget.app.store.isUnlocked;
    final title = switch (req.type) {
      'connect' => 'Connect to this site',
      'sign' => 'Signature request',
      'deploy' => 'Deploy a contract',
      _ => 'Request',
    };
    final host = Uri.tryParse(req.origin)?.host ?? req.origin;
    final perms = _permissions(req.type);

    return BkSheet(
      title: title,
      subtitle: host,
      // Deliberate order: Approve on top, the SAFE option bottom-most where
      // the thumb rests. Nothing here is pre-selected.
      actions: Column(
        children: [
          BkButton.primary(
            label: switch (req.type) {
              'connect' => 'Approve connection',
              'sign' => 'Sign this message',
              'deploy' => 'Deploy the contract',
              _ => 'Approve',
            },
            loading: _busy,
            onPressed: _busy ? null : _approve,
          ),
          BkSpace.gapSm,
          BkButton.secondary(
            label: 'Reject',
            onPressed:
                _busy ? null : () => Navigator.pop(context, ApprovalResult(false)),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkCard(
            tone: BkCardTone.sunken,
            padding: const EdgeInsets.all(BkSpace.md),
            child: Row(
              children: [
                Icon(
                  req.origin.startsWith('https://')
                      ? Icons.lock_outline_rounded
                      : Icons.lock_open_rounded,
                  size: 16,
                  color: req.origin.startsWith('https://')
                      ? Bk.statusGood
                      : Bk.statusWarn,
                ),
                BkSpace.hSm,
                Expanded(
                    child: SelectableText(req.origin, style: BkType.mono)),
              ],
            ),
          ),
          if (perms.isNotEmpty) ...[
            const BkSectionHeader(
              title: 'What you are allowing',
              padding: EdgeInsets.only(top: BkSpace.lg, bottom: BkSpace.sm),
            ),
            BkCard(
              tone: BkCardTone.nested,
              padding: const EdgeInsets.symmetric(vertical: BkSpace.xs),
              child: Column(
                children: [
                  for (final p in perms) ...[
                    if (p != perms.first) const BkDivider(indent: BkSpace.lg),
                    Padding(
                      padding: const EdgeInsets.all(BkSpace.md),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(top: BkSpace.xxs),
                            child: Icon(p.icon,
                                size: 18, color: Bk.textSecondary),
                          ),
                          BkSpace.hMd,
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(p.title, style: BkType.titleSm),
                                const SizedBox(height: BkSpace.xxs),
                                Text(p.body, style: BkType.bodySm),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          if (req.type == 'sign') ...[
            const BkSectionHeader(
              title: 'The message',
              padding: EdgeInsets.only(top: BkSpace.lg, bottom: BkSpace.sm),
            ),
            BkCard(
              tone: BkCardTone.sunken,
              padding: const EdgeInsets.all(BkSpace.md),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 200),
                child: SingleChildScrollView(
                  child: SelectableText(
                    (req.message ?? '').isEmpty
                        ? 'The site sent an empty message.'
                        : req.message!,
                    style: BkType.mono,
                  ),
                ),
              ),
            ),
          ],
          if (req.type == 'deploy') ...[
            const BkSectionHeader(
              title: 'The contract',
              padding: EdgeInsets.only(top: BkSpace.lg, bottom: BkSpace.sm),
            ),
            BkCard(
              child: Column(
                children: [
                  BkKeyValue(
                    label: 'Contract size',
                    text: '${(req.code ?? '').length ~/ 2} bytes',
                  ),
                  BkKeyValue(
                    label: 'Fee budget',
                    text: req.gas ?? '200000',
                    hint: 'The most gas this deployment may use.',
                  ),
                ],
              ),
            ),
          ],
          if (locked) ...[
            const BkSectionHeader(
              title: 'Unlock to continue',
              padding: EdgeInsets.only(top: BkSpace.lg, bottom: BkSpace.sm),
            ),
            BkField(
              label: 'Wallet password',
              controller: _pw,
              obscureText: true,
              helper: 'Needed to sign. Your keys never leave this device.',
              textInputAction: TextInputAction.done,
            ),
          ],
          if (_error != null) ...[
            BkSpace.gapLg,
            BkErrorBanner(
              message: 'That request could not be approved',
              fix: _error,
              onDismiss: () => setState(() => _error = null),
            ),
          ],
          BkSpace.gapSm,
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Secure connect screening (#127): rules gate + local-AI protector → one sheet.
// ---------------------------------------------------------------------------

/// Build the combined connect/scan screening into a plain [SecuritySheetConfig]
/// — the RULES verdict (scam/drainer denylist + lightweight host heuristics) PLUS
/// the LOCAL on-device AI's assessment (via [AgentService.screenSite]; the hosted
/// gateway is never used). Any red flag (denylist hit, punycode lookalike, or an
/// AI-raised flag) is a DANGER severity, which makes [showSecuritySheet] swap in
/// the explicit "I understand the risk" button — the non-bypassable confirm.
Future<SecuritySheetConfig> buildSiteScreeningConfig(
  AgentService agent,
  String origin,
  String? title, {
  required bool forConnect,
}) async {
  const perms = <String>['your wallet address', 'request signatures & transactions'];
  final SiteScreening screening =
      await agent.screenSite(origin: origin, title: title, permissions: perms);
  return composeScreeningConfig(
    origin: origin,
    rules: rulesScreenSite(origin),
    screening: screening,
    forConnect: forConnect,
  );
}

/// Pure composition of the security-sheet config from the already-computed RULES
/// warnings + the (possibly not-run) local-AI [screening]. Separated so it is
/// deterministically unit-testable without a live [AgentService]/vault.
SecuritySheetConfig composeScreeningConfig({
  required String origin,
  required List<SheetWarning> rules,
  required SiteScreening screening,
  required bool forConnect,
}) {
  final warnings = <SheetWarning>[...rules];
  final rows = <MapEntry<String, String>>[];

  if (screening.ran) {
    for (final f in screening.redFlags) {
      warnings.add(SheetWarning('danger', f));
    }
    rows.add(MapEntry('On-device AI',
        screening.assessment.isEmpty ? 'reviewed (no issues stated)' : screening.assessment));
    if (screening.risk == 'medium') {
      warnings.add(const SheetWarning(
          'warn', 'The on-device AI rated this site MEDIUM risk — review before connecting.'));
    } else if (!warnings.any((w) => w.severity == 'danger' || w.severity == 'warn') &&
        (screening.risk == 'low' || screening.risk.isEmpty)) {
      warnings.add(const SheetWarning(
          'info', 'On-device AI screening found no obvious red flags. Always verify the site yourself.'));
    }
  } else {
    rows.add(const MapEntry('On-device AI', 'not run (rules-only)'));
    if (screening.note != null) {
      warnings.add(SheetWarning('info', screening.note!));
    }
  }

  final danger = warnings.any((w) => w.severity == 'danger');
  final host = Uri.tryParse(origin)?.host ?? origin;
  return SecuritySheetConfig(
    title: forConnect ? 'Connect to this dApp' : 'Security scan',
    dappName: host,
    dappUrl: origin,
    dappIcon: 'network',
    previewHeader: forConnect
        ? 'Connecting shares your wallet address and lets this site request signatures.'
        : 'Read-only security scan of this site — nothing is connected.',
    rows: rows,
    warnings: warnings,
    checksLine: checksLineFor(screening.ran ? 2 : 1, const []),
    approveLabel: forConnect
        ? (danger ? 'I understand the risk — connect' : 'Connect')
        : 'Done',
  );
}

/// Rules-based (non-AI) screening of a SITE origin (#127). Reuses the wallet's
/// scam/drainer denylist ([sec.defaultSecurityConfig]) and the lightweight host
/// heuristics the RAG dApp-security chunks describe (punycode/lookalike domain,
/// non-TLS, raw-IP host). Pure + synchronous; the AI assessment augments this,
/// never replaces it.
List<SheetWarning> rulesScreenSite(String origin) {
  final out = <SheetWarning>[];
  final uri = Uri.tryParse(origin);
  final host = (uri?.host ?? '').toLowerCase();
  final cfg = sec.mergeConfig(sec.defaultSecurityConfig());
  if (host.isNotEmpty &&
      (cfg.denylist.contains(host) || cfg.denylist.contains(origin.toLowerCase()))) {
    out.add(const SheetWarning(
        'danger', 'This site is on the wallet scam/drainer denylist. Do not connect.'));
  }
  if (uri != null) {
    if (uri.scheme == 'http') {
      out.add(const SheetWarning('warn',
          'This site is not served over HTTPS — traffic is not encrypted. Legitimate dApps use HTTPS.'));
    }
    if (_isIpLiteral(host)) {
      out.add(const SheetWarning('warn',
          'The site is a raw IP address, not a domain name — unusual for a legitimate dApp.'));
    }
    if (host.contains('xn--')) {
      out.add(const SheetWarning('danger',
          'Punycode (internationalized) domain — this can be a lookalike of a well-known site. Verify carefully.'));
    } else if (_looksLikeLookalike(host)) {
      out.add(const SheetWarning('warn',
          'This domain resembles a well-known brand. Confirm you are on the official site before connecting.'));
    }
  }
  return out;
}

bool _isIpLiteral(String host) =>
    RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host) || host.contains(':');

const List<String> _knownBrands = [
  'uniswap', 'pancakeswap', 'raydium', 'jupiter', 'aave', 'curve', 'lido',
  'orca', 'stonfi', 'sunswap', 'metamask', 'opensea', 'phantom', 'blockle',
];

/// A domain is a lookalike when a known brand appears as a substring of the
/// registrable label but the label is not exactly that brand (e.g.
/// "myuniswap-airdrop", "uniswaps"). The exact brand label is explicitly safe.
bool _looksLikeLookalike(String host) {
  if (host.isEmpty) return false;
  final labels = host.split('.');
  final core = labels.length >= 2 ? labels[labels.length - 2] : host;
  for (final b in _knownBrands) {
    if (core == b) return false;
    if (core.contains(b)) return true;
  }
  return false;
}

// ---------------------------------------------------------------------------
// Curated trusted-dApp homepage (#129)
// ---------------------------------------------------------------------------

/// One entry in the Blockle-curated directory (GET /account/api/dapps).
class _Dapp {
  final String id, name, url, icon;
  final List<String> chains;
  final int popularity;
  const _Dapp(this.id, this.name, this.url, this.icon, this.chains, this.popularity);
  factory _Dapp.fromJson(Map j) => _Dapp(
        '${j['id']}',
        '${j['name']}',
        '${j['url']}',
        '${j['icon'] ?? ''}',
        [for (final c in (j['chains'] as List? ?? const [])) '$c'],
        (j['popularity'] as num?)?.toInt() ?? 0,
      );
}

/// The in-app browser homepage: a Blockle-curated, popularity-ranked directory of
/// TRUSTED dApps (server-maintained, fetched + cached). Tapping a tile navigates
/// AND bumps the pseudonymous open-counter. A safe default pairing with the
/// mandatory connect-time security screening (#127).
class _DappHome extends StatelessWidget {
  const _DappHome({
    required this.dapps,
    required this.loading,
    required this.onOpen,
    required this.onRefresh,
  });
  final List<_Dapp> dapps;
  final bool loading;
  final void Function(_Dapp) onOpen;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Bk.bgBase,
      child: BkPullToRefresh(
        onRefresh: () async => onRefresh(),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
              BkSpace.page, BkSpace.lg, BkSpace.page, BkSpace.xxl),
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Trusted dApps', style: BkType.title),
                      SizedBox(height: BkSpace.xs),
                      Text(
                        'A Blockle-vetted list, ranked by how often people here '
                        'open them. Every connection is security-screened '
                        'before it is allowed.',
                        style: BkType.bodySm,
                      ),
                    ],
                  ),
                ),
                BkIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: 'Refresh the directory',
                  color: Bk.textSecondary,
                  onPressed: onRefresh,
                ),
              ],
            ),
            BkSpace.gapLg,
            if (dapps.isEmpty && loading)
              const _DappHomeSkeleton()
            else if (dapps.isEmpty)
              BkErrorBanner(
                message: "Couldn't load the trusted-dApp directory",
                fix: 'Check your connection and try again — or type a site '
                    'address into the bar above.',
                onRetry: () async => onRefresh(),
              )
            else
              BkTileGroup(
                children: [
                  for (final d in dapps)
                    BkTile(
                      title: d.name,
                      subtitle: _subtitle(d),
                      leading: _DappMark(name: d.name),
                      chevron: true,
                      onTap: () => onOpen(d),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  /// Host first (so the user can see WHERE a tile goes before tapping it),
  /// then the chains it supports.
  static String _subtitle(_Dapp d) {
    final host = Uri.tryParse(d.url)?.host ?? d.url;
    final chains =
        d.chains.map(_DappMark.chainLabel).where((c) => c.isNotEmpty).toList();
    return chains.isEmpty ? host : '$host  ·  ${chains.join(' · ')}';
  }
}

/// The loading shape of the directory — rows, not a spinner.
class _DappHomeSkeleton extends StatelessWidget {
  const _DappHomeSkeleton();

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: BoxDecoration(
          color: Bk.bgRaised,
          borderRadius: BkRadius.brLg,
          border: Border.all(color: Bk.borderHair),
        ),
        child: BkSkeleton.tiles(count: 5),
      );
}

/// The leading mark for a directory row: the dApp's own initial, in the kit's
/// standard icon container. The directory feed carries an emoji in `icon`,
/// which this app never renders as iconography — a monogram is legible at
/// 38pt, matches every other leading element, and cannot arrive broken.
class _DappMark extends StatelessWidget {
  const _DappMark({required this.name});
  final String name;

  @override
  Widget build(BuildContext context) => BkIconBadge(
        color: Bk.brand,
        fill: Bk.brandWash,
        custom: Text(
          name.trim().isEmpty ? '?' : name.trim()[0].toUpperCase(),
          style: BkType.titleSm.copyWith(color: Bk.brand),
        ),
      );

  static String chainLabel(String c) {
    switch (c.toLowerCase()) {
      case 'evm':
        return 'EVM';
      case 'bnb':
        return 'BNB';
      case 'ton':
        return 'TON';
      case 'tron':
        return 'Tron';
      case 'ethereum':
        return 'Ethereum';
      case 'solana':
        return 'Solana';
      default:
        return c.isEmpty ? c : '${c[0].toUpperCase()}${c.substring(1)}';
    }
  }
}
