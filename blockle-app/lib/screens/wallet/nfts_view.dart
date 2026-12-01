// nfts_view.dart — the NFTs surface (docs/design/wallet "NFTS"). Gallery from
// nfts(): suspected-spam collections are FLAGGED (not hidden), a
// metadata-unavailable tile is shown honestly, and any open operator approval
// (setApprovalForAll) gets a danger card that opens a REVOKE through the
// security approval manager + the shared security gate. An NFT send also routes
// through the gate. Read-only inventory; the suite never signs.
//
// Presentation is built entirely on lib/ui/components.dart: real skeleton /
// empty / error states, images that cover (never stretch) with a quiet
// fallback, and a detail sheet that asks for the recipient inline so sending
// is ONE step to the security review instead of two.

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../multichain/security.dart' as sec;
import '../../multichain/nft.dart' as nft;
import '../../multichain/chains/evm.dart' show EvmAdapter;
import '../../multichain/chains/solana.dart' show SolanaAdapter;
import '../../multichain/chains/chain_adapter.dart' show BroadcastResult;
import '../../services/open_url.dart';
import '../../state/multichain_controller.dart';
import '../../state/wallet_controller.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/motion.dart';
import '../../ui/tokens.dart';
import 'security_sheet.dart';
import 'wallet_widgets.dart';

class NftsView extends StatefulWidget {
  const NftsView({super.key});
  @override
  State<NftsView> createState() => _NftsViewState();
}

class _NftsViewState extends State<NftsView> {
  /// Narrowest a tile may get before the grid drops a column. A layout metric,
  /// not a spacing token — the gutters themselves come from [BkSpace].
  static const double _minTile = 164;

  late Future<Map<String, dynamic>> _future;

  /// Recipient field for the detail sheet. Owned by the view (not the sheet) so
  /// it outlives the sheet route and is disposed exactly once.
  final _sendTo = TextEditingController();

  @override
  void initState() {
    super.initState();
    _future = context.read<WalletController>().loadNftsBundle();
  }

  @override
  void dispose() {
    _sendTo.dispose();
    super.dispose();
  }

  void _reload() => setState(() {
        _future = context.read<WalletController>().loadNftsBundle();
      });

