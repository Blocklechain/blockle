// pay_verify_test.dart — verify-by-signing. Uses a FAKE signer/verifier (the
// real one is the ML-DSA engine) to prove the helper's logic: it accepts a good
// proof, rejects a tampered statement, rejects a valid signature whose key does
// NOT belong to the claimed address (the attack check 2 exists for), and fails
// closed on stale/replayed/wrong-domain proofs. Also round-trips the portable
// encoding and rejects malformed input.
import 'package:blockle_app/multichain/pay_verify.dart';
import 'package:flutter_test/flutter_test.dart';

/// A fake keypair registry standing in for the ML-DSA engine. Each public key
/// maps to exactly one address; a "signature" is a deterministic tag over
/// (message, publicKey) so tampering with either breaks it.
class _FakeCrypto {
  _FakeCrypto(this.pubToAddr);
  final Map<String, String> pubToAddr;

  String sign(String message, String pub) => 'SIG:$message|$pub';

  Future<bool> verify(String message, String pub, String sig) async =>
      sig == 'SIG:$message|$pub';

  Future<String> addressFromPubkey(String pub) async => pubToAddr[pub] ?? '';
}

PaySignedAttestation _signWith(
    _FakeCrypto crypto, PayAttestation att, String pub) {
  final sig = crypto.sign(att.canonicalMessage(), pub);
  return PaySignedAttestation.fromSignResult(att, {
    'scheme': 'ML-DSA-44',
    'address': att.address,
    'publicKey': pub,
    'signature': sig,
  });
}

void main() {
  final crypto = _FakeCrypto({'pubA': 'block1aaa', 'pubB': 'block1bbb'});
  final verifier =
      PayVerifier(verifyFn: crypto.verify, addressFn: crypto.addressFromPubkey);

  test('accepts a valid ownership proof bound to its address', () async {
    final att = PayAttestation.ownership('block1aaa',
        domain: 'shop.example', nonce: 'n1', issuedAt: 1000);
    final signed = _signWith(crypto, att, 'pubA');
    final r = await verifier.verify(signed);
    expect(r.ok, isTrue);
    expect(r.signatureValid, isTrue);
    expect(r.addressBound, isTrue);
    expect(r.derivedAddress, 'block1aaa');
  });

  test('rejects a tampered statement (signature no longer valid)', () async {
    final att = PayAttestation.ownership('block1aaa', nonce: 'n1');
    final signed = _signWith(crypto, att, 'pubA');
    // Forge a different statement under the same signature.
    final tampered = PaySignedAttestation(
      attestation: const PayAttestation(
        purpose: 'ownership',
        statement: 'I control a DIFFERENT address.',
        address: 'block1aaa',
        nonce: 'n1',
      ),
      publicKey: signed.publicKey,
      signature: signed.signature,
    );
    final r = await verifier.verify(tampered);
    expect(r.ok, isFalse);
    expect(r.signatureValid, isFalse);
  });

  test('THE ATTACK: valid signature, but key does not own the claimed address',
      () async {
    // Signer holds pubB (→ block1bbb) but CLAIMS block1aaa. The signature over
    // the (block1aaa) statement is valid for pubB, yet pubB derives block1bbb,
    // so the bind check must fail and the whole proof must be invalid.
    final att = PayAttestation.ownership('block1aaa', nonce: 'n1');
    final signed = _signWith(crypto, att, 'pubB');
    final r = await verifier.verify(signed);
    expect(r.signatureValid, isTrue);
    expect(r.addressBound, isFalse);
    expect(r.ok, isFalse);
    expect(r.derivedAddress, 'block1bbb');
    expect(r.reason, contains('does not belong'));
  });

  test('fails closed on a wrong domain / replayed nonce / expired proof',
      () async {
    final att = PayAttestation.ownership('block1aaa',
        domain: 'shop.example', nonce: 'n1', issuedAt: 1000);
    final signed = _signWith(crypto, att, 'pubA');

    final wrongDomain =
        await verifier.verify(signed, expectDomain: 'evil.example');
    expect(wrongDomain.ok, isFalse);
    expect(wrongDomain.reason, contains('different site'));

    final wrongNonce = await verifier.verify(signed, expectNonce: 'n2');
    expect(wrongNonce.ok, isFalse);
    expect(wrongNonce.reason, contains('replay'));

    final expired = await verifier.verify(signed,
        maxAge: const Duration(minutes: 5), nowMs: 1000 + 10 * 60 * 1000);
    expect(expired.ok, isFalse);
    expect(expired.reason, contains('expired'));

    // The same proof passes when the expectations match.
    final good = await verifier.verify(signed,
        expectDomain: 'shop.example',
        expectNonce: 'n1',
        maxAge: const Duration(minutes: 5),
        nowMs: 1000 + 60 * 1000);
    expect(good.ok, isTrue);
  });

  test('age attestation carries its purpose and verifies like ownership',
      () async {
    final att = PayAttestation.age('block1aaa', 18, nonce: 'n9');
    expect(att.purpose, 'age');
    expect(att.statement, contains('18'));
    final signed = _signWith(crypto, att, 'pubA');
    final r = await verifier.verify(signed);
    expect(r.ok, isTrue);
  });

  group('portable encoding', () {
    test('round-trips through encode/decode preserving every field', () {
      final att = PayAttestation.ownership('block1aaa',
          domain: 'shop.example', nonce: 'n1', issuedAt: 1234);
      final signed = _signWith(crypto, att, 'pubA');
      final back = PaySignedAttestation.decode(signed.encode());
      expect(back.attestation.address, 'block1aaa');
      expect(back.attestation.purpose, 'ownership');
      expect(back.attestation.domain, 'shop.example');
      expect(back.attestation.nonce, 'n1');
      expect(back.attestation.issuedAt, 1234);
      expect(back.publicKey, 'pubA');
      expect(back.signature, signed.signature);
    });

    test('a decoded proof still verifies', () async {
      final att = PayAttestation.ownership('block1aaa', nonce: 'n1');
      final signed = _signWith(crypto, att, 'pubA');
      final back = PaySignedAttestation.decode(signed.encode());
      final r = await verifier.verify(back);
      expect(r.ok, isTrue);
    });

    test('rejects malformed / foreign proofs', () {
      expect(() => PaySignedAttestation.decode('not json'),
          throwsA(isA<FormatException>()));
      expect(() => PaySignedAttestation.decode('{"type":"something-else"}'),
          throwsA(isA<FormatException>()));
      expect(
          () => PaySignedAttestation.decode(
              '{"type":"blockle-attestation","attestation":{"address":"x"}}'),
          throwsA(isA<FormatException>())); // missing purpose/statement/sig
    });
  });

  test('canonical message is deterministic and omits blank optional fields', () {
    final a = PayAttestation.ownership('block1aaa');
    final b = PayAttestation.ownership('block1aaa');
    expect(a.canonicalMessage(), b.canonicalMessage());
    expect(a.canonicalMessage().contains('domain:'), isFalse);
    expect(a.canonicalMessage().contains('nonce:'), isFalse);

    final withExtras = PayAttestation.ownership('block1aaa',
        domain: 'shop.example', nonce: 'n1', issuedAt: 5);
    expect(withExtras.canonicalMessage(), contains('domain: shop.example'));
    expect(withExtras.canonicalMessage(), contains('nonce: n1'));
    expect(withExtras.canonicalMessage(), contains('issued: 5'));
  });
}
