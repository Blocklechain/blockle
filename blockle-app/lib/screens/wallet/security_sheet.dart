// security_sheet.dart — the SHARED security confirm sheet (docs/design/wallet
// "SECURITY CONFIRM SHEET"). ONE review sheet used by BOTH the Send flow and the
// dApp (WalletConnect) signing/approval requests. It renders:
//
//   • who is asking (dApp identity, when there is one),
//   • the resolved-name → address confirmation line (anti-spoofing),
//   • the decoded transaction / message preview as labelled key/value rows,
//   • warnings GROUPED by severity (Danger / Worth checking / Notes), each from
//     the REAL security suite — never a fabricated "safe" claim,
//   • the transparency line: "N checks ran · M skipped … Nothing claims safe",
//   • the decision: approve above, **Reject bottom-most where the thumb rests**,
//     and a DANGER severity swaps the plain approve for an explicit
//     "I understand the risk" DESTRUCTIVE button (nothing auto-signs).
//
// It is PURE presentation: it returns the user's decision (true = approved) and
// NEVER signs. Built entirely out of lib/ui/components.dart on the shared
// tokens, so it looks like the rest of the app wherever it is summoned from
// (Send, swap, liquidity, the in-app browser, export) — it no longer needs an
// ambient theme widget of its own.

import 'package:flutter/material.dart';

import '../../multichain/security.dart' as sec;
import '../../theme.dart';
import '../../ui/app_icons.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';

/// A single warning row for the sheet (code + severity + human message).
class SheetWarning {
  final String severity; // 'info' | 'warn' | 'danger'
  final String message;
  const SheetWarning(this.severity, this.message);
}

/// The data the sheet renders. Build it from a [sec.Inspection] via
/// [SecuritySheetConfig.fromInspection], from a WalletConnect decoded map via
/// [SecuritySheetConfig.fromDecoded], or directly.
class SecuritySheetConfig {
  final String title;
  final String? dappName;
  final String? dappUrl;
  final String? dappIcon; // AppIcons icon name (or emoji / short glyph)
  final String? resolvedName; // e.g. "vitalik.eth"
  final String? resolvedAddress; // the address it resolved to (shown for confirm)
  final String previewHeader;
  final List<MapEntry<String, String>> rows;
  final List<SheetWarning> warnings;
  final String checksLine;
  final String approveLabel;

  const SecuritySheetConfig({
    required this.title,
    this.dappName,
    this.dappUrl,
    this.dappIcon,
    this.resolvedName,
    this.resolvedAddress,
    this.previewHeader = 'Transaction preview',
    this.rows = const [],
    this.warnings = const [],
    this.checksLine = '',
    this.approveLabel = 'Approve',
  });

  bool get danger => warnings.any((w) => w.severity == 'danger');

  /// Build from a security-suite [Inspection] (the Send path + WC tx path).
  factory SecuritySheetConfig.fromInspection(
    sec.Inspection insp, {
    String title = 'Review transaction',
    String? dappName,
    String? dappUrl,
    String? dappIcon,
    String? resolvedName,
    String? resolvedAddress,
    String? previewHeader,
  }) {
    return SecuritySheetConfig(
      title: title,
      dappName: dappName,
      dappUrl: dappUrl,
      dappIcon: dappIcon,
      resolvedName: resolvedName,
      resolvedAddress: resolvedAddress,
      previewHeader: previewHeader ?? insp.summary,
      rows: [
        for (final d in insp.details)
          MapEntry('${d['label']}', _fmt(d['value'])),
      ],
      warnings: [
        for (final w in insp.warnings) SheetWarning(w.severity, w.message),
      ],
      checksLine: checksLineFor(insp.checks.ran.length, insp.checks.skipped),
      approveLabel: insp.severity == 'danger'
          ? 'I understand the risk — approve'
          : 'Approve',
    );
  }

