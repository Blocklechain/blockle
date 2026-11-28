// Where the delivery details are entered, and what the app promises about
// them.
//
// This screen holds a real person's home address, so it states plainly where
// the data lives and what it is used for. The promises are not marketing —
// each one corresponds to something enforced in browser/delivery.dart and
// covered by a test that executes the autofill script:
//
//   - stored on this device, in the Keychain / Keystore, not on a server;
//   - filled only when the user taps the menu item on a page they are on;
//   - card, password and recovery-phrase fields are refused;
//   - the order is never submitted for them.
//
// Presentation is the shared kit (lib/ui): one BkScaffold, kit-shaped fields,
// the two promises as BkNotices, Save as the single footer action, and "Delete
// these details" behind bkConfirmDestructive (safe option nearest the thumb).

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../browser/delivery.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';

class DeliveryScreen extends StatefulWidget {
  const DeliveryScreen({super.key});

  @override
  State<DeliveryScreen> createState() => _DeliveryScreenState();
}

class _DeliveryScreenState extends State<DeliveryScreen> {
  final _c = <String, TextEditingController>{};
  bool _loaded = false;
  bool _saving = false;
  String? _loadError;

  /// Name is the one field a checkout cannot be filled without, so it is the
  /// only thing that gates Save.
  bool _canSave = false;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    final book = context.read<DeliveryBook>();
    try {
      await book.load();
    } catch (e) {
      if (mounted) {
        setState(() {
          _loaded = true;
          _loadError = e.toString().replaceFirst('Exception: ', '');
        });
      }
      return;
    }
    final p = book.profile;
    for (final e in {
      'fullName': p.fullName,
      'email': p.email,
      'phone': p.phone,
      'line1': p.line1,
      'line2': p.line2,
      'city': p.city,
      'region': p.region,
      'postcode': p.postcode,
      'country': p.country,
    }.entries) {
      _c[e.key] = TextEditingController(text: e.value);
    }
    if (mounted) {
      setState(() {
        _loaded = true;
        _loadError = null;
        _canSave = _v('fullName').isNotEmpty;
      });
    }
  }

  @override
  void dispose() {
    for (final c in _c.values) {
      c.dispose();
    }
    super.dispose();
  }

  String _v(String k) => _c[k]?.text.trim() ?? '';

  DeliveryProfile get _profile => DeliveryProfile(
        fullName: _v('fullName'),
        email: _v('email'),
        phone: _v('phone'),
        line1: _v('line1'),
        line2: _v('line2'),
        city: _v('city'),
        region: _v('region'),
        postcode: _v('postcode'),
        country: _v('country'),
      );

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      await context.read<DeliveryBook>().save(_profile);
      if (!mounted) return;
      bkSnack(context, 'Delivery details saved', tone: BkTone.good);
      Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      bkSnack(
        context,
        "Couldn't save your details",
        tone: BkTone.bad,
        fix: 'Secure storage refused the write — try again. '
            '(${e.toString().replaceFirst('Exception: ', '')})',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) return _loadingPage();
    if (_loadError != null) return _errorPage();

    return BkScaffold(
      title: 'Delivery details',
      subtitle: 'Saved once, filled at any checkout so you are not typing your '
          'address on a phone keyboard.',
      scrollable: true,
      footer: BkButton.primary(
        label: 'Save details',
        loading: _saving,
        onPressed: _canSave ? _save : null,
        disabledReason: 'Enter the full name the order should be addressed to.',
      ),
      // One AutofillGroup around the whole form so iOS/Android can offer the
      // address the user already has saved, in one tap, for every field.
      child: AutofillGroup(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const BkSectionHeader(
              title: 'Who the order is for',
              padding: EdgeInsets.only(top: BkSpace.sm, bottom: BkSpace.md),
            ),
            _field('Full name', 'fullName',
                autofill: AutofillHints.name,
                helper: 'The name the courier should look for.'),
            _field('Email', 'email',
                keyboard: TextInputType.emailAddress,
                autofill: AutofillHints.email),
            _field('Phone', 'phone',
                keyboard: TextInputType.phone,
                autofill: AutofillHints.telephoneNumber,
                helper: 'Couriers use this for delivery messages.'),
            const BkSectionHeader(title: 'Where it goes'),
            _field('Street address', 'line1',
                autofill: AutofillHints.streetAddressLine1),
            _field('Apartment, suite (optional)', 'line2',
                autofill: AutofillHints.streetAddressLine2),
            _field('City', 'city', autofill: AutofillHints.addressCity),
            _field('State / region', 'region',
                autofill: AutofillHints.addressState),
            _field('Postcode', 'postcode',
                autofill: AutofillHints.postalCode),
            _field('Country', 'country',
                autofill: AutofillHints.countryName, last: true),

            // THE PROMISES, where the data is being typed rather than buried in
            // a settings page nobody opens.
            BkSpace.gapSm,
            const BkNotice(
              icon: Icons.lock_outline_rounded,
              tone: BkTone.info,
              message:
                  'Saved on this device only, in the same secure storage as '
                  'your keys. Blockle never sends it to our servers.',
            ),
            BkSpace.gapSm,
            const BkNotice(
              icon: Icons.verified_user_outlined,
              tone: BkTone.good,
              message:
                  'At a checkout it fills delivery fields only, after you '
                  'confirm the site. It never fills card, password or '
                  'recovery-phrase fields, and never places the order for you.',
            ),

            BkSpace.gapXl,
            BkButton(
              label: 'Delete these details',
              variant: BkButtonVariant.destructive,
              size: BkButtonSize.compact,
              expand: false,
              icon: Icons.delete_outline_rounded,
              onPressed: _confirmClear,
            ),
            BkSpace.gapLg,
          ],
        ),
      ),
    );
  }

  /// A designed loading state: the shape of the form, so the page does not
  /// flash from a spinner into a wall of inputs.
  Widget _loadingPage() => BkScaffold(
        title: 'Delivery details',
        child: Padding(
          padding: const EdgeInsets.only(top: BkSpace.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              BkSkeleton.text(lines: 2),
              BkSpace.gapXl,
              for (var i = 0; i < 5; i++)
                const Padding(
                  padding: EdgeInsets.only(bottom: BkSpace.lg),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      BkSkeleton(width: 92, height: 11),
                      SizedBox(height: BkSpace.sm),
                      BkSkeleton(height: 46, radius: BkRadius.md),
                    ],
                  ),
                ),
            ],
          ),
        ),
      );

  Widget _errorPage() => BkScaffold(
        title: 'Delivery details',
        child: Padding(
          padding: const EdgeInsets.only(top: BkSpace.lg),
          child: BkErrorBanner(
            message: "Couldn't open your saved details",
            fix: 'Secure storage on this device was unavailable. '
                'Try again — nothing was changed.',
            detail: _loadError,
            onRetry: () async {
              setState(() {
                _loaded = false;
                _loadError = null;
              });
              await _boot();
            },
          ),
        ),
      );

  Widget _field(
    String label,
    String key, {
    TextInputType? keyboard,
    String? autofill,
    String? helper,
    bool last = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: BkSpace.lg),
      child: _AutofillField(
        label: label,
        controller: _c[key],
        keyboardType: keyboard,
        helper: helper,
        autofillHint: autofill,
        textInputAction: last ? TextInputAction.done : TextInputAction.next,
        onChanged: (_) {
          final ok = _v('fullName').isNotEmpty;
          if (ok != _canSave) setState(() => _canSave = ok);
        },
      ),
    );
  }

  Future<void> _confirmClear() async {
    final ok = await bkConfirmDestructive(
      context,
      title: 'Delete delivery details?',
      message: 'Your name and address are removed from this device. '
          'Checkouts will stop being filled for you.',
      consequence: 'This cannot be undone — you would have to type them again.',
      confirmLabel: 'Delete details',
      cancelLabel: 'Keep them',
    );
    if (!ok || !mounted) return;
    await context.read<DeliveryBook>().clear();
    if (!mounted) return;
    bkSnack(context, 'Delivery details deleted', tone: BkTone.good);
    Navigator.pop(context);
  }
}

