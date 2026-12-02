// schnorr.js — BIP-340 Schnorr signatures over secp256k1.
//
// Needed because Kaspa's standard address is Schnorr P2PK: an x-only 32-byte
// public key, version byte 0x00. Every other secp256k1 chain in these wallets
// (Tron, XRP, EVM) signs ECDSA, which `secp256k1.js` already does — this adds
// the one primitive Kaspa requires and nothing else.
//
// PINNED TO THE OFFICIAL BIP-340 VECTORS, not to this file's own idea of what
// is correct. `schnorr.test.js` runs the published csv from the BIP itself,
// including the failure cases: a signature that is valid for the wrong key, a
// public key that is not on the curve, an s or r out of range, and the
// "nonce reuse" shapes. A Schnorr implementation that only ever checks
// sign-then-verify against itself is self-consistent and proves nothing — the
// same trap that shipped a byte-reversed checkpoint table in v1.1.4.
//
// Deterministic nonce per BIP-340: aux randomness is OPTIONAL and defaults to
// 32 zero bytes, which is what makes the vectors reproducible. Callers that
// want side-channel hardening pass real randomness.
//
// NOT post-quantum — secp256k1 is classical EC crypto. BLOCK's own signatures
// are ML-DSA; this is for the chains that are not BLOCK.
//
// Global `Schnorr`; module.exports for tests.
(function (global) {
  'use strict';
  const inNode = (typeof module !== 'undefined' && module.exports);
  const C = inNode ? require('./crypto-core.js') : global.BLKCrypto;
  const S = inNode ? require('./secp256k1.js') : global.Secp256k1;

  const P = S.P;
  const N = S.N;

  // ---- helpers ------------------------------------------------------------
  function bytes32(x) { return S.bigTo32(x); }
  function big(b) { return S.bytesToBig(b); }

  /// SHA256(SHA256(tag) || SHA256(tag) || msg) — BIP-340's domain separation.
  /// The tag hash is prepended TWICE; doing it once is a real and silent bug,
  /// so it is written out rather than folded into a loop.
  function taggedHash(tag, ...msgs) {
    const t = C.sha256(C.utf8(tag));
    return C.sha256(C.concatBytes(t, t, ...msgs.map((m) => C.toBytes(m))));
  }

  function hasEvenY(point) { return point && (point[1] % 2n) === 0n; }

  /// lift_x: the unique point with this x and EVEN y, or null if x is not on
  /// the curve. Returning null rather than throwing matters — `verify` must
  /// answer false for a malformed key, never raise.
  function liftX(x) {
    if (x <= 0n || x >= P) return null;
    const c = S.mod(S.powMod(x, 3n, P) + 7n, P);
    const y = S.powMod(c, (P + 1n) / 4n, P);
    if (S.mod(y * y, P) !== c) return null;          // x not on the curve
    return [x, (y % 2n) === 0n ? y : P - y];
  }

  /// The x-only 32-byte public key for a private key.
  function xOnlyPublicKey(priv) {
    const d0 = big(C.toBytes(priv));
    if (!S.isValidPrivate(d0)) throw new Error('schnorr: private key out of range');
    const Pnt = S.pointMul(d0, S.G);
    return bytes32(Pnt[0]);
  }

  /// BIP-340 sign. `aux` defaults to 32 zero bytes so the published vectors
  /// reproduce exactly; pass randomness in production for side-channel margin.
  function sign(msg, priv, aux) {
    const m = C.toBytes(msg);
    const d0 = big(C.toBytes(priv));
    if (!S.isValidPrivate(d0)) throw new Error('schnorr: private key out of range');

    const Pnt = S.pointMul(d0, S.G);
    // The signing key is negated when P has odd y — this is the step that makes
    // x-only keys work, and omitting it produces signatures that verify against
    // nothing.
    const d = hasEvenY(Pnt) ? d0 : N - d0;

    const a = aux ? C.toBytes(aux) : new Uint8Array(32);
    const t = bytes32(d ^ big(taggedHash('BIP0340/aux', a)));
    const rand = taggedHash('BIP0340/nonce', t, bytes32(Pnt[0]), m);
    const k0 = S.mod(big(rand), N);
    if (k0 === 0n) throw new Error('schnorr: nonce is zero');

    const R = S.pointMul(k0, S.G);
    const k = hasEvenY(R) ? k0 : N - k0;
    const e = S.mod(big(taggedHash('BIP0340/challenge', bytes32(R[0]), bytes32(Pnt[0]), m)), N);
    const sig = C.concatBytes(bytes32(R[0]), bytes32(S.mod(k + e * d, N)));
    if (!verify(m, bytes32(Pnt[0]), sig)) {
      // BIP-340 requires the signer to verify its own output before releasing
      // it; a faulty multiplication otherwise leaks the key.
      throw new Error('schnorr: self-verification failed');
    }
    return sig;
  }

  /// BIP-340 verify. Returns a boolean and never throws, including for
  /// malformed inputs — callers treat a bad signature and a bad key alike.
  function verify(msg, pubkey, sig) {
    try {
      const m = C.toBytes(msg);
      const pk = C.toBytes(pubkey);
      const s = C.toBytes(sig);
      if (pk.length !== 32 || s.length !== 64) return false;

      const Pnt = liftX(big(pk));
      if (!Pnt) return false;

      const r = big(s.slice(0, 32));
      const sv = big(s.slice(32, 64));
      if (r >= P || sv >= N) return false;

      const e = S.mod(big(taggedHash('BIP0340/challenge', s.slice(0, 32), pk, m)), N);
      // R = s*G - e*P
      const sG = S.pointMul(sv, S.G);
      const eP = S.pointMul(e, Pnt);
      const negEP = eP ? [eP[0], S.mod(P - eP[1], P)] : null;
      const R = S.pointAdd(sG, negEP);
      if (!R) return false;                 // point at infinity
      if (!hasEvenY(R)) return false;
      return R[0] === r;
    } catch {
      return false;
    }
  }

  const API = { sign, verify, xOnlyPublicKey, liftX, taggedHash };
  global.Schnorr = API;
  if (inNode) module.exports = API;
})(typeof self !== 'undefined' ? self : (typeof window !== 'undefined' ? window : globalThis));
