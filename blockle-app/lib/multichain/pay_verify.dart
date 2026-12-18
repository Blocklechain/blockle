// pay_verify.dart — "verify by signing": prove a Blockle wallet controls an
// address, or carry a self-signed attestation (e.g. an age statement) that a
// merchant or site can check.
//
// NO NEW SIGNATURE SCHEME. This reuses the wallet's EXISTING ML-DSA-44 signer
// (blockle-wasm `sign_message` / `verify`, exposed as WalletStore.signMessage /
// .verify) byte-for-byte. The wallet signs a CANONICAL statement string; the
// verifier re-derives that same string and checks the signature.
//
// THE TWO CHECKS A VERIFIER MUST DO (both, or the proof is worthless):
//   1. the signature is valid for (publicKey, message), AND
//   2. the address the proof CLAIMS is exactly the address that publicKey
//      derives to (addressFromPubkey). Without (2) an attacker could present a
//      valid signature over THEIR key while claiming SOMEONE ELSE'S address.
// Both run against the same post-quantum engine the chain uses.
//
// This moves no funds and holds no key. An "age" attestation is a SELF-SIGNED
// statement — it proves the address-holder asserted it, NOT that it is true (no
// issuer / KYC here). The UI and any caller must present it honestly as such.
//
// PURE of Flutter and of any network: the two crypto primitives are injected as
// functions (verifyFn / addressFn), so the verifier is unit-testable with stubs
// and in production is wired to WalletStore. Parsed attestations are UNTRUSTED
// input — every field is validated, nothing is executed.

import 'dart:convert';

/// Canonical, human-readable statement a wallet signs. Serializes to ONE
/// deterministic string (stable key order) so the signer and every verifier
/// hash exactly the same bytes.
class PayAttestation {
  const PayAttestation({
    required this.purpose,
    required this.statement,
    required this.address,
    this.domain,
    this.nonce,
    this.issuedAt,
  });

  /// Machine tag for what is being asserted: 'ownership' | 'age' | any custom.
  final String purpose;

  /// The human statement that will be shown to, and signed by, the wallet
  /// holder, e.g. "I control this Blockle address" or "I am at least 18".
  final String statement;

  /// The BLOCK address the proof is ABOUT (must match the signing key).
  final String address;

  /// Who requested the proof (a site/merchant origin), bound into the signature
  /// so a proof for one site cannot be replayed at another.
  final String? domain;

  /// A one-time challenge from the verifier, bound in to stop replay.
  final String? nonce;

  /// When the wallet signed, epoch ms — lets a verifier enforce freshness.
  final int? issuedAt;

  /// The EXACT bytes the wallet signs. A line-oriented, order-fixed format: easy
  /// for a person to read in the approval sheet, and trivial for any language to
  /// reproduce. Optional fields are omitted (never emitted blank) so the string
  /// is identical on both sides.
  String canonicalMessage() {
    final b = StringBuffer()
      ..writeln('Blockle Pay attestation')
      ..writeln('purpose: $purpose')
      ..writeln('statement: $statement')
      ..writeln('address: $address');
    if (domain != null && domain!.isNotEmpty) b.writeln('domain: $domain');
    if (nonce != null && nonce!.isNotEmpty) b.writeln('nonce: $nonce');
    if (issuedAt != null) b.writeln('issued: $issuedAt');
    // Trim the trailing newline so the signed bytes are unambiguous.
    return b.toString().trimRight();
  }

  Map<String, dynamic> toJson() => {
        'purpose': purpose,
        'statement': statement,
        'address': address,
        if (domain != null && domain!.isNotEmpty) 'domain': domain,
        if (nonce != null && nonce!.isNotEmpty) 'nonce': nonce,
        if (issuedAt != null) 'issuedAt': issuedAt,
      };

  /// Build an address-ownership attestation. [nonce] SHOULD be a fresh random
  /// challenge from the verifier; [domain] the requesting site.
  factory PayAttestation.ownership(String address,
          {String? domain, String? nonce, int? issuedAt}) =>
      PayAttestation(
        purpose: 'ownership',
        statement: 'I control this Blockle address.',
        address: address,
        domain: domain,
        nonce: nonce,
        issuedAt: issuedAt,
      );

