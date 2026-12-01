# Blockle UI kit

One page. Read it before you touch a screen.

```dart
import '../theme.dart';            // Bk  — colour + ThemeData
import '../ui/tokens.dart';        // BkSpace, BkRadius, BkDur, BkCurve, BkElev, BkType
import '../ui/motion.dart';        // bkDur, bkReducedMotion, BkHaptics, BkPressable, BkFadeIn, BkSwap
import '../ui/components.dart';    // everything below
```

---

## The four rules

**1. A BLOCK amount never shows a fiat value.** Not USD, not "≈ $", not derived
via another coin. There is no BLOCK/USD oracle, and this is a standing product
rule. You do not have to remember it: pass `usd:` to `BkAmount` freely — for
BLOCK, any BLOCK‑20 / BLOCK‑20S (including USDB) and wBLOCK the widget drops it
and asserts in debug. If you need to gate a whole section, use
`BkFiat.allowed(chain: …, symbol: …)` or `BkFiat.label(usd, chain: …, symbol: …)`
(returns `null` when fiat is not permitted). `BkUsd` renders nothing at all for
those assets. Always pass `chain:` when you have it — that is how BLOCK‑20
tokens whose symbol is not "BLOCK" are caught.

**2. No raw numbers, no raw hex.** Padding comes from `BkSpace`, corners from
`BkRadius`, durations from `BkDur`, colour from `Bk`'s semantic roles
(`Bk.textPrimary`, `Bk.bgRaised`, `Bk.borderHair`, `Bk.statusGood`…). If a token
is missing, say so — do not invent a second palette.

**3. Numbers get a label and tabular figures.** Use `BkAmount` for money,
`BkKeyValue` for label/value pairs, `BkType.amount*` for anything else numeric.
Never build your own `TextStyle` for a number.

**4. Spend boldness once.** One `BkAmountSize.hero` per screen (the balance),
one primary button per screen, everything else quiet. No gradient hero, no
emoji as iconography, no everything-centred layouts, no accent bars on cards.