  /// Build from a WalletConnect decoded presentation map ({details, warnings,
  /// severity, summary}) for personal_sign / typed-data requests.
  factory SecuritySheetConfig.fromDecoded(
    Map<String, dynamic> decoded, {
    required String title,
    String? dappName,
    String? dappUrl,
    String? dappIcon,
    String checksLine = '',
  }) {
    final details = (decoded['details'] as List?) ?? const [];
    final rawW = (decoded['warnings'] as List?) ?? const [];
    final warnings = <SheetWarning>[];
    for (final w in rawW) {
      if (w is sec.Warning) {
        warnings.add(SheetWarning(w.severity, w.message));
      } else if (w is Map) {
        warnings.add(SheetWarning('${w['severity'] ?? 'info'}', '${w['message'] ?? ''}'));
      }
    }
    return SecuritySheetConfig(
      title: title,
      dappName: dappName,
      dappUrl: dappUrl,
      dappIcon: dappIcon,
      previewHeader: '${decoded['summary'] ?? decoded['kind'] ?? 'Request'}',
      rows: [
        for (final d in details) MapEntry('${(d as Map)['label']}', _fmt(d['value'])),
      ],
      warnings: warnings,
      checksLine: checksLine.isNotEmpty
          ? checksLine
          : 'This is a signature request — review it carefully. Nothing claims it is safe.',
      approveLabel: warnings.any((w) => w.severity == 'danger')
          ? 'I understand the risk — approve'
          : 'Approve',
    );
  }

  static String _fmt(dynamic v) {
    if (v == null) return '(none)';
    final s = '$v';
    return s.length > 42 ? '${s.substring(0, 10)}…${s.substring(s.length - 6)}' : s;
  }
}

/// The spec's transparency line: "N checks ran · M skipped (reasons). Nothing
/// claims this address is safe." Never a safety claim.
String checksLineFor(int ran, List<Map<String, dynamic>> skipped) {
  final sb = StringBuffer('$ran check${ran == 1 ? '' : 's'} ran');
  if (skipped.isNotEmpty) {
    sb.write(' · ${skipped.length} skipped');
  }
  sb.write('. Nothing here claims this is safe.');
  return sb.toString();
}

/// Show the shared security confirm sheet. Returns true iff the user approved
/// (a DANGER severity requires the explicit "I understand the risk" button).
///
/// Dismissing the sheet counts as a REJECT — the safe outcome is the default.
Future<bool> showSecuritySheet(BuildContext context, SecuritySheetConfig cfg) async {
  final res = await bkShowSheet<bool>(
    context,
    title: cfg.title,
    // No close "X": the decision belongs in the action bar below, where both
    // options are always visible without scrolling.
    showClose: false,
    builder: (_) => _SecuritySheetBody(cfg: cfg),
    actions: Builder(
      // The sheet's own context, so we pop the sheet route and never the page.
      builder: (sheetCtx) => Column(
        children: [
          if (cfg.danger)
            BkButton.destructive(
              label: cfg.approveLabel,
              onPressed: () => Navigator.of(sheetCtx).pop(true),
            )
          else
            BkButton.primary(
              label: cfg.approveLabel,
              onPressed: () => Navigator.of(sheetCtx).pop(true),
            ),
          BkSpace.gapSm,
          // The SAFE option sits bottom-most, where the thumb rests.
          BkButton.secondary(
            label: 'Reject',
            onPressed: () => Navigator.of(sheetCtx).pop(false),
          ),
        ],
      ),
    ),
  );
  return res == true;
}

class _SecuritySheetBody extends StatelessWidget {
  const _SecuritySheetBody({required this.cfg});
  final SecuritySheetConfig cfg;

