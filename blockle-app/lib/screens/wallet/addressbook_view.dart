// addressbook_view.dart — the ADDRESS BOOK surface (docs/design/wallet
// "ADDRESS BOOK"). The local contacts list with ENS/SNS/saved sources,
// add/remove, and a per-contact Send that opens the real send flow (which
// re-resolves + re-inspects before signing). Backed by the real addressbook
// engine (addressbook.dart) — local + encrypted-at-rest; no key material, no
// money path.
//
// Presentation is built on lib/ui/components.dart: the whole row is the Send
// target (one tap instead of hunting a small button), the address is tabular
// mono so two similar ones can be told apart, deleting a contact is confirmed
// before it happens, and "Add contact" lives in a sticky footer within thumb
// reach.

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../state/wallet_controller.dart';
import '../../theme.dart';
import '../../ui/components.dart';
import '../../ui/tokens.dart';
import 'wallet_widgets.dart';

class AddressBookView extends StatefulWidget {
  const AddressBookView({super.key, required this.onSend});

  /// Open the send flow pre-filled with a contact's chain + address.
  final void Function(String? chain, String address) onSend;

  @override
  State<AddressBookView> createState() => _AddressBookViewState();
}

class _AddressBookViewState extends State<AddressBookView> {
  late Future<List<Map<String, dynamic>>> _future;

  // Owned by the view so they outlive the add-contact sheet route.
  final _label = TextEditingController();
  final _address = TextEditingController();
  final _note = TextEditingController();

  @override
  void initState() {
    super.initState();
    _future = context.read<WalletController>().contacts();
  }

  @override
  void dispose() {
    _label.dispose();
    _address.dispose();
    _note.dispose();
    super.dispose();
  }