/// [BkField]'s exact shape (label above, 44pt-plus control, helper under) with
/// one thing the kit cannot express yet: an OS `autofillHints` entry.
///
/// Every input on this page is a postal-address field, so pulling the address
/// the user already has in iOS/Android is the single biggest time-saver here —
/// dropping it to use `BkField` would be a real regression. Built ONLY from
/// `Bk` / `BkSpace` / `BkRadius` / `BkType`, so it is pixel-compatible with the
/// kit. Delete this the moment `BkField` gains an `autofillHints` parameter.
class _AutofillField extends StatelessWidget {
  const _AutofillField({
    required this.label,
    this.controller,
    this.keyboardType,
    this.helper,
    this.autofillHint,
    this.textInputAction,
    this.onChanged,
  });

  final String label;
  final TextEditingController? controller;
  final TextInputType? keyboardType;
  final String? helper;
  final String? autofillHint;
  final TextInputAction? textInputAction;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: BkSpace.xs, bottom: BkSpace.sm),
          child: Text(label, style: BkType.labelSm),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: Bk.bgRaised2,
            borderRadius: BorderRadius.circular(BkRadius.md),
            border: Border.all(color: Bk.borderStrong),
          ),
          child: TextField(
            controller: controller,
            keyboardType: keyboardType,
            textInputAction: textInputAction,
            onChanged: onChanged,
            autofillHints: autofillHint == null ? null : [autofillHint!],
            style: BkType.body,
            cursorColor: Bk.brand,
            decoration: const InputDecoration(
              isDense: true,
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              contentPadding: EdgeInsets.symmetric(
                  horizontal: BkSpace.lg, vertical: BkSpace.md),
            ),
          ),
        ),
        if ((helper ?? '').isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(
                left: BkSpace.xs, top: BkSpace.sm, right: BkSpace.xs),
            child: Text(helper!, style: BkType.caption),
          ),
      ],
    );
  }
}
