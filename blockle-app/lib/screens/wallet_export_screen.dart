// wallet_export_screen.dart — the UI that CALLS the audited, tested
// wallet_export.dart module (exportSecrets + coreDump) from Settings → Export.
//
// It is pure wiring: it gathers the gate inputs (is the vault unlocked, the
// BIP-39 mnemonic that lives in the unlocked vault, the active BLOCK session
// key) and runs `wx.exportSecrets` BEHIND THE SECURITY GATE — the module's own
// gate (unlocked + an explicit confirm that surfaces the plain-language danger
// warning). The confirm is the shared security sheet rendered in DANGER mode.
//
// On a passed gate it presents everything needed to recover funds elsewhere:
// the recovery phrase + raw seed hex, the per-chain private keys (BTC/LTC/DOGE
// WIF, EVM 0x-hex, Solana base58, and the BLOCK ML-DSA key where available) and
// a shareable / saveable Bitcoin-Core `importwallet` dump for BTC/LTC/DOGE.
//
// Presentation note: this is the most dangerous screen in the app, so it says
// plainly what is at stake before the action, the reveal button is DESTRUCTIVE
// and sits ABOVE a safe "Not now" (which is what the thumb rests on), and every
// secret is rendered in the shared mono/tabular style with a copy control.
//
// SAFETY: this screen does NOT fork or weaken the gate and does NOT touch the
// export module's logic — it only calls it. Secrets are rendered on-device,
// never logged, never sent to any network / agent / telemetry sink.
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../multichain/chains/zkas.dart';
import '../multichain/wallet_export.dart' as wx;
import '../state/app_state.dart';
import '../state/multichain_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';
import 'wallet/security_sheet.dart';

/// The gate inputs the export view needs. Settings builds the real one from the
/// live controllers; tests inject a fake so the gated flow is exercised without
/// the secure-storage / platform-channel vault stack.
class WalletExportSource {
  const WalletExportSource({
    required this.unlocked,
    this.mnemonic,
    this.passphrase = '',
    this.seed,
    this.index = 0,
    this.blockSession,
  });

  final bool unlocked;
  final String? mnemonic;
  final String passphrase;
  final dynamic seed;
  final int index;
  final Map<String, dynamic>? blockSession;

  /// Build from the live app state: the mnemonic + unlocked flag come from the
  /// multi-chain vault; the BLOCK key from the (separately) unlocked BLOCK
  /// session. Either being unlocked is enough to export what that half holds.
  factory WalletExportSource.fromApp(AppState app, MultichainController mc) {
    final vaultUnlocked = mc.ready && mc.vaultUnlocked;
    final mnemonic = vaultUnlocked ? mc.vault.plaintext?.mnemonic : null;
    final block = app.store.blockExportSession;
    return WalletExportSource(
      unlocked: vaultUnlocked || app.unlocked,
      mnemonic: mnemonic,
      blockSession: block,
    );
  }
}

class ExportSecretsScreen extends StatefulWidget {
  const ExportSecretsScreen({super.key, this.source});

  /// Injected in tests; in the app it is resolved from the providers in
  /// [initState] so Settings can push the screen with no arguments.
  final WalletExportSource? source;

  @override
  State<ExportSecretsScreen> createState() => _ExportSecretsScreenState();
}

class _ExportSecretsScreenState extends State<ExportSecretsScreen> {
  late WalletExportSource _source;
  bool _busy = false;

  /// Human reason + the next step when the gate blocked the export.
  ({String message, String fix})? _blocked;
  wx.ExportResult? _result;

  @override
  void initState() {
    super.initState();
    _source = widget.source ??
        WalletExportSource.fromApp(
            context.read<AppState>(), context.read<MultichainController>());
  }

