// command_bar.dart — the NATURAL-LANGUAGE COMMAND BAR surface for the Dart
// wallet (port of blockle-extension/command-ui.js).
//
// A single text input, surfaced in the agent screen ALONGSIDE the existing
// agent channels cockpit. It drives agent/command.dart (the CommandRouter) and
// renders, inline:
//   • the interpreted INTENT (action vs query),
//   • for an ACTION, the proposed PLAN (one row per step) and, per step, the
//     RESOLVED recipient (name -> address) and the step outcome
//     (committed / declined / error),
//   • for a QUERY, the answer text.
//
// It adds NO new power and owns NO gate. Every value-moving step is confirmed by
// the HOST's shared security confirm sheet — the SAME modal the agent cockpit
// already wires into policy.gateConfirm (reached via the router the host builds,
// whose policy.confirm is the shared AgentConfirmDialog). This widget never
// signs, never broadcasts, and never shows its own "approve" button; it only
// shows what the router reports.
//
// Decoupled by construction: the host passes [buildRouter], which wires the
// provider / tools / policy / confirm / name-resolver / engines for the active
// wallet and returns a [CommandRouter] (or null when no channel is running).
// The bar subscribes to that router's events.

import 'package:flutter/material.dart';

import '../../agent/command.dart' show CommandRouter;
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';

// ---- pure renderers (unit-tested; mirror command-ui.js) --------------------

/// A rendered transcript fragment produced from ONE router event (or a locally
/// generated line like the user's own input / a thrown error). The UI turns
/// each fragment into a styled row — the fragment itself carries no widgets so
/// the mapping stays pure and testable.
class CmdFragment {
  /// one of: you | intent | plan | resolved | answer | outcome | error
  final String kind;
  final String text;

  /// For `outcome`: committed | declined | error.
  final String? status;

  /// For `plan`: one human line per proposed step.
  final List<String> planLines;

  const CmdFragment(this.kind, this.text, {this.status, this.planLines = const []});
}

/// Shorten a long address for display (8…6), leaving short strings intact.
String cmdShort(dynamic addr) {
  final s = '${addr ?? ''}';
  return s.length > 14 ? '${s.substring(0, 8)}…${s.substring(s.length - 6)}' : s;
}

/// The intent badge label.
String cmdIntentLabel(String? intent) => intent == 'action' ? 'ACTION' : 'QUERY';

/// One human line for a proposed plan step. Mirrors command-ui.js:planHtml.
String cmdPlanLine(Map<String, dynamic> step) {
  final a = (step['args'] as Map?)?.cast<String, dynamic>() ?? const {};
  final action = '${step['action'] ?? ''}';
  if (action == 'send') {
    final asset = a['asset'];
    final sym = asset is Map && asset['symbol'] != null
        ? '${asset['symbol']}'
        : (a['chain'] != null ? '${a['chain']}'.toUpperCase() : '');
    return 'send ${a['amount'] ?? ''} $sym → ${cmdShort(a['to'])}';
  }
  if (action == 'swap') {
    return 'swap ${a['amount'] ?? ''} ${a['from'] ?? ''} → ${a['to'] ?? ''}';
  }
  return action;
}

/// The name → resolved-address line (anti-spoofing). Mirrors resolvedHtml.
String cmdResolvedText(Map<String, dynamic> ev) =>
    'Resolved ${ev['input']} → ${ev['address']} (${ev['source'] ?? 'raw'})';

/// The human label for a value-moving step's outcome. Mirrors stepOutcomeHtml.
String cmdStepOutcomeLabel(String status) {
  switch (status) {
    case 'committed':
      return 'confirmed & sent';
    case 'declined':
      return 'declined';
    case 'error':
      return 'blocked';
    default:
      return status;
  }
}

