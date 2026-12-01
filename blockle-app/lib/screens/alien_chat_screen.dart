// alien_chat_screen.dart — BLOCKLE ALIEN CHAT: the in-app AI, for real.
//
// Two brains, both private-by-design:
//   • ON-DEVICE — download Gemma 3 1B (int4, ~550 MB) through the app and chat
//     with it fully offline; nothing you type leaves the phone.
//   • HOSTED (free) — Blockle's keyless gateway (anonymous, rate-limited
//     session; no API key, no account required).
//
// Every reply is grounded with the wallet's built-in RAG corpus (rag.dart), so
// the Alien actually knows Blockle: the gate, bots, Blockshot, the Drip,
// liquidity, security. It can RECOMMEND and suggest SMALL ACTIONS — rendered
// as tappable chips (open a tab, start a PAPER bot). Actions only ever run on
// YOUR tap, and the only bot it can create is paper + within the normal engine
// rules. The LLM can never move funds (the gate is not reachable from here).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../agent/on_device_llm.dart';
import '../agent/providers.dart' as pv;
import '../agent/rag.dart' as rag;
import '../services/agent_service.dart' show httpProviderFetch;
import '../state/app_state.dart';
import '../state/bots_controller.dart';
import '../theme.dart';
import '../ui/components.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';

enum _Brain { onDevice, hosted }

class _Msg {
  _Msg(this.role, this.text, {this.actions = const []});
  final String role; // 'user' | 'alien' | 'info'
  final String text;
  final List<String> actions;
}

// Tag -> (button label, HomeScreen._pages index). These indices are a SECOND
// copy of the navigation order, so they have to move whenever that list does:
// removing Liquidity (6) shifted Blockshot 7->6, and this map still said 7 —
// which would have opened Alien when asked for Blockshot, and Blockshot when
// asked for Liquidity. A wrong index here fails silently, landing the user on
// a plausible-looking wrong page, so it is worth re-checking against
// HomeScreen._pages any time that list changes.
const _kActions = {
  'open_bots': ('Open Bots', 2),
  'open_blockshot': ('Open Blockshot', 6),
  'open_drip': ('Open the Drip', -1), // via settings route; handled specially
  'open_portfolio': ('Open Portfolio', 5),
  'open_wallet': ('Open Wallet', 0),
};

const _system = '''
You are Blockle Alien, the in-wallet AI of the Blockle non-custodial wallet.
Be concise, concrete and friendly. Ground every answer in the CONTEXT below;
if the context does not cover it, say so honestly. NEVER ask for or accept a
seed phrase, password or private key. You cannot move funds: every value move
needs the user's explicit confirmation through the wallet's security gate.
Prices of BLOCK and BLOCK-20 tokens are quoted in BLOCK, never USD.

When (and only when) an action genuinely helps, end your reply with one or two
of these tags on their own line, nothing else on it:
ACTION:open_bots  ACTION:open_blockshot  ACTION:open_drip
ACTION:open_portfolio  ACTION:open_wallet  ACTION:paper_dca
(paper_dca starts a PAPER-money DCA bot — never real funds.)
''';

class AlienChatScreen extends StatefulWidget {
  const AlienChatScreen({super.key});
  @override
  State<AlienChatScreen> createState() => _AlienChatScreenState();
}