  /// Build a SELF-SIGNED age attestation — proves the address-holder asserted
  /// the statement, not that it is independently verified.
  factory PayAttestation.age(String address, int minAge,
          {String? domain, String? nonce, int? issuedAt}) =>
      PayAttestation(
        purpose: 'age',
        statement: 'I attest that I am at least $minAge years old.',
        address: address,
        domain: domain,
        nonce: nonce,
        issuedAt: issuedAt,
      );
}

/// A signed attestation: the statement plus the ML-DSA signature over its
/// canonical message and the public key that produced it. Portable — encodes to
/// a compact JSON string a merchant/site can transport and later verify.
class PaySignedAttestation {
  const PaySignedAttestation({
    required this.attestation,
    required this.publicKey,
    required this.signature,
    this.scheme = 'ML-DSA-44',
  });

  final PayAttestation attestation;
  final String publicKey;
  final String signature;
  final String scheme;

  /// Wrap the result of WalletStore.signMessage(att.canonicalMessage()) — the
  /// engine returns {scheme, address, publicKey, signature}. We keep the richer
  /// [att] (with purpose/domain/nonce) rather than the bare message so a
  /// verifier can reconstruct exactly what was signed.
  factory PaySignedAttestation.fromSignResult(
      PayAttestation att, Map<String, dynamic> signResult) {
    final pub = '${signResult['publicKey'] ?? ''}';
    final sig = '${signResult['signature'] ?? ''}';
    final scheme = '${signResult['scheme'] ?? 'ML-DSA-44'}';
    if (pub.isEmpty || sig.isEmpty) {
      throw const FormatException('sign result missing publicKey/signature');
    }
    return PaySignedAttestation(
      attestation: att,
      publicKey: pub,
      signature: sig,
      scheme: scheme,
    );
  }

  Map<String, dynamic> toJson() => {
        'v': 1,
        'type': 'blockle-attestation',
        'scheme': scheme,
        'attestation': attestation.toJson(),
        'publicKey': publicKey,
        'signature': signature,
      };

  String encode() => jsonEncode(toJson());

  /// Parse a transported attestation. UNTRUSTED input — validates shape and
  /// types, throws [FormatException] on anything malformed. Does NOT verify the
  /// signature; pass the result to [PayVerifier.verify] for that.
  static PaySignedAttestation decode(String s) {
    dynamic j;
    try {
      j = jsonDecode(s);
    } catch (_) {
      throw const FormatException('not a valid attestation (bad JSON)');
    }
    if (j is! Map) throw const FormatException('attestation must be an object');
    if (j['type'] != 'blockle-attestation') {
      throw const FormatException('not a Blockle attestation');
    }
    final a = j['attestation'];
    if (a is! Map) throw const FormatException('missing attestation body');
    final address = '${a['address'] ?? ''}'.trim();
    final purpose = '${a['purpose'] ?? ''}'.trim();
    final statement = '${a['statement'] ?? ''}'.trim();
    final pub = '${j['publicKey'] ?? ''}'.trim();
    final sig = '${j['signature'] ?? ''}'.trim();
    if (address.isEmpty || purpose.isEmpty || statement.isEmpty) {
      throw const FormatException('attestation missing purpose/statement/address');
    }
    if (pub.isEmpty || sig.isEmpty) {
      throw const FormatException('attestation missing publicKey/signature');
    }
    final issued = a['issuedAt'];
    return PaySignedAttestation(
      attestation: PayAttestation(
        purpose: purpose,
        statement: statement,
        address: address,
        domain: _strOrNull(a['domain']),
        nonce: _strOrNull(a['nonce']),
        issuedAt: issued is int ? issued : int.tryParse('${issued ?? ''}'),
      ),
      publicKey: pub,
      signature: sig,
      scheme: '${j['scheme'] ?? 'ML-DSA-44'}',
    );
  }

  static String? _strOrNull(dynamic v) {
    final s = '${v ?? ''}'.trim();
    return s.isEmpty ? null : s;
  }
}