  /// The module's security gate confirm: render the shared security sheet in
  /// DANGER mode, surfacing the module's plain-language danger [warning]. Only
  /// an explicit "I understand the risk" tap returns true.
  Future<bool> _confirm(String warning) {
    return showSecuritySheet(
      context,
      SecuritySheetConfig(
        title: 'Export wallet secrets',
        previewHeader: 'Reveal recovery phrase & private keys',
        rows: const [
          MapEntry('Recovery phrase', 'shown on this device'),
          MapEntry('Private keys', 'BTC · LTC · DOGE · EVM · SOL'),
          MapEntry('Core backup', 'importwallet dump (BTC/LTC/DOGE)'),
        ],
        warnings: [SheetWarning('danger', warning)],
        checksLine:
            'These secrets stay on this device — nothing is sent to any server.',
        approveLabel: 'I understand the risk — reveal',
      ),
    );
  }

  Future<void> _export() async {
    setState(() {
      _busy = true;
      _blocked = null;
      _result = null;
    });
    // Run the AUDITED module through ITS OWN gate — unlocked + explicit confirm.
    final res = await wx.exportSecrets(
      unlocked: _source.unlocked,
      confirm: _confirm,
      mnemonic: _source.mnemonic,
      passphrase: _source.passphrase,
      seed: _source.seed,
      index: _source.index,
      coreDumps: true,
      blockSession: _source.blockSession,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (res.ok) {
        _result = res;
      } else {
        _result = null;
        _blocked = switch (res.reason) {
          'locked' => (
              message: 'Unlock your wallet first, then try again.',
              fix: 'Your keys cannot be read while the vault is locked.',
            ),
          'declined' => (
              message: 'Export cancelled — nothing was revealed.',
              fix: 'Start again whenever you are somewhere private.',
            ),
          _ => (
              message: 'Export was blocked — nothing was revealed.',
              fix: 'Unlock the wallet and try again.',
            ),
        };
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final revealed = _result != null;
    return BkScaffold(
      title: 'Export secrets',
      subtitle: 'Everything here is shown on this device only.',
      scrollable: true,
      footer: revealed
          ? BkButton.secondary(
              label: 'Done',
              onPressed: () => Navigator.of(context).maybePop(),
            )
          : Column(
              children: [
                // Disabled while a gate/export is in flight (guards
                // double-tap). No spinner here: the confirm sheet is the modal
                // in flight, and an indeterminate spinner would animate
                // forever behind it.
                BkButton.destructive(
                  label: 'Reveal & export secrets',
                  icon: Icons.vpn_key_outlined,
                  onPressed: _busy ? null : _export,
                  disabledReason: 'Waiting for the confirmation you opened.',
                ),
                BkSpace.gapSm,
                // The SAFE option sits bottom-most, where the thumb rests.
                BkButton.secondary(
                  label: 'Not now',
                  onPressed: () => Navigator.of(context).maybePop(),
                ),
              ],
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BkNotice(
            message: wx.dangerWarning,
            tone: BkTone.bad,
            icon: Icons.warning_amber_rounded,
          ),
          if (_blocked != null) ...[
            BkSpace.gapLg,
            BkErrorBanner(
              message: _blocked!.message,
              fix: _blocked!.fix,
              onDismiss: () => setState(() => _blocked = null),
            ),
          ],
          if (!revealed) ...[
            const BkSectionHeader(title: 'What a reveal shows'),
            const BkCard(
              tone: BkCardTone.sunken,
              padding: EdgeInsets.symmetric(
                  horizontal: BkSpace.lg, vertical: BkSpace.sm),
              child: Column(
                children: [
                  BkKeyValue(
                    label: 'Your 12-word phrase',
                    text: 'On screen',
                    hint: 'Plus the raw seed it derives',
                  ),
                  BkKeyValue(
                    label: 'Per-chain keys',
                    text: 'BTC · LTC · DOGE · EVM · SOL …',
                    hint: 'One secret key per network, with its address',
                  ),
                  BkKeyValue(
                    label: 'Bitcoin-Core backup',
                    text: 'importwallet file',
                    hint: 'For restoring BTC / LTC / DOGE in Core',
                  ),
                  BkKeyValue(
                    label: 'Kaspa & ZKAS',
                    text: 'From your phrase',
                    hint: 'Both restore from the recovery phrase / seed above',
                  ),
                ],
              ),
            ),
            BkSpace.gapLg,
            const Text(
              'You will be asked to unlock and to confirm the warning above '
              'before anything appears. Nobody from Blockle will ever ask you '
              'for these.',
              style: BkType.bodySm,
            ),
          ],
          if (_result != null) ..._results(_result!),
          BkSpace.gapXl,
        ],
      ),
    );
  }

  List<Widget> _results(wx.ExportResult r) {
    final out = <Widget>[];
    final mn = r.mnemonic;
    if (mn != null) {
      out.add(_head('RECOVERY'));
      out.add(_block('Recovery phrase', mn.mnemonic));
      if (mn.passphrase.isNotEmpty) {
        out.add(_block('Passphrase', mn.passphrase));
      }
      out.add(_block('Seed (hex)', mn.seedHex));
    }
    final keys = r.keys;
    if (keys != null) {
      out.add(_head('PRIVATE KEYS'));
      const order = [
        'bitcoin',
        'litecoin',
        'dogecoin',
        'bitcoincash',
        'zcash',
        'evm',
        'solana',
        'tron',
        'xrp',
        'stellar',
        'tezos',
        'ton',
        'cardano',
      ];
      for (final id in order) {
        final k = keys[id];
        if (k != null) out.add(_keyCard(id, k));
      }
    }
    final block = r.block;
    if (block != null) out.add(_keyCard('block', block));
    // Kaspa (KAS): the secp256k1 signing key is held by the on-device native
    // engine and has no raw-key export path yet — but Kaspa restores fully from
    // the recovery phrase / seed shown above. Surfaced explicitly so the screen
    // covers KAS, not just BTC/EVM/SOL.
    if (mn != null) {
      out.add(_head('KASPA (KAS)'));
      out.add(const Padding(
        padding: EdgeInsets.only(top: BkSpace.md),
        child: BkNotice(
          tone: BkTone.info,
          icon: Icons.key_outlined,
          message:
              'Your Kaspa address is restored from the recovery phrase / seed above — '
              'import that phrase into any Kaspa wallet (Kaspium, KDX, kaspad) to recover '
              'KAS. Kaspa wallets import a recovery phrase, not a raw private key.',
        ),
      ));
    }
    // ZKas (shielded) has no per-address private key — the seed is the spending
    // backup. Surface the WATCH-ONLY viewing key: it sees the shielded balance +
    // receive history but can never spend. Useful for a watch-only scan or to
    // diagnose a balance. Derived here from the revealed seed; null off-device.
    if (mn != null) {
      final fvkHex = _zkasViewingKeyHex(mn.seedHex);
      if (fvkHex != null) {
        out.add(_head('ZKAS VIEWING KEY (WATCH-ONLY)'));
        out.add(const Padding(
          padding: EdgeInsets.only(top: BkSpace.md),
          child: BkNotice(
            tone: BkTone.info,
            icon: Icons.visibility_outlined,
            message:
                'Sees your shielded ZKAS balance and receive history — it CANNOT spend. '
                'Anyone you give it to can view that history, so treat it as private. '
                'To move or recover ZKAS you need your recovery phrase above, not this key.',
          ),
        ));
        out.add(_block('ZKas viewing key (hex)', fvkHex));
      }
    }
    final dumps = r.dumps;
    if (dumps != null && dumps.isNotEmpty) {
      out.add(_head('BITCOIN-CORE IMPORTWALLET DUMPS'));
      for (final e in dumps.entries) {
        out.add(_dumpCard(e.value['filename']!, e.value['text']!));
      }
    }
    return out;
  }

  /// Derive the watch-only ZKas Full Viewing Key (hex) from the revealed BIP39
  /// seed. Returns null off-device (web) or if derivation fails — never throws.
  String? _zkasViewingKeyHex(String seedHex) {
    try {
      final fvk = ZkasAdapter().viewingKeyFromRoot(_hexToBytes(seedHex));
      if (fvk == null) return null;
      return _bytesToHex(fvk);
    } catch (_) {
      return null;
    }
  }

  static Uint8List _hexToBytes(String hex) {
    final h = hex.startsWith('0x') ? hex.substring(2) : hex;
    final out = Uint8List(h.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(h.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  static String _bytesToHex(Uint8List b) =>
      [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();

  /// Section eyebrow. Kept uppercase: these headings separate secrets, and the
  /// extra weight is the point.
  Widget _head(String t) => BkSectionHeader(title: t);

  /// One revealed secret: label, a copy control, and the value in the shared
  /// mono/tabular style so a transcription mistake is visible.
  Widget _block(String label, String value) => Padding(
        padding: const EdgeInsets.only(top: BkSpace.md),
        child: BkCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(child: Text(label, style: BkType.titleSm)),
                  _copyBtn(label, value),
                ],
              ),
              BkSpace.gapSm,
              SelectableText(value, style: BkType.mono),
            ],
          ),
        ),
      );