class _AlienChatScreenState extends State<AlienChatScreen> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final List<_Msg> _msgs = [
    _Msg('alien',
        "Hey — I'm the Blockle Alien. Ask me anything about this wallet: bots, "
        'Blockshot launches, the daily Drip, liquidity, security. I can also '
        'take you places or spin up a paper bot to practice with.'),
  ];
  _Brain _brain = _Brain.hosted;
  bool _busy = false;
  pv.HostedProvider? _hosted;

  @override
  void initState() {
    super.initState();
    OnDeviceLlm.instance.init();
    OnDeviceLlm.instance.addListener(_onLlm);
  }

  void _onLlm() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    OnDeviceLlm.instance.removeListener(_onLlm);
    super.dispose();
  }

  Future<pv.HostedProvider> _hostedProvider() async {
    if (_hosted != null) return _hosted!;
    // Anonymous keyless session: rate-limited free tier, no account, no key.
    final sess = await pv.hostedSession(
        fetch: httpProviderFetch, gatewayUrl: pv.defaultGatewayUrl, anon: true);
    _hosted = pv.HostedProvider(
      gatewayUrl: pv.defaultGatewayUrl,
      sessionToken: '${sess['sessionToken']}',
      fetch: httpProviderFetch,
      refresh: () async {
        final s = await pv.hostedSession(
            fetch: httpProviderFetch, gatewayUrl: pv.defaultGatewayUrl, anon: true);
        return '${s['sessionToken']}';
      },
    );
    return _hosted!;
  }

  String _grounding(String query) {
    final docs = rag.retrieve(query, k: 4);
    final b = StringBuffer('CONTEXT (Blockle wallet facts):\n');
    for (final d in docs) {
      b.writeln('- ${d['title']}: ${d['text']}');
    }
    return b.toString();
  }

  (String, List<String>) _parseActions(String out) {
    final actions = <String>[];
    final lines = out.split('\n').where((l) {
      final m = RegExp(r'^\s*ACTION:([a-z_]+)\s*$').firstMatch(l);
      if (m == null) return true;
      final a = m.group(1)!;
      if (_kActions.containsKey(a) || a == 'paper_dca') actions.add(a);
      return false;
    }).toList();
    return (lines.join('\n').trim(), actions);
  }

  Future<void> _send() async {
    final q = _input.text.trim();
    if (q.isEmpty || _busy) return;
    _input.clear();
    setState(() {
      _msgs.add(_Msg('user', q));
      _busy = true;
    });
    _autoScroll();
    try {
      final context6 = _msgs
          .where((m) => m.role != 'info')
          .toList()
          .reversed
          .take(7)
          .toList()
          .reversed
          .map((m) => '${m.role == 'user' ? 'User' : 'Alien'}: ${m.text}')
          .join('\n');
      final prompt = '${_grounding(q)}\nRecent conversation:\n$context6\nUser: $q\nAlien:';
      String out;
      if (_brain == _Brain.onDevice) {
        out = await OnDeviceLlm.instance.generate(system: _system, prompt: prompt);
      } else {
        final p = await _hostedProvider();
        final r = await p.turn(system: '$_system\n${_grounding(q)}', messages: [
          for (final m in _msgs.where((m) => m.role != 'info').toList().reversed.take(7).toList().reversed)
            {'role': m.role == 'user' ? 'user' : 'assistant', 'content': m.text},
        ]);
        out = '${r['text'] ?? ''}';
        if (out.isEmpty) throw Exception('the hosted brain returned nothing — try again');
      }
      final (text, actions) = _parseActions(out);
      setState(() {
        _msgs.add(_Msg('alien', text.isEmpty ? '…' : text, actions: actions));
        _busy = false;
      });
    } catch (e) {
      setState(() {
        // A failure is a DESIGNED state, not a grey line of text: it says what
        // broke and offers the one action that fixes it.
        _msgs.add(_Msg(
          'error',
          e.toString().replaceFirst('Exception: ', ''),
          actions: _brain == _Brain.onDevice ? const ['use_hosted'] : const [],
        ));
        _busy = false;
      });
    }
    _autoScroll();
  }

  void _runAction(String a) {
    BkHaptics.select();
    if (a == 'use_hosted') {
      setState(() => _brain = _Brain.hosted);
      bkSnack(context, 'Switched to the free hosted brain',
          tone: BkTone.good, fix: 'Ask your question again.');
      return;
    }
    final app = context.read<AppState>();
    if (a == 'paper_dca') {
      final bots = context.read<BotsController>();
      try {
        final bot = bots.createFromTemplate('conservative_dca', pair: 'SOL/USDC');
        bots.enablePaper(bot.id, allocationUsd: 100);
        setState(() => _msgs.add(_Msg('info',
            'Started a PAPER DCA bot on SOL/USDC with a \$100 practice allocation — '
            'no real funds. Watch it on the Bots tab.')));
        app.setTab(2);
      } catch (e) {
        setState(() => _msgs.add(_Msg('info', 'Could not start the paper bot: $e')));
      }
      return;
    }
    final t = _kActions[a];
    if (t == null) return;
    if (a == 'open_drip') {
      app.setTab(4); // Settings hosts the Drip entry
      setState(() => _msgs.add(_Msg('info', 'The Drip lives in Settings — tap "Blockle Drip".')));
      return;
    }
    app.setTab(t.$2);
  }

  void _autoScroll() {
    Future.delayed(BkDur.xfast, () {
      if (!mounted || !_scroll.hasClients) return;
      final to = _scroll.position.maxScrollExtent + 120;
      if (bkReducedMotion(context)) {
        _scroll.jumpTo(to);
      } else {
        _scroll.animateTo(to, duration: BkDur.base, curve: BkCurve.standard);
      }
    });
  }

  Future<void> _deleteModel(OnDeviceLlm llm) async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Delete the on-device model?',
      message: 'The ~${llm.model.sizeMb} MB model file is removed from this '
          'phone and offline answers stop working.',
      consequence: 'You would have to download it again over Wi-Fi.',
      confirmLabel: 'Delete the model',
      cancelLabel: 'Keep it',
    );
    if (!ok) return;
    await llm.deleteModel();
    if (!mounted) return;
    setState(() => _brain = _Brain.hosted);
    bkSnack(context, 'Model deleted', tone: BkTone.good);
  }

  /// Starter topics, shown only on a fresh conversation so the first ask costs
  /// one tap. The chip is a short topic (a chip cannot wrap, so it must stay
  /// short at any Dynamic Type size); tapping it writes the full question into
  /// the composer, where the user reads it before sending. Questions ABOUT this
  /// app — nothing invented.
  static const _starters = <(String, String)>[
    ('Bots', 'What can the bots do?'),
    ('Security', 'How does the security gate work?'),
    ('The Drip', 'What is the daily Drip?'),
  ];

  @override
  Widget build(BuildContext context) {
    final llm = OnDeviceLlm.instance;
    final onDevice = _brain == _Brain.onDevice;
    final blocked = onDevice && !llm.hasModelFile;
    final canSend = !_busy && !blocked && _input.text.trim().isNotEmpty;

    return BkScaffold(
      title: 'Blockle Alien',
      largeTitle: false,
      showBack: false,
      padded: false,
      footer: _composer(canSend: canSend, blocked: blocked),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // WHICH BRAIN. Two views of the same conversation, so a segmented
          // control — not two mystery pills.
          Padding(
            padding: const EdgeInsets.fromLTRB(
                BkSpace.page, 0, BkSpace.page, BkSpace.sm),
            child: BkSegmented<_Brain>(
              value: _brain,
              onChanged: (b) => setState(() => _brain = b),
              segments: const [
                BkSegment(
                    value: _Brain.hosted,
                    label: 'Free hosted',
                    icon: Icons.cloud_outlined),
                BkSegment(
                    value: _Brain.onDevice,
                    label: 'On this phone',
                    icon: Icons.smartphone_rounded),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
                BkSpace.page, 0, BkSpace.page, BkSpace.md),
            child: Text(
              onDevice
                  ? 'Answers are generated on this phone. Nothing you type '
                      'leaves the device.'
                  : 'Blockle hosts this one, free and anonymous — no account, '
                      'no API key.',
              style: BkType.caption,
            ),
          ),
          if (onDevice && !llm.hasModelFile)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  BkSpace.page, 0, BkSpace.page, BkSpace.md),
              child: llm.status == OnDeviceStatus.downloading
                  ? _progressCard(llm)
                  : _downloadCard(llm),
            )
          else if (onDevice)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                  BkSpace.page, 0, BkSpace.page, BkSpace.md),
              child: _installedCard(llm),
            ),
          Expanded(
            child: ListView.builder(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(
                  BkSpace.page, BkSpace.xs, BkSpace.page, BkSpace.md),
              itemCount: _msgs.length + (_busy ? 1 : 0) + 1,
              itemBuilder: (_, i) {
                if (i < _msgs.length) return _bubble(_msgs[i]);
                if (_busy && i == _msgs.length) return _typing();
                return _starterRow();
              },
            ),
          ),
        ],
      ),
    );
  }

  /// Tap-to-ask starters. Only on a fresh conversation, and they fill the
  /// composer rather than firing on their own.
  Widget _starterRow() {
    if (_msgs.length > 1 || _busy) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: BkSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Ask me about', style: BkType.labelSm),
          BkSpace.gapSm,
          Wrap(
            spacing: BkSpace.sm,
            runSpacing: BkSpace.sm,
            children: [
              for (final (label, question) in _starters)
                BkChip(
                  label: label,
                  onTap: () {
                    _input
                      ..text = question
                      ..selection =
                          TextSelection.collapsed(offset: question.length);
                    setState(() {});
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// The composer: one field, one obvious Send, both inside the sticky footer
  /// so the thumb always reaches them.
  Widget _composer({required bool canSend, required bool blocked}) =>
      // IntrinsicHeight: a sticky footer is laid out with a LOOSE height, and
      // a label-above field is a Column — without this it would stretch to the
      // whole screen and squeeze the transcript to nothing.
      IntrinsicHeight(
        child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: BkField(
              label: 'Ask the Alien',
              controller: _input,
              enabled: !blocked,
              hintText: blocked
                  ? 'Download the model, or switch to Free hosted'
                  : 'Anything about this wallet…',
              textInputAction: TextInputAction.send,
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _send(),
            ),
          ),
          BkSpace.hSm,
          BkButton.primary(
            label: 'Send',
            icon: Icons.arrow_upward_rounded,
            size: BkButtonSize.compact,
            expand: false,
            loading: _busy,
            onPressed: canSend ? _send : null,
            disabledReason: blocked
                ? 'Download the on-device model, or switch to Free hosted.'
                : 'Type a question first.',
          ),
        ],
      ));

  Widget _downloadCard(OnDeviceLlm llm) => BkCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const BkIconBadge(
                  iconName: 'download',
                  icon: Icons.download_rounded,
                  color: Bk.brand,
                  fill: Bk.brandWash,
                ),
                BkSpace.hMd,
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(llm.model.name, style: BkType.titleSm),
                      const SizedBox(height: BkSpace.xxs),
                      Text('Download size about ${llm.model.sizeMb} MB',
                          style: BkType.amountSm),
                    ],
                  ),
                ),
              ],
            ),
            BkSpace.gapMd,
            const Text(
              'Runs entirely on this phone — nothing you type leaves the '
              'device. Download once over Wi-Fi; you can delete it any time.',
              style: BkType.bodySm,
            ),
            if (llm.error != null) ...[
              BkSpace.gapMd,
              BkErrorBanner(
                message: "The download didn't finish",
                fix: 'Check your Wi-Fi and start it again, or use the free '
                    'hosted brain in the meantime.',
                detail: llm.error,
                onRetry: () => llm.download(),
              ),
            ],
            BkSpace.gapLg,
            BkButton.primary(
              label: 'Download the model',
              icon: Icons.download_rounded,
              onPressed: () => llm.download(),
            ),
          ],
        ),
      );

  Widget _progressCard(OnDeviceLlm llm) => BkCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('Downloading ${llm.model.name}',
                      style: BkType.titleSm),
                ),
                BkSpace.hMd,
                Text('${(llm.progress * 100).toStringAsFixed(0)}%',
                    style: BkType.amount),
              ],
            ),
            BkSpace.gapMd,
            ClipRRect(
              borderRadius: BkRadius.brSm,
              child: LinearProgressIndicator(
                value: llm.progress,
                minHeight: 8,
                backgroundColor: Bk.bgSunken,
                valueColor: const AlwaysStoppedAnimation(Bk.brand),
              ),
            ),
            BkSpace.gapSm,
            const Text(
              'Keep this screen open on Wi-Fi. You can chat with the free '
              'hosted brain while it finishes.',
              style: BkType.caption,
            ),
          ],
        ),
      );

  /// Once the model is on the phone, the card stops selling the download and
  /// starts offering the one thing the copy promised: deleting it.
  Widget _installedCard(OnDeviceLlm llm) => BkCard(
        tone: BkCardTone.nested,
        padding: const EdgeInsets.symmetric(
            horizontal: BkSpace.md, vertical: BkSpace.sm),
        child: Row(
          children: [
            const BkIconBadge(
              iconName: 'shield',
              icon: Icons.smartphone_rounded,
              color: Bk.statusGood,
              fill: Bk.statusGoodWash,
              size: 32,
            ),
            BkSpace.hMd,
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(llm.model.name, style: BkType.titleSm),
                  const SizedBox(height: BkSpace.xxs),
                  const Text('On this phone · works offline',
                      style: BkType.caption),
                ],
              ),
            ),
            BkIconButton(
              icon: Icons.delete_outline_rounded,
              tooltip: 'Delete the on-device model',
              destructive: true,
              onPressed: () => _deleteModel(llm),
            ),
          ],
        ),
      );

  Widget _typing() => Padding(
        padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
        child: Row(
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: Bk.bgRaised,
                borderRadius: BorderRadius.circular(BkRadius.lg),
                border: Border.all(color: Bk.borderHair),
              ),
              child: const Padding(
                padding: EdgeInsets.symmetric(
                    horizontal: BkSpace.lg, vertical: BkSpace.md),
                child: SizedBox(width: 28, height: 10, child: _Dots()),
              ),
            ),
            BkSpace.hSm,
            const Text('Thinking…', style: BkType.caption),
          ],
        ),
      );

  Widget _bubble(_Msg m) {
    if (m.role == 'error') {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
        child: BkErrorBanner(
          message: _brain == _Brain.onDevice
              ? "The on-device brain couldn't answer"
              : "The hosted brain couldn't answer",
          fix: m.actions.contains('use_hosted')
              ? 'Switch to the free hosted brain, or ask again.'
              : 'Ask again in a moment — the free tier is rate-limited.',
          detail: m.text,
          actionLabel: m.actions.contains('use_hosted')
              ? 'Use the free hosted brain'
              : null,
          onAction: m.actions.contains('use_hosted')
              ? () => _runAction('use_hosted')
              : null,
        ),
      );
    }

    if (m.role == 'info') {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: BkSpace.sm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.only(top: BkSpace.xxs),
              child: Icon(Icons.info_outline_rounded,
                  size: 14, color: Bk.textTertiary),
            ),
            BkSpace.hSm,
            Expanded(child: Text(m.text, style: BkType.caption)),
          ],
        ),
      );
    }

    final mine = m.role == 'user';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: BkSpace.xs),
      child: Column(
        crossAxisAlignment:
            mine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          Container(
            constraints: BoxConstraints(
                maxWidth: MediaQuery.sizeOf(context).width * 0.82),
            padding: const EdgeInsets.symmetric(
                horizontal: BkSpace.lg, vertical: BkSpace.md),
            decoration: BoxDecoration(
              color: mine ? Bk.brandWash : Bk.bgRaised,
              borderRadius: BorderRadius.only(
                topLeft: const Radius.circular(BkRadius.lg),
                topRight: const Radius.circular(BkRadius.lg),
                bottomLeft: Radius.circular(mine ? BkRadius.lg : BkSpace.xs),
                bottomRight: Radius.circular(mine ? BkSpace.xs : BkRadius.lg),
              ),
              border:
                  Border.all(color: mine ? Bk.brandWash2 : Bk.borderHair),
            ),
            child: SelectableText(m.text, style: BkType.body),
          ),
          if (m.actions.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: BkSpace.sm),
              child: Wrap(
                spacing: BkSpace.sm,
                runSpacing: BkSpace.sm,
                alignment: mine ? WrapAlignment.end : WrapAlignment.start,
                children: [
                  for (final a in m.actions)
                    BkChip(
                      label: a == 'paper_dca'
                          ? 'Start a practice DCA bot'
                          : (_kActions[a]?.$1 ?? a),
                      icon: a == 'paper_dca'
                          ? Icons.science_outlined
                          : Icons.north_east_rounded,
                      onTap: () => _runAction(a),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _Dots extends StatefulWidget {
  const _Dots();
  @override
  State<_Dots> createState() => _DotsState();
}

class _DotsState extends State<_Dots> with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 900))..repeat();
  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Reduce Motion: three still dots instead of a pulse.
    if (bkReducedMotion(context)) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: List.generate(
          3,
          (_) => const DecoratedBox(
            decoration:
                BoxDecoration(color: Bk.textTertiary, shape: BoxShape.circle),
            child: SizedBox(width: 6, height: 6),
          ),
        ),
      );
    }
    return AnimatedBuilder(
        animation: _c,
        builder: (_, __) => Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: List.generate(3, (i) {
            final t = ((_c.value * 3 - i) % 3).clamp(0.0, 1.0);
            return Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Bk.textSecondary.withValues(alpha: 0.35 + 0.65 * (1 - (t - 0.5).abs() * 2).clamp(0.0, 1.0)),
              ),
            );
          }),
        ),
      );
  }
}