/// The outcome of verifying a signed attestation. [ok] is true only when BOTH
/// the signature is valid AND the public key is bound to the claimed address.
class PayVerifyResult {
  const PayVerifyResult({
    required this.ok,
    required this.signatureValid,
    required this.addressBound,
    required this.derivedAddress,
    this.reason,
  });

  final bool ok;
  final bool signatureValid;
  final bool addressBound;

  /// The address the public key actually derives to (for display when the bind
  /// check fails — it reveals the mismatch).
  final String? derivedAddress;

  /// Plain-language reason when [ok] is false.
  final String? reason;
}

typedef VerifySigFn = Future<bool> Function(
    String message, String publicKeyHex, String signatureHex);
typedef AddressFromPubkeyFn = Future<String> Function(String publicKeyHex);

/// Verifies Blockle "verify-by-signing" attestations using the SAME ML-DSA
/// engine the chain uses. Inject [verifyFn] and [addressFn] (in the app, wire
/// them to WalletStore.verify / .addressFromPubkey; in tests, to stubs).
class PayVerifier {
  const PayVerifier({required this.verifyFn, required this.addressFn});

  final VerifySigFn verifyFn;
  final AddressFromPubkeyFn addressFn;

  /// Convenience wiring to a WalletStore-shaped object (anything exposing
  /// `verify(message, publicKeyHex, signatureHex)` and
  /// `addressFromPubkey(publicKeyHex)`).
  factory PayVerifier.fromStore(dynamic store) => PayVerifier(
        verifyFn: (m, p, s) => store.verify(m, p, s) as Future<bool>,
        addressFn: (p) => store.addressFromPubkey(p) as Future<String>,
      );

  /// Verify [signed]. Optionally enforce that it was issued for [expectDomain],
  /// carries [expectNonce] (the challenge the verifier handed out), and is no
  /// older than [maxAge]. Any mismatch fails CLOSED with a reason.
  Future<PayVerifyResult> verify(
    PaySignedAttestation signed, {
    String? expectDomain,
    String? expectNonce,
    Duration? maxAge,
    int? nowMs,
  }) async {
    final att = signed.attestation;

    // Freshness / binding checks on the STATED fields first — cheap, and they
    // fail closed before we spend a verify.
    if (expectDomain != null && att.domain != expectDomain) {
      return _fail('attestation was issued for a different site');
    }
    if (expectNonce != null && att.nonce != expectNonce) {
      return _fail('challenge does not match — possible replay');
    }
    if (maxAge != null) {
      final issued = att.issuedAt;
      if (issued == null) return _fail('attestation has no issue time');
      final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
      if (now - issued > maxAge.inMilliseconds) {
        return _fail('attestation has expired');
      }
    }

    // CHECK 1: the signature is valid for the exact canonical message.
    bool sigOk = false;
    try {
      sigOk = await verifyFn(
          att.canonicalMessage(), signed.publicKey, signed.signature);
    } catch (_) {
      sigOk = false;
    }
    if (!sigOk) {
      return const PayVerifyResult(
        ok: false,
        signatureValid: false,
        addressBound: false,
        derivedAddress: null,
        reason: 'signature is not valid for this statement',
      );
    }

    // CHECK 2: the public key is bound to the address the proof claims.
    String derived = '';
    try {
      derived = (await addressFn(signed.publicKey)).trim();
    } catch (_) {
      derived = '';
    }
    final bound = derived.isNotEmpty && derived == att.address.trim();
    if (!bound) {
      return PayVerifyResult(
        ok: false,
        signatureValid: true,
        addressBound: false,
        derivedAddress: derived.isEmpty ? null : derived,
        reason: 'the signing key does not belong to the claimed address',
      );
    }

    return PayVerifyResult(
      ok: true,
      signatureValid: true,
      addressBound: true,
      derivedAddress: derived,
    );
  }

  PayVerifyResult _fail(String reason) => PayVerifyResult(
        ok: false,
        signatureValid: false,
        addressBound: false,
        derivedAddress: null,
        reason: reason,
      );
}