/// Turn ONE router event into a transcript fragment (or null to ignore).
/// Centralized so the widget and the tests share the EXACT same mapping —
/// mirrors command-ui.js:eventHtml.
CmdFragment? cmdEventFragment(Map<String, dynamic>? ev) {
  if (ev == null || ev['type'] == null) return null;
  switch (ev['type']) {
    case 'intent':
      return CmdFragment('intent', cmdIntentLabel(ev['intent'] as String?));
    case 'plan':
      final steps = (ev['steps'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
      return CmdFragment('plan', 'Plan — each step needs your confirmation',
          planLines: [for (final s in steps) cmdPlanLine(s)]);
    case 'resolved':
      return CmdFragment('resolved', cmdResolvedText(ev));
    case 'text':
      return CmdFragment('answer', '${ev['text'] ?? ''}');
    case 'declined':
      return CmdFragment('outcome', '${ev['name']}: ${cmdStepOutcomeLabel('declined')}',
          status: 'declined');
    case 'executed':
      final txid = ev['txid'];
      final detail = txid != null ? ' — ${cmdShort(txid)}' : '';
      return CmdFragment(
          'outcome', '${ev['name']}: ${cmdStepOutcomeLabel('committed')}$detail',
          status: 'committed');
    case 'step_error':
    case 'tool_error':
      final prefix = ev['name'] != null ? '${ev['name']}: ' : '';
      return CmdFragment('error', '$prefix${ev['error']}');
    case 'killed':
      return CmdFragment('error', 'killed — ${ev['reason'] ?? ''}');
    default:
      return null;
  }
}

// ---- the command bar widget ------------------------------------------------

/// Builds a [CommandRouter] wired to the active wallet, subscribing [onEvent] to
/// its event stream. Returns null when no channel/provider is available (the bar
/// then tells the user to connect one). The host owns ALL wiring — provider,
/// tools, the ONE policy/gate, the name resolver, and the read engines.
typedef CommandRouterBuilder = CommandRouter? Function(
    {void Function(Map<String, dynamic> ev)? onEvent});

class CommandBar extends StatefulWidget {
  const CommandBar({super.key, required this.buildRouter, this.enabled = true});

  final CommandRouterBuilder buildRouter;
  final bool enabled;

  @override
  State<CommandBar> createState() => _CommandBarState();
}

class _CommandBarState extends State<CommandBar> {
  final _ctrl = TextEditingController();
  final _scroll = ScrollController();
  final List<CmdFragment> _transcript = [];
  bool _busy = false;

  /// Set when Run is tapped with nothing typed — a designed answer instead of
  /// a dead button.
  String? _inputError;

  @override
  void dispose() {
    _ctrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _append(CmdFragment? f) {
    if (f == null) return;
    setState(() => _transcript.add(f));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _submit() async {
    final text = _ctrl.text.trim();
    if (_busy || !widget.enabled) return;
    if (text.isEmpty) {
      setState(() => _inputError =
          'Type what you want the agent to do — for example "what is my net '
          'worth?".');
      return;
    }
    setState(() {
      _inputError = null;
      _busy = true;
    });
    _append(CmdFragment('you', text));
    _ctrl.clear();
    try {
      final router = widget.buildRouter(onEvent: (ev) => _append(cmdEventFragment(ev)));
      if (router == null) {
        _append(const CmdFragment(
            'error', 'Connect an agent channel first to run commands.'));
      } else {
        final r = await router.run(text);
        // The final query answer / closing note, if the router returned text
        // without a trailing 'text' event.
        if (r.text != null && r.text!.isNotEmpty) {
          final last = _transcript.isNotEmpty ? _transcript.last : null;
          if (last == null || last.kind != 'answer' || last.text != r.text) {
            _append(CmdFragment('answer', r.text!));
          }
        }
      }
    } catch (e) {
      _append(CmdFragment('error', e.toString().replaceFirst('Exception: ', '')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Three example commands, so the first run costs one tap instead of a
  /// paragraph of typing. The chip stays short (a chip cannot wrap, so a long
  /// label would clip at large Dynamic Type sizes); the tap writes the full
  /// example into the field, where the user reads it before running. Examples
  /// of the SYNTAX — never real amounts or real addresses.
  static const _examples = <(String, String)>[
    ('Net worth', 'What is my net worth?'),
    ('Send', 'Send 0.1 ETH to alice.eth'),
    ('Swap', 'Swap 100 USDC to SOL'),
  ];

  @override
  Widget build(BuildContext context) {
    // Deliberately NOT gated on the field being non-empty: a primary action
    // that greys itself out while you are typing is worse than one that tells
    // you what is missing. Empty input is answered inline instead.
    final canRun = widget.enabled && !_busy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!widget.enabled) ...[
          const BkNotice(
            tone: BkTone.warn,
            icon: Icons.power_off_rounded,
            message: 'No agent channel is running, so there is nothing to run '
                'commands against. Start a channel above, then come back here.',
          ),
          BkSpace.gapMd,
        ],
        BkField(
          label: 'Tell the agent what you want',
          controller: _ctrl,
          enabled: widget.enabled && !_busy,
          hintText: 'Send 0.1 ETH to alice.eth',
          helper: 'Plain English. Amounts, assets and names are read back to '
              'you before anything happens.',
          errorText: _inputError,
          textInputAction: TextInputAction.go,
          onChanged: (_) => setState(() => _inputError = null),
          onSubmitted: (_) => _submit(),
        ),
        // Examples are a shortcut INTO the field, never an auto-run: the user
        // still reads what they are about to send. They retire once there is a
        // transcript to read instead.
        if (widget.enabled && _transcript.isEmpty) ...[
          BkSpace.gapMd,
          Wrap(
            spacing: BkSpace.sm,
            runSpacing: BkSpace.sm,
            children: [
              for (final (label, example) in _examples)
                BkChip(
                  label: label,
                  onTap: _busy
                      ? null
                      : () {
                          _ctrl
                            ..text = example
                            ..selection = TextSelection.collapsed(
                                offset: example.length);
                          setState(() => _inputError = null);
                        },
                ),
            ],
          ),
        ],
        BkSpace.gapLg,
        BkButton.primary(
          label: 'Run',
          icon: Icons.play_arrow_rounded,
          loading: _busy,
          onPressed: canRun ? _submit : null,
          disabledReason: 'Start an agent channel first, then run a command.',
        ),
        BkSpace.gapMd,
        const BkNotice(
          tone: BkTone.info,
          icon: Icons.verified_user_outlined,
          message: 'The agent only proposes. Every move of funds is capped and '
              'has to be confirmed by you in the wallet\'s own security sheet.',
        ),
        BkSpace.gapLg,
        const BkSectionHeader(
          title: 'What happened',
          padding: EdgeInsets.only(bottom: BkSpace.sm),
        ),
        BkCard(
          tone: BkCardTone.sunken,
          padding: const EdgeInsets.symmetric(
              horizontal: BkSpace.md, vertical: BkSpace.sm),
          child: _transcript.isEmpty
              ? const BkEmptyState(
                  compact: true,
                  icon: Icons.terminal_rounded,
                  headline: 'Nothing run yet',
                  body: 'Each step the agent proposes shows up here with its '
                      'outcome — confirmed, declined or blocked.',
                )
              : ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 200),
                  child: ListView.builder(
                    controller: _scroll,
                    shrinkWrap: true,
                    itemCount: _transcript.length,
                    itemBuilder: (_, i) => _row(_transcript[i]),
                  ),
                ),
        ),
      ],
    );
  }

  /// One transcript fragment as a row. The MAPPING from router event to
  /// fragment stays in the pure functions above (shared with the tests); this
  /// only decides how a fragment looks.
  Widget _row(CmdFragment f) {
    switch (f.kind) {
      case 'you':
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('You asked', style: BkType.labelSm),
              const SizedBox(height: BkSpace.xxs),
              // Quoted verbatim so the user can see EXACTLY what was parsed.
              Text('\u201C${f.text}\u201D', style: BkType.body),
            ],
          ),
        );

      case 'intent':
        // Jargon out, plain words in: an "ACTION" is something that needs a
        // confirmation; a "QUERY" is a read-only question.
        final isAction = f.text == 'ACTION';
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
          child: Align(
            alignment: Alignment.centerLeft,
            child: BkBadge(
              label: isAction ? 'Needs your confirmation' : 'Read-only answer',
              tone: isAction ? BkTone.brand : BkTone.neutral,
              icon: isAction
                  ? Icons.lock_outline_rounded
                  : Icons.search_rounded,
            ),
          ),
        );

      case 'plan':
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(f.text, style: BkType.labelSm),
              BkSpace.gapSm,
              for (var i = 0; i < f.planLines.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: BkSpace.sm),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 22,
                        child: Text('${i + 1}.', style: BkType.amountSm),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(f.planLines[i], style: BkType.body),
                            const SizedBox(height: BkSpace.xs),
                            const BkBadge(
                              label: 'Awaiting your confirmation',
                              tone: BkTone.warn,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        );

      case 'resolved':
        // Anti-spoofing: the name the user typed next to the address it really
        // resolved to, in tabular mono so it can be compared character by
        // character.
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: BkSpace.xxs),
                child: Icon(Icons.alternate_email_rounded,
                    size: 14, color: Bk.textTertiary),
              ),
              BkSpace.hSm,
              Expanded(child: SelectableText(f.text, style: BkType.mono)),
            ],
          ),
        );

      case 'outcome':
        final tone = f.status == 'committed'
            ? BkTone.good
            : f.status == 'error'
                ? BkTone.bad
                : BkTone.neutral;
        final icon = f.status == 'committed'
            ? Icons.check_circle_outline_rounded
            : f.status == 'error'
                ? Icons.block_rounded
                : Icons.do_not_disturb_on_outlined;
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: BkSpace.xxs),
                child: Icon(icon, size: 16, color: _toneFg(tone)),
              ),
              BkSpace.hSm,
              Expanded(
                child: Text(
                  f.text,
                  style: BkType.body.copyWith(
                      fontWeight: FontWeight.w600, color: _toneFg(tone)),
                ),
              ),
            ],
          ),
        );

      case 'error':
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: BkSpace.xxs),
                child: Icon(Icons.error_outline_rounded,
                    size: 16, color: Bk.statusBad),
              ),
              BkSpace.hSm,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(f.text,
                        style:
                            BkType.body.copyWith(color: Bk.statusBad)),
                    const SizedBox(height: BkSpace.xxs),
                    const Text('Nothing was signed. Rephrase the command and '
                        'run it again.', style: BkType.caption),
                  ],
                ),
              ),
            ],
          ),
        );

      case 'answer':
      default:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
          child: SelectableText(f.text, style: BkType.body),
        );
    }
  }

  static Color _toneFg(BkTone t) => switch (t) {
        BkTone.good => Bk.statusGood,
        BkTone.bad => Bk.statusBad,
        BkTone.warn => Bk.statusWarn,
        BkTone.info => Bk.statusInfo,
        BkTone.brand => Bk.brand,
        BkTone.neutral => Bk.textSecondary,
      };
}