  void _reload() => setState(() {
        _future = context.read<WalletController>().contacts();
      });

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Expanded(
          child: FutureBuilder<List<Map<String, dynamic>>>(
            future: _future,
            builder: (context, snap) {
              final loading = snap.connectionState != ConnectionState.done;
              final contacts = snap.data ?? const <Map<String, dynamic>>[];
              return ListView(
                padding: const EdgeInsets.fromLTRB(
                    BkSpace.page, BkSpace.md, BkSpace.page, BkSpace.lg),
                children: [
                  BkSectionHeader(
                    title: 'Contacts',
                    subtitle: loading
                        ? 'Opening your address book…'
                        : contacts.isEmpty
                            ? 'Nothing saved yet'
                            : '${contacts.length} saved '
                                '${contacts.length == 1 ? 'address' : 'addresses'}',
                    padding: const EdgeInsets.only(bottom: BkSpace.md),
                  ),
                  if (snap.hasError)
                    BkErrorBanner(
                      message: "Couldn't open your address book",
                      fix: 'It is stored on this device — try again, and if it '
                          'keeps failing, unlock the wallet first.',
                      detail: '${snap.error}',
                      onRetry: () async => _reload(),
                    )
                  else if (loading)
                    BkCard(
                      padding: EdgeInsets.zero,
                      child: BkSkeleton.tiles(count: 3),
                    )
                  else if (contacts.isEmpty)
                    const BkEmptyState(
                      headline: 'No contacts yet',
                      body: 'Save an address once and you can send to it by '
                          'name — no more pasting long strings. Addresses are '
                          'kept on this device only.',
                      iconName: 'book',
                    )
                  else
                    BkTileGroup(
                      footer: 'Tap a contact to send. Swipe left, or press and '
                          'hold, to remove one.',
                      children: [
                        for (final c in contacts) _row(c),
                      ],
                    ),
                ],
              );
            },
          ),
        ),
        BkFooterBar(
          child: BkButton.primary(
            label: 'Add contact',
            icon: Icons.add_rounded,
            onPressed: _addContact,
          ),
        ),
      ],
    );
  }

  /// What kind of name this is, in words a person recognises — "ENS"/"SNS"
  /// mean nothing to most people until you say what they are.
  String _sourceLabel(String label) {
    final lower = label.toLowerCase();
    if (lower.endsWith('.eth')) return 'Ethereum name (ENS)';
    if (lower.endsWith('.sol')) return 'Solana name (SNS)';
    return 'Saved address';
  }

  Widget _row(Map<String, dynamic> c) {
    final label = '${c['label']}';
    final address = '${c['address']}';
    final note = (c['note'] ?? '').toString();
    final src = _sourceLabel(label);

    return Dismissible(
      key: ValueKey('contact-$label'),
      direction: DismissDirection.endToStart,
      background: const ColoredBox(
        color: Bk.statusBadWash,
        child: Align(
          alignment: Alignment.centerRight,
          child: Padding(
            padding: EdgeInsets.only(right: BkSpace.lg),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.delete_outline_rounded,
                    size: 18, color: Bk.statusBad),
                BkSpace.hSm,
                Text('Remove', style: BkType.label),
              ],
            ),
          ),
        ),
      ),
      // A saved address is easy to lose by accident, so the swipe asks first.
      confirmDismiss: (_) => _confirmRemove(label),
      onDismissed: (_) => _remove(label),
      child: BkTile(
        leading: TokenBubble(label: label),
        title: label,
        subtitle: note.isNotEmpty ? '$src · $note' : src,
        trailing: Text(
          shortAddr(address),
          style: BkType.mono.copyWith(color: Bk.textSecondary),
        ),
        chevron: true,
        onTap: () => widget.onSend(c['chain'] as String?, address),
        onLongPress: () async {
          if (await _confirmRemove(label)) await _remove(label);
        },
      ),
    );
  }

  Future<bool> _confirmRemove(String label) => bkConfirmDestructive(
        context,
        title: 'Remove $label?',
        message: 'This deletes the saved contact from this device.',
        consequence: 'Your funds are not affected, but you will need the full '
            'address again to send to it.',
        confirmLabel: 'Remove contact',
        cancelLabel: 'Keep it',
      );

  Future<void> _remove(String label) async {
    final wc = context.read<WalletController>();
    try {
      await wc.removeContact(label);
      if (!mounted) return;
      bkSnack(context, 'Removed $label', tone: BkTone.neutral);
    } catch (e) {
      if (!mounted) return;
      bkSnack(context, "Couldn't remove $label",
          tone: BkTone.bad, fix: '$e');
    }
    _reload();
  }

  Future<void> _addContact() async {
    final wc = context.read<WalletController>();
    _label.clear();
    _address.clear();
    _note.clear();

    final save = await bkShowSheet<bool>(
      context,
      title: 'Add contact',
      subtitle: 'Saved on this device only, so you can send by name later.',
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BkField(
            label: 'Name',
            controller: _label,
            autofocus: true,
            hintText: 'Alice, or alice.eth',
            helper: 'Use their .eth / .sol name here and the wallet will '
                'resolve it every time before signing.',
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Address',
            controller: _address,
            mono: true,
            showPaste: true,
            hintText: 'Paste the address they gave you',
          ),
          BkSpace.gapLg,
          BkField(
            label: 'Note (optional)',
            controller: _note,
            hintText: 'What this address is for',
          ),
          BkSpace.gapSm,
        ],
      ),
      actions: Builder(
        builder: (sheetCtx) => AnimatedBuilder(
          animation: Listenable.merge([_label, _address]),
          builder: (_, __) {
            final ready = _label.text.trim().isNotEmpty &&
                _address.text.trim().isNotEmpty;
            return Column(
              children: [
                BkButton.primary(
                  label: 'Save contact',
                  onPressed:
                      ready ? () => Navigator.of(sheetCtx).pop(true) : null,
                  disabledReason: 'Enter a name and an address first.',
                ),
                BkSpace.gapSm,
                BkButton.secondary(
                  label: 'Cancel',
                  onPressed: () => Navigator.of(sheetCtx).pop(false),
                ),
              ],
            );
          },
        ),
      ),
    );
    if (save != true || !mounted) return;

    try {
      await wc.addContact({
        'label': _label.text.trim(),
        'address': _address.text.trim(),
        if (_note.text.trim().isNotEmpty) 'note': _note.text.trim(),
      });
      if (!mounted) return;
      bkSnack(context, 'Saved ${_label.text.trim()}', tone: BkTone.good);
      _reload();
    } catch (e) {
      if (!mounted) return;
      bkSnack(
        context,
        "That contact couldn't be saved",
        tone: BkTone.bad,
        fix: '$e',
      );
    }
  }
}
