// bots_screen_empty_test.dart — REGRESSION GUARD for the "grey screen with no
// active bots" report. Drives the FULL BotsScreen (not just DetailView) through
// a freshly-initialized BotsController with an EMPTY store, then:
//   1) asserts the screen renders (cockpit empty-state) without throwing, and
//   2) asserts the bot DETAIL surface, reached with no bot to show, renders the
//      friendly pick-prompt with a live way out — never a blank/crash frame.
//
// NAVIGATION NOTE: the three-tab bar (one tab of which was an empty "Bot
// detail" until you had selected a bot) was replaced by a cockpit root with
// detail as a PUSHED route, so there is no longer a tab to tap and no
// "selected nothing" tab state. The same guarantee is asserted on the two
// surfaces that now carry it: the cockpit's own no-bots prompt, and DetailView
// asked for a bot that isn't there (the only remaining way to land on detail
// with nothing to show). Both must prompt, and both must offer a live control.
//
// This specifically covers the BotsController.init() path: `_rebuildRunner`
// reads the multichain controller's `late` agent, and a throw there used to
// abort init() so `ready` never flipped true and the whole screen stayed blank.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:blockle_app/screens/bots/detail_view.dart';
import 'package:blockle_app/screens/bots_screen.dart';
import 'package:blockle_app/state/app_state.dart';
import 'package:blockle_app/state/bots_controller.dart';
import 'package:blockle_app/state/multichain_controller.dart';
import 'package:blockle_app/ui/components.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  late BotsController controller;
  late MultichainController mc;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized()
        .defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, (call) async {
      if (call.method == 'readAll') return <String, String>{};
      return null;
    });
    final app = AppState();
    mc = MultichainController(app, GlobalKey<NavigatorState>());
    // NOTE: deliberately do NOT init the multichain controller, so its `agent`
    // late field is uninitialized — exactly the fragile state that must not crash
    // BotsController.init()/the screen.
    controller = BotsController(mc);
    await controller.init();
  });

  tearDownAll(() {
    controller.dispose();
    TestWidgetsFlutterBinding.ensureInitialized()
        .defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, null);
  });

  testWidgets('init() completes even with an uninitialized agent', (tester) async {
    expect(controller.ready, isTrue);
  });

  testWidgets('BotsScreen renders + Bot detail tab shows the pick-prompt (no bots)',
      (tester) async {
    // A realistically tall phone surface so the cockpit's scroll content lays out
    // fully — isolating this guard to CRASHES (the init/listener throw), not the
    // release-safe RenderFlex overflow a 800x600 default surface would trip.
    await tester.binding.setSurfaceSize(const Size(430, 2200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ChangeNotifierProvider<MultichainController>.value(
          value: mc,
          child: ChangeNotifierProvider<BotsController>.value(
            value: controller,
            child: const BotsScreen(),
          ),
        ),
      ),
    ));
    await tester.pump();

    expect(tester.takeException(), isNull, reason: 'cockpit threw with no bots');

    // The cockpit must PROMPT a user with no bots, not render a blank frame —
    // a headline, an explanation of what a bot does, and a live control that
    // takes them there.
    final prompt = find.byWidgetPredicate(
      (w) => w is BkEmptyState && w.headline == 'Create your first bot',
    );
    expect(prompt, findsOneWidget, reason: 'no pick-prompt for a user with no bots');
    final promptState = tester.widget<BkEmptyState>(prompt);
    expect(promptState.body, contains('Pick a starting point'),
        reason: 'pick-prompt no longer says what to do');
    expect(promptState.actionLabel, 'Create a bot');
    expect(promptState.onAction, isNotNull,
        reason: 'pick-prompt action is dead, so the prompt leads nowhere');

    // The DETAIL surface with no bot to show (the replacement for the old
    // nothing-selected tab): must prompt, never blank/crash, and must offer a
    // way back to the list that ACTUALLY GOES BACK.
    //
    // The wording is pinned, not merely non-empty. "There is a headline" is
    // satisfied by a stack trace, by "Error", by "null" — by every frame this
    // test exists to forbid. The named strings are the guarantee.
    var wentBack = 0;
    await tester.pumpWidget(MaterialApp(
      home: DetailView(
        controller: controller,
        botId: 'no-such-bot',
        onBack: () => wentBack++,
        onClonedTo: (_) {},
      ),
    ));
    await tester.pump();

    expect(tester.takeException(), isNull,
        reason: 'bot detail threw with no bot selected');
    final detailPrompt = find.byType(BkEmptyState);
    expect(detailPrompt, findsOneWidget,
        reason: 'bot detail rendered no prompt with no bot to show');
    final detailState = tester.widget<BkEmptyState>(detailPrompt);
    expect(detailState.headline, 'This bot is gone',
        reason: 'bot detail no longer explains the missing bot in plain words');
    expect(detailState.body, contains('deleted'),
        reason: 'bot detail prompt does not say why the bot is not there');
    expect(detailState.body, contains('Your other bots are unaffected'),
        reason: 'a missing bot must not read as "your bots are gone"');
    expect(detailState.actionLabel, 'Back to your bots');
    expect(detailState.onAction, isNotNull,
        reason: 'bot detail prompt offers no way back');

    // ...and the way back is live, not decoration.
    await tester.tap(find.text('Back to your bots').last);
    await tester.pump();
    expect(wentBack, 1,
        reason: 'the prompt\'s action rendered but did nothing');

    controller.runner.stopScheduler();
  });
}