Plus the standing ergonomics: plain words over jargon ("Network fee", not "gas
limit"), the primary action in a `BkScaffold(footer:)` so the thumb reaches it,
a designed loading / empty / error state for every surface, and destructive
actions behind `bkConfirmDestructive` with the safe option nearest the thumb.

---

## Tokens

### Space — 8pt rhythm, 4pt half-steps
`BkSpace.xxs 2` · `xs 4` · `sm 8` · `md 12` · `lg 16` (default) · `xl 24` ·
`xxl 32` · `xxxl 48`
Also: `page` (gutter, 16) · `tap` (44, the iOS minimum) · `control` (52) ·
`controlCompact` (44) · `pageInsets` · `cardInsets` · `rowInsets` ·
ready-made gaps `gapXs…gapXxl`, `hXs…hLg`.

### Radius
`BkRadius.sm 10` (chips) · `md 14` (buttons, inputs) · `lg 18` (cards) ·
`xl 22` (sheets) · `full` (pills). Pre-built: `brSm/brMd/brLg/brXl/brFull/brSheet`.

### Time + motion
`BkDur.xfast 90ms` · `fast 140` · `base 200` · `slow 320` · `shimmer 1400`.
`BkCurve.standard` (easeOutCubic) · `emphasized` · `exit` · `settle`.
Always wrap a duration in `bkDur(context, …)` — it returns zero under Reduce
Motion. `bkReducedMotion(context)` / `BkMotion.of(context)` when you need the flag.

### Depth
`BkElev.flat` (default — separate with a hairline) · `card` · `overlay`.

### Type roles
Headings `BkType.display` · `title` · `titleSm`
Copy `body` · `bodySm`
Utility `label` · `labelSm` · `caption` · `mono` (tabular + slashed zero)
Numbers `amountHero` · `amountTitle` · `amount` · `amountSm` · `ticker`
(every number style carries `BkType.tabular`; sizes are unscaled so Dynamic
Type still works — never clamp text in a fixed-height box).

### Colour roles (in `Bk`, lib/theme.dart)
Text `textPrimary` · `textSecondary` · `textTertiary` · `textOnAccent` · `textOnAccent2`
Grounds `bgBase` · `bgSunken` · `bgRaised` · `bgRaised2` · `bgRaised3` · `scrim`
Borders `borderHair` · `borderStrong` · `borderFocus`
Brand `brand` · `brandAlt` · `brandWash` · `brandWash2`
Status `statusGood` · `statusWarn` · `statusBad` · `statusInfo` (+ `…Wash` tints)
The old raw names (`Bk.bg`, `Bk.surface`, `Bk.muted`, …) still work and point at
the same values — use the roles in new code.

---

## Components

| Widget | Use it for | Don't |
| --- | --- | --- |
| `BkScaffold` / `BkScaffold.slivers` | Every page: SafeArea, page gutter, large title, auto back, sticky `footer`, `onRefresh` | Sheets/dialogs; the root tab shell |
| `BkFooterBar` | The one primary action, pinned above the bottom safe area | Two competing primaries |
| `BkCard` (`tone:` raised/nested/sunken/brand/warn/bad) | Grouping genuinely related content | Wrapping every widget — a page of identical rounded rects has no hierarchy |
| `BkTile` / `BkListRow` / `BkTileGroup` | List rows: leading icon, title, subtitle, trailing value, chevron; `BkTileGroup` = inset grouped card with hairlines | A 200-row card (use plain tiles in a sliver list) |
| `BkButton` (`.primary/.secondary/.ghost/.destructive`, `size`, `loading`, `disabledReason`) | Any button; 44pt floor, haptic on press, spinner keeps the label | Whole tappable rows (`BkTile`), icon-only (`BkIconButton`) |
| `BkIconButton` | 44pt header/close/copy actions — `tooltip` is required and doubles as the a11y label | Anything that needs a word |
| `BkField` | Text input with label above, helper, `errorText`, `showPaste`, `onScan`, `mono` for addresses | A choice between options (`BkSegmented`) |
| `BkSheet` / `bkShowSheet` | A focused decision or short form; handle, keyboard insets, safe area | A multi-step workflow (push a route) |
| `bkConfirmDestructive` | Erase, reveal seed, revoke — destructive button above, **Cancel bottom-most where the thumb rests** | Ordinary sends (they go through the app's signing gate) |
| `BkEmptyState` | "Nothing here yet" + why + what to do | A failed load (that's `BkErrorBanner`) |
| `BkSkeleton` / `.text()` / `.tiles()` | Loading, when you know the shape; still block under Reduce Motion | An action in progress (`BkButton(loading: true)`) |
| `BkAmount` / `BkAmount.value()` | Every money number. `size:` hero/title/body/caption, `label`, `sign`, `approximate` | Non-money numbers (block height, counts) |
| `BkUsd` / `BkFiat` | A standalone fiat figure or a fiat guard | Next to a `BkAmount` that already shows fiat |
| `BkKeyValue` | Label/value pairs on confirm + detail surfaces ("Network fee", "Total") | Tappable rows |
| `BkSegmented<T>` | 2–4 views of the *same* content (Tokens/NFTs/Activity, 24h/7d/30d) | >4 options; navigating to a different task |
| `BkBadge` (`tone`, `dot`) | Status words: Pending, Live, Paper, Testnet | As a button; more than two per row |
| `BkChip` | Tappable filter pills, `selected` = brand wash | One-off actions (`BkButton.ghost`) |
| `BkSectionHeader` | The label above a group — cheaper than a card, real hierarchy | As a page title (`BkScaffold(title:)`) |
| `BkDivider` | Hairline between rows of one group | Between sections (use space) |
| `BkIconBadge` | The standard leading icon container | Decorative icons |
| `BkPullToRefresh` | Any screen whose data can go stale | Screens that already live-update |
| `BkNotice` (`tone`) | Standing state: testnet on, sync behind, read-only | Transient confirmations |
| `BkErrorBanner` | A surface that failed. **Constructor asserts** you passed `fix`, `onAction` or `onRetry` — an error must say what to do next. `detail:` hides the stack behind "Details" | Single-input validation (`BkField(errorText:)`) |
| `bkSnack(context, msg, tone:, fix:)` | The one transient message | Anything the user must act on now |
| `BkPressable` | "This is tappable" — a quiet 1.5% scale press, not an ink splash | Dense table rows; anything under 44pt |
| `BkFadeIn`, `BkSwap` | Content arriving; value ⇄ skeleton cross-fade | Per-row list entrances (makes a wallet feel cheap) |
| `BkHaptics` | `tap` · `select` · `success` · `failure` · `warn` (destructive) | Scroll, keystrokes, anything the user didn't initiate |

### Icons
Brand vector icons come from `AppIcons` — pass `iconName: 'block'` (see
`app_icons.dart` for the set). For utility glyphs with no brand icon (chevron,
close, paste, QR) pass `icon: Icons.…`. **Never** an emoji.

---

## Shape of a screen

```dart
BkScaffold(
  title: 'Send',
  subtitle: 'Double-check the address — transfers cannot be reversed.',
  footer: BkButton.primary(
    label: 'Review send',
    loading: _busy,
    onPressed: _ready ? _review : null,
    disabledReason: 'Enter an address and an amount first.',
  ),
  scrollable: true,
  child: Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (_error != null)
        BkErrorBanner(
          message: "Couldn't reach the network",
          fix: 'Check your connection, then try again.',
          onRetry: _reload,
        ),
      BkCard(child: BkAmount(
        amount: _formatted,        // your existing formatter
        symbol: 'BLOCK', chain: 'block',
        size: BkAmountSize.hero, label: 'Available',
      )),
      BkSpace.gapLg,
      BkField(
        label: 'Recipient address',
        controller: _to, mono: true, showPaste: true, onScan: _scan,
        helper: 'Paste the address you were given, or scan their QR code.',
      ),
      BkSpace.gapXl,
      const BkSectionHeader(title: 'Summary'),
      const BkKeyValue(label: 'Network fee', text: '0.001'),
    ],
  ),
)
```

## Ownership

`theme.dart`, `tokens.dart`, `components.dart`, `motion.dart` and this file are
owned by the design lead. Need a new component or token? Ask for it — do not
fork a local copy, and do not restyle a kit widget from the outside.
