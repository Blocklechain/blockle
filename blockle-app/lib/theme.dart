import 'package:flutter/material.dart';

/// Blockle brand palette + Material theme. Dark, violet-accented, matching the
/// browser extension's look — tuned for a sleek, modern, high-contrast feel.
///
/// This class is the app's ONE token source. Prefer the *semantic* roles below
/// (`textPrimary`, `bgRaised`, `borderHair`, `statusGood`, …) over the raw
/// palette names in new code: a role says what a colour is FOR, which is what
/// keeps 58 surfaces looking like one app. The raw names are kept because
/// existing screens reference them, and the roles alias the same values — there
/// is deliberately no second palette.
///
/// Spacing / radius / duration / type-role tokens live in `lib/ui/tokens.dart`
/// (`BkSpace`, `BkRadius`, `BkDur`, `BkCurve`, `BkType`) and the component kit
/// lives in `lib/ui/components.dart`. See `lib/ui/README.md`.
class Bk {
  // ---------------------------------------------------------------------------
  // RAW PALETTE (violet-biased neutrals, not pure grey). Kept for back-compat.
  // ---------------------------------------------------------------------------
  static const bg = Color(0xFF0B0B14);
  static const bg2 = Color(0xFF11111F);
  static const surface = Color(0xFF17172B);
  static const surface2 = Color(0xFF1F1F38);
  // A slightly lifted surface for nested/elevated chips & tiles.
  static const surface3 = Color(0xFF26263F);
  static const border = Color(0xFF2A2A45);
  // Hairline border for quiet separators (softer than `border`).
  static const line = Color(0xFF20203A);

  static const accent = Color(0xFF7C5CFF);
  static const accent2 = Color(0xFF37E0C8);
  // A faint accent wash for selected/active fills.
  static const accentGhost = Color(0x1F7C5CFF);
  static const text = Color(0xFFECECF5);
  static const muted = Color(0xFF9A9AB5);
  // A dimmer tier for captions / tertiary text. Lifted from #6C6C86 so caption
  // text clears ~4.8:1 on `bg` — the old value failed on the darkest surfaces.
  static const faint = Color(0xFF7E7E99);
  static const good = Color(0xFF4ADE80);
  static const bad = Color(0xFFFB7185);
  static const warn = Color(0xFFF5A524);

  // ---------------------------------------------------------------------------
  // SEMANTIC COLOUR ROLES — use these in new code.
  // ---------------------------------------------------------------------------

  // Text. Four tiers, strictly ordered by importance. Never invent a fifth.
  /// Headlines, amounts, the thing the user came for.
  static const textPrimary = text;
  /// Supporting copy, subtitles, units.
  static const textSecondary = muted;
  /// Captions, timestamps, hints — never for anything load-bearing.
  static const textTertiary = faint;
  /// Text that sits on top of `accent` / `statusBad` fills.
  static const textOnAccent = Color(0xFFFFFFFF);
  /// Text that sits on top of `accent2` (teal) fills.
  static const textOnAccent2 = Color(0xFF05241F);

  // Grounds. Deeper = further back. A card never sits on a card of equal tone.
  /// The page behind everything (also the scaffold background).
  static const bgBase = bg;
  /// Wells, inputs, inset rows — recessed *below* the page.
  static const bgSunken = Color(0xFF07070E);
  /// Default card / sheet surface.
  static const bgRaised = surface;
  /// A card nested inside a card; input fills.
  static const bgRaised2 = surface2;
  /// Chips, skeletons, drag handles — the highest quiet tone.
  static const bgRaised3 = surface3;
  /// Scrim behind modals and sheets.
  static const scrim = Color(0x9905050C);

  // Borders. Two weights only: a hairline that separates, a line that contains.
  static const borderHair = line;
  static const borderStrong = border;
  static const borderFocus = accent;

  // Brand. Spend this on ONE thing per screen — usually the primary action.
  static const brand = accent;
  static const brandAlt = accent2;
  /// Faint brand fill for selected rows / active chips.
  static const brandWash = accentGhost;
  /// Slightly stronger brand fill for pressed/active states.
  static const brandWash2 = Color(0x3D7C5CFF);