  @override
  Widget build(BuildContext context) {
    final danger = cfg.warnings.where((w) => w.severity == 'danger').toList();
    final warn = cfg.warnings.where((w) => w.severity == 'warn').toList();
    final notes = cfg.warnings
        .where((w) => w.severity != 'danger' && w.severity != 'warn')
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (cfg.dappName != null) ...[
          _requester(),
          BkSpace.gapMd,
        ],
        if (cfg.resolvedAddress != null) ...[
          _resolved(),
          BkSpace.gapMd,
        ],
        _preview(),
        _warnGroup('Danger', danger, BkTone.bad, Icons.gpp_maybe_rounded),
        _warnGroup('Worth checking', warn, BkTone.warn,
            Icons.warning_amber_rounded),
        _warnGroup('Notes', notes, BkTone.info, Icons.info_outline_rounded),
        if (cfg.checksLine.isNotEmpty) ...[
          BkSpace.gapLg,
          BkNotice(
            message: cfg.checksLine,
            tone: BkTone.neutral,
            icon: Icons.fact_check_outlined,
          ),
        ],
        BkSpace.gapSm,
      ],
    );
  }

  /// Who is asking. Shown first, because "which site is this?" is the question
  /// a phishing victim never gets to ask.
  Widget _requester() => BkCard(
        tone: BkCardTone.nested,
        padding: const EdgeInsets.all(BkSpace.md),
        radius: BkRadius.md,
        child: Row(
          children: [
            BkIconBadge(
              custom: cfg.dappIcon == null
                  ? null
                  : AppIcons.glyph(cfg.dappIcon!,
                      size: 18, color: Bk.textSecondary),
              icon: Icons.language_rounded,
              size: 34,
            ),
            BkSpace.hMd,
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Requested by', style: BkType.labelSm),
                  const SizedBox(height: BkSpace.xxs),
                  Text(
                    cfg.dappName!,
                    style: BkType.titleSm,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if ((cfg.dappUrl ?? '').isNotEmpty)
                    Text(
                      cfg.dappUrl!,
                      style: BkType.mono.copyWith(color: Bk.textTertiary),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
          ],
        ),
      );

  /// The anti-spoofing line: what the name resolved to, in mono so every
  /// character can be compared.
  Widget _resolved() => BkCard(
        tone: BkCardTone.brand,
        padding: const EdgeInsets.all(BkSpace.md),
        radius: BkRadius.md,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.only(top: BkSpace.xxs),
              child: Icon(Icons.check_circle_outline_rounded,
                  size: 16, color: Bk.brand),
            ),
            BkSpace.hSm,
            Expanded(
              child: Text.rich(
                TextSpan(
                  style: BkType.bodySm,
                  children: [
                    TextSpan(
                      text: cfg.resolvedName != null
                          ? '${cfg.resolvedName} resolves to '
                          : 'Recipient address ',
                    ),
                    TextSpan(
                      text: cfg.resolvedAddress,
                      style: BkType.mono.copyWith(
                        color: Bk.brand,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );

  /// What is actually being approved, as labelled rows with tabular figures.
  Widget _preview() => BkCard(
        tone: BkCardTone.sunken,
        padding: const EdgeInsets.fromLTRB(
            BkSpace.lg, BkSpace.md, BkSpace.lg, BkSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.visibility_outlined,
                    size: 15, color: Bk.textSecondary),
                BkSpace.hSm,
                Expanded(
                  child: Text(cfg.previewHeader, style: BkType.labelSm),
                ),
              ],
            ),
            if (cfg.rows.isEmpty)
              const Padding(
                padding: EdgeInsets.only(top: BkSpace.sm),
                child: Text(
                  'Nothing in this request could be decoded. Approve it only if '
                  'you know exactly what it does.',
                  style: BkType.caption,
                ),
              )
            else ...[
              const BkDivider(),
              for (final r in cfg.rows)
                BkKeyValue(label: r.key, text: r.value, mono: true),
            ],
          ],
        ),
      );

  Widget _warnGroup(
    String title,
    List<SheetWarning> list,
    BkTone tone,
    IconData icon,
  ) {
    if (list.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BkSectionHeader(
          title: title,
          padding: const EdgeInsets.only(top: BkSpace.lg, bottom: BkSpace.sm),
        ),
        for (var i = 0; i < list.length; i++) ...[
          if (i > 0) BkSpace.gapSm,
          BkNotice(message: list[i].message, tone: tone, icon: icon),
        ],
      ],
    );
  }
}
