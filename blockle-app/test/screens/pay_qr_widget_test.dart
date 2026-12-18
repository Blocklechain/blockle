// pay_qr_widget_test.dart — the Request path's codec→QR integration: an encoded
// Blockle Pay request renders as a scannable QR widget, and the PayInbox
// hand-off used by the deep-link router delivers/clears a raw request. Kept
// light (no engine / providers) so it runs in plain `flutter test`.
import 'package:blockle_app/multichain/pay_uri.dart';
import 'package:blockle_app/screens/pay/pay_inbox.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';

void main() {
  testWidgets('an encoded request renders as a QR without error',
      (tester) async {
    const req = PayRequest(
      chain: 'block',
      to: 'block1merchantaddressxyz',
      symbol: 'BLOCK',
      amount: '12.5',
      label: 'Table 4',
    );
    final encoded = PayUri.encode(req);
    expect(PayUri.looksLike(encoded), isTrue);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: QrImageView(
            data: encoded,
            version: QrVersions.auto,
            size: 240,
            semanticsLabel: 'Blockle Pay QR',
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byType(QrImageView), findsOneWidget);
    expect(tester.takeException(), isNull);
    // Round-trips back to the same request the QR encodes.
    final back = PayUri.decode(encoded);
    expect(back.to, 'block1merchantaddressxyz');
    expect(back.amount, '12.5');
    expect(back.label, 'Table 4');
  });

  test('PayInbox delivers and clears a raw deep-linked request', () {
    final inbox = PayInbox.instance;
    inbox.clear();
    expect(inbox.pending.value, isNull);

    String? seen;
    void listener() => seen = inbox.pending.value;
    inbox.pending.addListener(listener);

    const raw = 'blockle:pay?v=1&chain=block&to=block1x&sym=BLOCK&amount=1';
    inbox.deliver(raw);
    expect(seen, raw);
    expect(PayUri.tryDecode(inbox.pending.value!), isNotNull);

    inbox.clear();
    expect(inbox.pending.value, isNull);
    inbox.pending.removeListener(listener);
  });
}