  // Status — deliberately distinct hues from the violet brand, so "it worked"
  // never reads as "it's selected".
  static const statusGood = good;
  static const statusWarn = warn;
  static const statusBad = bad;
  /// Neutral/informational status (sync, pending, read-only notices).
  static const statusInfo = Color(0xFF6FA8FF);
  static const statusGoodWash = Color(0x1F4ADE80);
  static const statusWarnWash = Color(0x1FF5A524);
  static const statusBadWash = Color(0x24FB7185);
  static const statusInfoWash = Color(0x1F6FA8FF);

  // Consistent corner-radius scale used across the app.
  static const rSm = 10.0;
  static const rMd = 14.0;
  static const rLg = 18.0;
  static const rXl = 22.0;
  /// Pills / fully-rounded controls. Clamp with `BorderRadius.circular`.
  static const rFull = 999.0;

  static const gradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFF7C5CFF), Color(0xFF37E0C8)],
  );

  /// Soft, low-spread shadow for cards that want a touch of depth without the
  /// heavy Material elevation tint.
  static const softShadow = [
    BoxShadow(color: Color(0x33000000), blurRadius: 18, offset: Offset(0, 8)),
  ];

  /// Shadow for things that float ABOVE the page: sheets, sticky footers,
  /// menus. Heavier than [softShadow]; never put it on an inline card.
  static const liftShadow = [
    BoxShadow(color: Color(0x5C000000), blurRadius: 32, offset: Offset(0, -2)),
  ];

  /// The brand gradient, but only ever as a HAIRLINE or a small mark — the one
  /// thing this app does not do is a full-bleed violet→blue gradient hero.
  static const gradientLine = LinearGradient(
    colors: [Color(0x007C5CFF), accent, Color(0x0037E0C8)],
    stops: [0.0, 0.5, 1.0],
  );

  static ThemeData theme() {
    const scheme = ColorScheme.dark(
      primary: accent,
      onPrimary: Colors.white,
      secondary: accent2,
      onSecondary: Color(0xFF05241F),
      surface: surface,
      onSurface: text,
      surfaceContainerHighest: surface2,
      outline: border,
      outlineVariant: line,
      error: bad,
      onError: Color(0xFF2A0A0F),
    );
    final base = ThemeData.from(colorScheme: scheme, useMaterial3: true);

    // ---- typography: refined scale (tighter display tracking, airy body) ----
    TextStyle disp(double s, FontWeight w, double ls) =>
        TextStyle(fontSize: s, fontWeight: w, letterSpacing: ls, height: 1.1, color: text);
    final tt = base.textTheme.copyWith(
      displaySmall: disp(34, FontWeight.w800, -0.8),
      headlineMedium: disp(26, FontWeight.w800, -0.6),
      headlineSmall: disp(22, FontWeight.w700, -0.4),
      titleLarge: disp(19, FontWeight.w700, -0.2),
      titleMedium: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, height: 1.25, color: text),
      titleSmall: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, height: 1.3, color: text),
      bodyLarge: const TextStyle(fontSize: 15.5, height: 1.45, color: text),
      bodyMedium: const TextStyle(fontSize: 14, height: 1.45, color: text),
      bodySmall: const TextStyle(fontSize: 12.5, height: 1.4, color: muted),
      labelLarge: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, letterSpacing: 0.1, color: text),
      labelMedium: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 0.4, color: muted),
    ).apply(bodyColor: text, displayColor: text);

    RoundedRectangleBorder rr(double r, [Color? side]) => RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(r),
          side: side == null ? BorderSide.none : BorderSide(color: side),
        );

    return base.copyWith(
      scaffoldBackgroundColor: bg,
      canvasColor: bg,
      dividerColor: line,
      textTheme: tt,
      splashFactory: InkSparkle.splashFactory,
      visualDensity: VisualDensity.standard,
      pageTransitionsTheme: const PageTransitionsTheme(builders: {
        TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
        TargetPlatform.android: FadeForwardsPageTransitionsBuilder(),
      }),

      appBarTheme: const AppBarTheme(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        foregroundColor: text,
        titleTextStyle: TextStyle(
            fontSize: 19, fontWeight: FontWeight.w700, letterSpacing: -0.2, color: text),
      ),

      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surface2,
        hintStyle: const TextStyle(color: faint),
        labelStyle: const TextStyle(color: muted),
        floatingLabelStyle: const TextStyle(color: accent),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(rMd),
          borderSide: const BorderSide(color: border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(rMd),
          borderSide: const BorderSide(color: border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(rMd),
          borderSide: const BorderSide(color: accent, width: 1.6),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(rMd),
          borderSide: const BorderSide(color: bad),
        ),
      ),

      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: accent,
          foregroundColor: Colors.white,
          disabledBackgroundColor: surface3,
          disabledForegroundColor: faint,
          minimumSize: const Size.fromHeight(52),
          elevation: 0,
          shape: rr(rMd),
          textStyle: const TextStyle(
              fontSize: 15.5, fontWeight: FontWeight.w700, letterSpacing: 0.1),
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: accent,
          foregroundColor: Colors.white,
          minimumSize: const Size.fromHeight(52),
          elevation: 0,
          shape: rr(rMd),
          textStyle: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: text,
          minimumSize: const Size.fromHeight(52),
          side: const BorderSide(color: border),
          shape: rr(rMd),
          textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: accent,
          textStyle: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
          shape: rr(rSm),
        ),
      ),

      cardTheme: CardThemeData(
        color: surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: rr(rLg, border),
      ),

      chipTheme: ChipThemeData(
        backgroundColor: surface2,
        selectedColor: accentGhost,
        side: const BorderSide(color: border),
        labelStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: text),
        secondaryLabelStyle: const TextStyle(color: accent),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(rSm)),
      ),

      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((s) =>
              s.contains(WidgetState.selected) ? accentGhost : Colors.transparent),
          foregroundColor: WidgetStateProperty.resolveWith((s) =>
              s.contains(WidgetState.selected) ? accent : muted),
          side: const WidgetStatePropertyAll(BorderSide(color: border)),
          textStyle: const WidgetStatePropertyAll(
              TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          shape: WidgetStatePropertyAll(
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(rSm))),
        ),
      ),

      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.selected) ? Colors.white : muted),
        trackColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.selected) ? accent : surface3),
        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
      sliderTheme: const SliderThemeData(
        activeTrackColor: accent,
        inactiveTrackColor: surface3,
        thumbColor: accent,
        overlayColor: accentGhost,
        trackHeight: 4,
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.selected) ? accent : Colors.transparent),
        side: const BorderSide(color: border, width: 1.5),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),

      dividerTheme: const DividerThemeData(color: line, thickness: 1, space: 1),
      listTileTheme: const ListTileThemeData(
        iconColor: muted,
        textColor: text,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(rMd))),
      ),

      dialogTheme: DialogThemeData(
        backgroundColor: surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: rr(rXl, border),
        titleTextStyle: const TextStyle(
            fontSize: 18, fontWeight: FontWeight.w700, letterSpacing: -0.2, color: text),
        contentTextStyle: const TextStyle(fontSize: 14, height: 1.45, color: muted),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: Radius.circular(rXl))),
        showDragHandle: true,
        dragHandleColor: surface3,
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: surface2,
        contentTextStyle: const TextStyle(color: text, fontWeight: FontWeight.w500),
        actionTextColor: accent,
        behavior: SnackBarBehavior.floating,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(rMd)),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
            color: surface3, borderRadius: BorderRadius.circular(rSm)),
        textStyle: const TextStyle(color: text, fontSize: 12),
      ),
      tabBarTheme: const TabBarThemeData(
        labelColor: accent,
        unselectedLabelColor: muted,
        indicatorColor: accent,
        dividerColor: Colors.transparent,
        labelStyle: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: accent,
        linearTrackColor: surface3,
        circularTrackColor: Colors.transparent,
      ),
      iconTheme: const IconThemeData(color: text),
      scrollbarTheme: const ScrollbarThemeData(
        thumbColor: WidgetStatePropertyAll(surface3),
        radius: Radius.circular(8),
        thickness: WidgetStatePropertyAll(4),
      ),
    );
  }
}

const kMono = TextStyle(
    fontFamily: 'monospace', fontSize: 13, letterSpacing: 0.2, color: Bk.text);
