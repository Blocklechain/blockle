// ui/motion.dart — motion + haptics helpers for the Blockle design system.
//
// Two jobs:
//   1. Make "respect reduced motion" the easy path. Every animation in the kit
//      goes through [bkDur] / [BkMotion.of], which collapse to zero duration
//      when the user has Reduce Motion on (MediaQuery.disableAnimations).
//   2. Make haptics consistent. A tap feels the same everywhere, success feels
//      different from failure, and destructive actions get a heavier knock.
//
// Durations and curves themselves live in `tokens.dart` (BkDur / BkCurve).
library;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'tokens.dart';

/// True when the user asked the OS to reduce motion (iOS: Settings →
/// Accessibility → Motion → Reduce Motion), or when the platform has animations
/// disabled for any other reason.
bool bkReducedMotion(BuildContext context) =>
    MediaQuery.maybeDisableAnimationsOf(context) ?? false;

/// Clamps [d] to zero when reduced motion is on. Use this for EVERY duration
/// handed to an implicit animation or controller inside a widget build.
///
/// ```dart
/// AnimatedContainer(duration: bkDur(context, BkDur.base), ...)
/// ```
Duration bkDur(BuildContext context, Duration d) =>
    bkReducedMotion(context) ? Duration.zero : d;

/// Motion settings resolved for the current context. Handy when a widget needs
/// several values at once.
class BkMotion {
  final bool reduced;
  const BkMotion._(this.reduced);

  factory BkMotion.of(BuildContext context) =>
      BkMotion._(bkReducedMotion(context));

  Duration get xfast => reduced ? Duration.zero : BkDur.xfast;
  Duration get fast => reduced ? Duration.zero : BkDur.fast;
  Duration get base => reduced ? Duration.zero : BkDur.base;
  Duration get slow => reduced ? Duration.zero : BkDur.slow;

  /// When reduced, never translate — only cross-fade.
  double get slideFactor => reduced ? 0.0 : 1.0;
}

/// The app's haptic vocabulary. Kept deliberately small so a feeling means one
/// thing. No-ops on platforms without haptics; never awaited by callers.
///
/// Use when NOT to: do not fire a haptic on scroll, on every keystroke, or on
/// something the user did not initiate.
class BkHaptics {
  BkHaptics._();

  static bool _enabled = true;

  /// Global off switch (e.g. a Settings toggle can call this). Presentation
  /// only — nothing else changes.
  static void setEnabled(bool v) => _enabled = v;

  static bool get _ok =>
      _enabled &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  /// A normal button press.
  static void tap() {
    if (_ok) HapticFeedback.lightImpact();
  }

  /// Moving between options: segmented control, picker, chip.
  static void select() {
    if (_ok) HapticFeedback.selectionClick();
  }

  /// A thing finished and it worked (tx broadcast, copy done).
  static void success() {
    if (_ok) HapticFeedback.mediumImpact();
  }

  /// A thing was refused or failed. Paired with a visible message, always.
  static void failure() {
    if (_ok) HapticFeedback.vibrate();
  }

  /// A destructive or irreversible step is about to happen. Heavier on
  /// purpose: the body should notice before the thumb commits.
  static void warn() {
    if (_ok) HapticFeedback.heavyImpact();
  }
}

/// Fade (and optionally rise) content in once, on first build. Used for the
/// balance block and for content arriving after a load.
///
/// Use when NOT to: inside a scrolling list — per-row entrance animations make
/// a wallet feel slow and cheap.
class BkFadeIn extends StatefulWidget {
  final Widget child;
  final Duration duration;
  final Duration delay;

  /// Vertical offset the child rises from, in logical pixels. Ignored under
  /// reduced motion.
  final double rise;

  const BkFadeIn({
    super.key,
    required this.child,
    this.duration = BkDur.slow,
    this.delay = Duration.zero,
    this.rise = 8,
  });

  @override
  State<BkFadeIn> createState() => _BkFadeInState();
}

class _BkFadeInState extends State<BkFadeIn> {
  bool _shown = false;

  @override
  void initState() {
    super.initState();
    if (widget.delay == Duration.zero) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _shown = true);
      });
    } else {
      Future<void>.delayed(widget.delay, () {
        if (mounted) setState(() => _shown = true);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final m = BkMotion.of(context);
    final d = m.reduced ? Duration.zero : widget.duration;
    final rise = widget.rise * m.slideFactor;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: _shown ? 1 : 0),
      duration: d,
      curve: BkCurve.emphasized,
      builder: (_, t, child) => Opacity(
        opacity: t.clamp(0.0, 1.0),
        child: Transform.translate(
          offset: Offset(0, rise * (1 - t)),
          child: child,
        ),
      ),
      child: widget.child,
    );
  }
}

/// Cross-fades between two states of the same slot (e.g. value ⇄ skeleton)
/// without a layout jump. Honours reduced motion.
class BkSwap extends StatelessWidget {
  final bool showFirst;
  final Widget first;
  final Widget second;
  final Duration duration;

  const BkSwap({
    super.key,
    required this.showFirst,
    required this.first,
    required this.second,
    this.duration = BkDur.base,
  });

  @override
  Widget build(BuildContext context) => AnimatedCrossFade(
        firstChild: first,
        secondChild: second,
        crossFadeState:
            showFirst ? CrossFadeState.showFirst : CrossFadeState.showSecond,
        duration: bkDur(context, duration),
        firstCurve: BkCurve.standard,
        secondCurve: BkCurve.standard,
        sizeCurve: BkCurve.standard,
        alignment: Alignment.centerLeft,
      );
}

/// Scales a child down slightly while pressed. The kit's standard "this is
/// tappable" feedback — quieter and more premium than an ink splash on a card.
///
/// Use when NOT to: on list rows inside a dense table (use a highlight
/// instead) or on anything smaller than [BkSpace.tap].
class BkPressable extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double pressedScale;

  /// Fire the standard tap haptic. Turn off when the caller fires its own
  /// (e.g. a selection click or a destructive warning).
  final bool haptic;
  final String? semanticLabel;

  const BkPressable({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.pressedScale = 0.985,
    this.haptic = true,
    this.semanticLabel,
  });

  @override
  State<BkPressable> createState() => _BkPressableState();
}

class _BkPressableState extends State<BkPressable> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null || widget.onLongPress != null;
    final scale = (_down && enabled && !bkReducedMotion(context))
        ? widget.pressedScale
        : 1.0;
    return Semantics(
      button: enabled,
      label: widget.semanticLabel,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapCancel: enabled ? () => setState(() => _down = false) : null,
        onTapUp: enabled ? (_) => setState(() => _down = false) : null,
        onTap: enabled
            ? () {
                if (widget.haptic) BkHaptics.tap();
                widget.onTap?.call();
              }
            : null,
        onLongPress: widget.onLongPress == null
            ? null
            : () {
                if (widget.haptic) BkHaptics.select();
                widget.onLongPress!.call();
              },
        child: AnimatedScale(
          scale: scale,
          duration: bkDur(context, BkDur.fast),
          curve: BkCurve.standard,
          child: widget.child,
        ),
      ),
    );
  }
}