  Widget _keyCard(String chain, wx.ChainKey k) {
    final secret = k.wif ?? k.privateKey ?? k.secretKey ?? '';
    const labels = {
      'evm': 'Ethereum / EVM',
      'bitcoincash': 'Bitcoin Cash',
      'xrp': 'XRP',
      'ton': 'TON',
      'tron': 'Tron',
      'stellar': 'Stellar',
      'tezos': 'Tezos',
      'cardano': 'Cardano',
    };
    final label =
        labels[chain] ?? (chain[0].toUpperCase() + chain.substring(1));
    return Padding(
      padding: const EdgeInsets.only(top: BkSpace.md),
      child: BkCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(child: Text(label, style: BkType.titleSm)),
                if (k.scheme != null) ...[
                  BkBadge(label: k.scheme!),
                  BkSpace.hSm,
                ],
                _copyBtn('$label key', secret),
              ],
            ),
            BkSpace.gapMd,
            const Text('Address', style: BkType.labelSm),
            const SizedBox(height: BkSpace.xxs),
            SelectableText(k.address, style: BkType.mono),
            BkSpace.gapMd,
            Text(k.wif != null ? 'WIF (private key)' : 'Private key',
                style: BkType.labelSm),
            const SizedBox(height: BkSpace.xxs),
            SelectableText(secret, style: BkType.mono),
          ],
        ),
      ),
    );
  }

  Widget _dumpCard(String filename, String text) => Padding(
        padding: const EdgeInsets.only(top: BkSpace.md),
        child: BkCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(filename, style: BkType.titleSm),
              BkSpace.gapSm,
              BkCard(
                tone: BkCardTone.sunken,
                padding: const EdgeInsets.all(BkSpace.md),
                radius: BkRadius.sm,
                child: SelectableText(text, style: BkType.mono),
              ),
              BkSpace.gapMd,
              Row(
                children: [
                  BkButton.secondary(
                    label: 'Copy',
                    icon: Icons.copy_rounded,
                    size: BkButtonSize.compact,
                    expand: false,
                    onPressed: () => _copy(filename, text),
                  ),
                  BkSpace.hSm,
                  BkButton.ghost(
                    label: 'Share',
                    icon: Icons.ios_share_rounded,
                    onPressed: () => Share.share(text, subject: filename),
                  ),
                  BkSpace.hSm,
                  BkButton.ghost(
                    label: 'Save',
                    icon: Icons.save_alt_rounded,
                    onPressed: () => _save(filename, text),
                  ),
                ],
              ),
            ],
          ),
        ),
      );

  Widget _copyBtn(String what, String value) => BkIconButton(
        icon: Icons.copy_rounded,
        tooltip: 'Copy $what',
        color: Bk.textSecondary,
        onPressed: () => _copy(what, value),
      );

  void _copy(String what, String value) {
    Clipboard.setData(ClipboardData(text: value));
    BkHaptics.success();
    if (mounted) {
      bkSnack(context, 'Copied $what',
          tone: BkTone.warn,
          fix: 'Your clipboard now holds a secret — paste it where you need '
              'it, then copy something else.');
    }
  }

  Future<void> _save(String filename, String text) async {
    try {
      await FilePicker.platform.saveFile(
        dialogTitle: 'Save wallet dump',
        fileName: filename,
        bytes: utf8.encode(text),
      );
    } catch (_) {/* user cancelled / unsupported platform */}
  }
}