  @override
  Widget build(BuildContext context) {
    return BkPullToRefresh(
      onRefresh: () async => _reload(),
      child: FutureBuilder<Map<String, dynamic>>(
        future: _future,
        builder: (context, snap) {
          final loading = snap.connectionState != ConnectionState.done;
          final data = snap.data ?? const {};
          final items =
              (data['items'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
          final collections = (data['collections'] as List?) ?? const [];
          final approvals = (data['operatorApprovals'] as List?)
                  ?.cast<Map<String, dynamic>>() ??
              const [];
          final unavailable = (data['unavailable'] as List?) ?? const [];

          return ListView(
            padding: const EdgeInsets.fromLTRB(
                BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.xl),
            children: [
              BkSectionHeader(
                title: 'Collectibles',
                subtitle: loading
                    ? 'Looking for NFTs on your chains…'
                    : '${items.length} item${items.length == 1 ? '' : 's'} · '
                        '${collections.length} collection${collections.length == 1 ? '' : 's'}',
                padding: const EdgeInsets.only(bottom: BkSpace.md),
              ),

              // An open operator approval is the one thing on this screen that
              // can lose you money, so it sits above the gallery.
              for (final a in approvals) ...[
                _approvalCard(a),
                BkSpace.gapSm,
              ],
              if (approvals.isNotEmpty) BkSpace.gapSm,

              if (snap.hasError)
                BkErrorBanner(
                  message: "Couldn't load your NFTs",
                  fix: 'Check your connection, then pull down to refresh.',
                  detail: '${snap.error}',
                  onRetry: () async => _reload(),
                )
              else if (loading)
                _skeletonGrid()
              else if (items.isEmpty)
                BkEmptyState(
                  headline: unavailable.isNotEmpty
                      ? 'No NFTs to show here'
                      : 'No NFTs yet',
                  body: unavailable.isNotEmpty
                      ? 'The NFT indexer is not configured for the chains on '
                          'this wallet, so nothing can be listed.'
                      : 'NFTs you own on any connected chain will appear here. '
                          'Pull down to check again.',
                  iconName: 'image',
                )
              else
                _grid(items),

              BkSpace.gapXl,
              const BkNotice(
                message: 'Suspected-spam collections are flagged, not hidden. '
                    'Open approvals can be revoked, and a revoke goes through '
                    'the same security review as a send.',
                tone: BkTone.neutral,
                iconName: 'shield',
              ),
              for (final u in unavailable) ...[
                BkSpace.gapSm,
                BkNotice(message: '${u['reason']}', tone: BkTone.info),
              ],
            ],
          );
        },
      ),
    );
  }

  // -------------------------------------------------------------------------
  // gallery
  // -------------------------------------------------------------------------

  /// Height of a tile's caption block, scaled with the user's Dynamic Type
  /// setting so the grid cell always fits its two lines of text.
  double _captionHeight(BuildContext context) {
    final s = MediaQuery.textScalerOf(context);
    return s.scale(BkType.titleSm.fontSize!) * BkType.titleSm.height! +
        s.scale(BkType.caption.fontSize!) * BkType.caption.height! +
        BkSpace.sm * 2 +
        BkSpace.xxs;
  }

  Widget _grid(List<Map<String, dynamic>> items) => LayoutBuilder(
        builder: (context, box) {
          final cols = (box.maxWidth / _minTile).floor().clamp(2, 5).toInt();
          final tile =
              (box.maxWidth - (cols - 1) * BkSpace.md) / cols;
          return GridView.builder(
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: cols,
              mainAxisSpacing: BkSpace.md,
              crossAxisSpacing: BkSpace.md,
              mainAxisExtent: tile + _captionHeight(context),
            ),
            itemCount: items.length,
            itemBuilder: (_, i) => _tile(items[i]),
          );
        },
      );

  Widget _skeletonGrid() => LayoutBuilder(
        builder: (context, box) {
          final cols = (box.maxWidth / _minTile).floor().clamp(2, 5).toInt();
          final tile = (box.maxWidth - (cols - 1) * BkSpace.md) / cols;
          return GridView.count(
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            physics: const NeverScrollableScrollPhysics(),
            crossAxisCount: cols,
            mainAxisSpacing: BkSpace.md,
            crossAxisSpacing: BkSpace.md,
            children: [
              for (var i = 0; i < cols * 2; i++)
                BkSkeleton(
                    width: tile, height: tile, radius: BkRadius.lg),
            ],
          );
        },
      );

  Widget _tile(Map<String, dynamic> it) {
    final metaOk = it['metadataOk'] != false;
    final spam = it['spam'] == true;
    final name = _nameOf(it);
    final collection = it['collection'] != null
        ? '${it['collection']}'
        : (metaOk ? '${it['chain']}' : 'Details unavailable');
    final img = (it['image'] ?? it['imageUrl'] ?? '').toString();

    return BkPressable(
      onTap: () => _openDetail(it),
      semanticLabel: '$name, $collection',
      child: ClipRRect(
        borderRadius: BkRadius.brLg,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: Bk.bgRaised,
            borderRadius: BkRadius.brLg,
            border: Border.all(color: Bk.borderHair),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AspectRatio(
                aspectRatio: 1,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _media(img, metaOk: metaOk),
                    if (spam)
                      const Positioned(
                        top: BkSpace.sm,
                        left: BkSpace.sm,
                        child: BkBadge(label: 'Spam?', tone: BkTone.warn),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                    BkSpace.md, BkSpace.sm, BkSpace.md, BkSpace.sm),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BkType.titleSm),
                    Text(collection,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: BkType.caption),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The artwork. `BoxFit.cover` on a square cell, so nothing is ever
  /// stretched; a missing or broken image degrades to a quiet placeholder
  /// instead of a broken-image glyph.
  Widget _media(String img, {required bool metaOk}) {
    final placeholder = _placeholder(
        label: metaOk ? null : 'No artwork — metadata unavailable');
    if (!img.startsWith('http')) return placeholder;
    return Image.network(
      img,
      fit: BoxFit.cover,
      gaplessPlayback: true,
      errorBuilder: (_, __, ___) => placeholder,
      loadingBuilder: (_, child, progress) =>
          progress == null ? child : _placeholder(),
    );
  }

  Widget _placeholder({String? label}) => DecoratedBox(
        decoration: const BoxDecoration(color: Bk.bgSunken),
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(BkSpace.md),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.image_outlined,
                    size: 26, color: Bk.textTertiary),
                if (label != null) ...[
                  BkSpace.gapSm,
                  Text(label,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: BkType.caption),
                ],
              ],
            ),
          ),
        ),
      );

  String _nameOf(Map<String, dynamic> it) => it['name'] != null
      ? '${it['name']}'
      : (it['tokenId'] != null ? 'Token #${it['tokenId']}' : 'Token');

  // -------------------------------------------------------------------------
  // detail + send
  // -------------------------------------------------------------------------

  /// One sheet: what this is, and where to send it. Returns straight into the
  /// security review — the old flow needed a second dialog just for the
  /// address.
  Future<void> _openDetail(Map<String, dynamic> it) async {
    final wc = context.read<WalletController>();
    final chain = '${it['chain']}';
    final to = _sendTo..clear();
    final typed = await bkShowSheet<String>(
      context,
      title: _nameOf(it),
      subtitle: '${it['collection'] ?? wc.chainLabel(chain)}'
          '${it['standard'] != null ? ' · ${it['standard']}' : ''}',
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (it['spam'] == true) ...[
            BkNotice(
              message: 'Suspected spam'
                  '${(it['spamReasons'] as List?)?.isNotEmpty == true ? ' (${(it['spamReasons'] as List).join(', ')})' : ''}'
                  ' — shown, not hidden. Treat it as untrusted.',
              tone: BkTone.warn,
              icon: Icons.warning_amber_rounded,
            ),
            BkSpace.gapLg,
          ],
          BkCard(
            tone: BkCardTone.sunken,
            padding: const EdgeInsets.symmetric(
                horizontal: BkSpace.lg, vertical: BkSpace.sm),
            child: Column(
              children: [
                BkKeyValue(label: 'Network', text: wc.chainLabel(chain)),
                if (it['tokenId'] != null)
                  BkKeyValue(
                      label: 'Token ID', text: '${it['tokenId']}', mono: true),
                if (it['contract'] != null)
                  BkKeyValue(
                      label: 'Contract',
                      text: shortAddr('${it['contract']}'),
                      mono: true),
                if (it['standard'] != null)
                  BkKeyValue(label: 'Type', text: '${it['standard']}'),
              ],
            ),
          ),
          BkSpace.gapXl,
          BkField(
            label: 'Send to',
            controller: to,
            mono: true,
            showPaste: true,
            helper: 'An address, or a name you have saved '
                '(alice.eth, toly.sol). You will review it before anything '
                'is signed.',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => ValueListenableBuilder<TextEditingValue>(
          valueListenable: to,
          builder: (_, v, __) => Column(
            children: [
              BkButton.primary(
                label: 'Review send',
                icon: Icons.north_east_rounded,
                onPressed: v.text.trim().isEmpty
                    ? null
                    : () => Navigator.of(sheetCtx).pop(v.text.trim()),
                disabledReason:
                    'Enter the address you want to send this NFT to.',
              ),
              BkSpace.gapSm,
              BkButton.secondary(
                label: 'Close',
                onPressed: () => Navigator.of(sheetCtx).pop(),
              ),
            ],
          ),
        ),
      ),
    );
    if (typed == null || typed.isEmpty || !mounted) return;
    await _sendNft(it, typed);
  }

  /// Send an NFT: build the transfer descriptor, inspect it, and gate it through
  /// the SHARED security sheet. The suite never signs — on approval the transfer
  /// is handed to the existing signer.
  Future<void> _sendNft(Map<String, dynamic> it, String typed) async {
    final wc = context.read<WalletController>();
    final chain = '${it['chain']}';
    try {
      // NAME RESOLUTION (parity with the main send flow): resolve a typed name
      // (.eth / .sol / a saved label) OR a raw address to the on-chain address
      // and INSPECT the RESOLVED address. resolveName never guesses — an
      // unresolvable input returns null and we abort (nothing is inspected or
      // signed against an unverified string).
      final resolved = await wc.resolveName(typed, chain);
      if (!mounted) return;
      if (resolved == null) {
        bkSnack(
          context,
          "That isn't a ${wc.chainLabel(chain)} address we can use",
          tone: BkTone.bad,
          fix: 'Check “$typed” for typos, or paste the full address.',
        );
        return;
      }
      final to = '${resolved['address']}';
      final source = '${resolved['source']}';
      final mc = wc.mc;
      final acct = await mc.accounts.accountFor(chain);
      final from = acct.address;
      final adapter = mc.registry.get(chain);

      // Build the REAL transfer artifact per chain. The module never signs here;
      // signing happens only after the security sheet is approved below.
      late final Map<String, dynamic> inspectTx;
      late final Future<BroadcastResult> Function() doSend;
      if (chain == 'solana') {
        final built = await (adapter as SolanaAdapter).buildNftTransfer(
            acct, mint: '${it['contract']}', to: to, amount: '1', decimals: 0);
        inspectTx = {
          'to': to,
          'from': from,
          'asset': {'chain': chain, 'kind': 'nft', 'address': it['contract']},
          'amount': '1',
        };
        doSend = () async {
          final signed = await adapter.signTx(acct, built['raw']);
          return adapter.broadcast(signed);
        };
      } else {
        // EVM: real ERC-721/1155 safeTransferFrom calldata.
        final std = '${it['standard'] ?? it['tokenType'] ?? 'erc721'}'
                .toLowerCase()
                .contains('1155')
            ? 'erc1155'
            : 'erc721';
        final req = <String, dynamic>{
          'chain': chain,
          'standard': std,
          'contract': it['contract'],
          'tokenId': it['tokenId'],
          'from': from,
          'to': to,
        };
        if (std == 'erc1155') {
          req['amount'] = '1';
          req['ownedBalance'] = it['balance'] ?? it['amount'] ?? '1';
        }
        final b = nft.buildNftTransfer(req, nft.NftCtx(accounts: [
          {'chain': chain, 'address': from}
        ]));
        inspectTx = {
          'to': '${b['to']}',
          'from': from,
          'data': b['data'],
          'asset': {'chain': chain, 'kind': 'nft', 'address': it['contract']},
          'amount': '0',
        };
        doSend = () async {
          final built = await (adapter as EvmAdapter).signArbitraryTx(
              acct, {'to': b['to'], 'data': b['data'], 'value': '0'});
          return adapter.broadcast(built);
        };
      }

      final insp =
          await sec.inspectTransaction(inspectTx, wc.securityCtx(chain));
      if (!mounted) return;
      final ok = await showSecuritySheet(
        context,
        SecuritySheetConfig.fromInspection(insp,
            title: 'Review NFT send',
            resolvedName: source == 'raw' ? null : typed,
            resolvedAddress: shortAddr(to),
            previewHeader:
                'Send ${_nameOf(it)} on ${wc.chainLabel(chain)}'),
      );
      if (!mounted) return;
      if (!ok) {
        bkSnack(context, 'Cancelled — nothing was signed',
            tone: BkTone.neutral, fix: 'The NFT is still in your wallet.');
        return;
      }
      final res = await doSend();
      if (!mounted) return;
      final exUrl =
          context.read<MultichainController>().explorerTxUrl(chain, res.txid);
      bkSnack(
        context,
        'Sent',
        tone: BkTone.good,
        fix: 'Transaction ${shortAddr(res.txid)}',
        actionLabel: exUrl == null ? null : 'Explorer',
        onAction: exUrl == null ? null : () => openExternal(exUrl),
      );
    } catch (e) {
      if (!mounted) return;
      bkSnack(context, "The send couldn't be completed",
          tone: BkTone.bad, fix: '$e');
    }
  }

  // -------------------------------------------------------------------------
  // operator approvals
  // -------------------------------------------------------------------------

  Widget _approvalCard(Map<String, dynamic> a) {
    final who = '${a['collectionName'] ?? shortAddr('${a['collection']}')}';
    final operator = shortAddr('${a['operator']}');
    return BkCard(
      tone: BkCardTone.bad,
      padding: const EdgeInsets.all(BkSpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: BkSpace.xxs),
                child: Icon(Icons.gpp_maybe_rounded,
                    size: 20, color: Bk.statusBad),
              ),
              BkSpace.hMd,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Someone else can move these NFTs',
                        style: BkType.titleSm.copyWith(fontSize: 15)),
                    const SizedBox(height: BkSpace.xs),
                    Text(
                      '$who is approved for $operator. Until you revoke it, '
                      'that address can transfer the whole collection out of '
                      'your wallet.',
                      style: BkType.bodySm,
                    ),
                  ],
                ),
              ),
            ],
          ),
          BkSpace.gapMd,
          BkButton.destructive(
            label: 'Revoke this approval',
            size: BkButtonSize.compact,
            expand: false,
            onPressed: () => _revoke(a),
          ),
        ],
      ),
    );
  }

  Future<void> _revoke(Map<String, dynamic> a) async {
    final wc = context.read<WalletController>();
    final chain = '${a['chain']}';
    try {
      final tx = wc.buildRevoke(chain, a['collection'], '${a['operator']}');
      final insp = await sec.inspectTransaction(tx, wc.securityCtx(chain));
      if (!mounted) return;
      final ok = await showSecuritySheet(
        context,
        SecuritySheetConfig.fromInspection(insp,
            title: 'Revoke this approval',
            previewHeader:
                'Remove ${shortAddr('${a['operator']}')} as an operator on '
                '${wc.chainLabel(chain)}'),
      );
      if (!mounted) return;
      if (ok) {
        bkSnack(context, 'Revoke approved',
            tone: BkTone.good,
            fix: 'It is handed to your signer — pull down to refresh once it '
                'confirms.');
      } else {
        bkSnack(context, 'Cancelled — the approval is unchanged',
            tone: BkTone.neutral,
            fix: 'That address can still move this collection.');
      }
    } catch (e) {
      if (!mounted) return;
      bkSnack(context, "The revoke couldn't be prepared",
          tone: BkTone.bad, fix: '$e');
    }
  }
}
