// kaspa.js — Kaspa-family address codec (KAS, and the ZKas fork).
//
// Kaspa's address is NOT bech32 or bech32m, which is the trap: it looks like
// one, it shares the charset, and a bech32 library will encode something that
// round-trips through itself perfectly and that no Kaspa node will accept.
// The format is Bitcoin Cash's CashAddr construction with Kaspa's own prefix
// handling, and the differences are all in the checksum:
//
//   * the checksum is 40 bits (8 characters), not bech32's 30 bits (6)
//   * the polymod generator is CashAddr's five 40-bit constants, not bech32's
//     five 30-bit ones
//   * the prefix is folded in as each character & 0x1f followed by a single
//     zero separator byte — there is no bech32 "expand to high bits, then low
//     bits" step
//   * the final value is XORed with 1
//
// Addresses are `prefix:payload+checksum`, where the payload is a version byte
// followed by the key material, converted to 5-bit groups:
//
//   version 0  Schnorr P2PK, 32-byte x-only public key   <- the standard one
//   version 1  ECDSA P2PK, 33-byte compressed public key
//   version 8  P2SH, 32-byte script hash
//
// Version 0 is what `Schnorr.xOnlyPublicKey()` produces, which is why that
// primitive landed first.
//
// VERIFICATION. The vectors in kaspa.test.js are not this file's own output.
// A codec tested against itself passes with the wrong generator constants, the
// wrong checksum length, and a missing XOR — the round trip is self-consistent
// in every one of those cases. They were taken by handing candidate strings to
// a real kaspad's RPC, whose request deserializer parses an address through the
// node's own implementation and rejects anything it cannot read. That makes the
// node the oracle rather than this code.

(function () {
  'use strict';

  const CHARSET = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';

  /** Reverse of CHARSET, for decoding. Built once. */
  const CHARSET_INV = (() => {
    const m = new Map();
    for (let i = 0; i < CHARSET.length; i++) m.set(CHARSET[i], i);
    return m;
  })();

  /**
   * Payload length each version requires, in bytes, excluding the version byte.
   * Enforced on both encode and decode: a 31-byte "public key" is a truncation
   * bug, and an address built from one is a payment sent nowhere recoverable.
   */
  const VERSION_LENGTHS = { 0: 32, 1: 33, 8: 32 };

  /**
   * CashAddr's polymod, over 5-bit groups, in 40-bit arithmetic.
   *
   * BigInt rather than Number: the running value reaches 40 bits and the
   * generator constants are 40-bit, so doubles would lose the low bits through
   * `^` (which coerces to int32) and produce a checksum that is wrong in a way
   * only a real node would notice.
   */
  function polymod(values) {
    let c = 1n;
    for (const d of values) {
      const c0 = c >> 35n;
      c = ((c & 0x07ffffffffn) << 5n) ^ BigInt(d);
      if (c0 & 0x01n) c ^= 0x98f2bc8e61n;
      if (c0 & 0x02n) c ^= 0x79b76d99e2n;
      if (c0 & 0x04n) c ^= 0xf33e5fb3c4n;
      if (c0 & 0x08n) c ^= 0xae2eabe2a8n;
      if (c0 & 0x10n) c ^= 0x1e4f43e470n;
    }
    return c ^ 1n;
  }

  /** Each prefix character's low 5 bits, then the zero separator. */
  function prefix5(prefix) {
    const out = [];
    for (const ch of prefix) out.push(ch.charCodeAt(0) & 0x1f);
    out.push(0);
    return out;
  }

  /**
   * Regroup bits. Used 8->5 on encode and 5->8 on decode.
   *
   * On the 5->8 direction `pad` is false and leftover bits must be zero —
   * that check is what rejects an address carrying trailing garbage that would
   * otherwise decode to a valid-looking key.
   */
  function convertBits(data, from, to, pad) {
    let acc = 0;
    let bits = 0;
    const out = [];
    const maxv = (1 << to) - 1;
    for (const value of data) {
      if (value < 0 || value >> from !== 0) throw new Error('kaspa: value out of range');
      acc = (acc << from) | value;
      bits += from;
      while (bits >= to) {
        bits -= to;
        out.push((acc >> bits) & maxv);
      }
    }
    if (pad) {
      if (bits > 0) out.push((acc << (to - bits)) & maxv);
    } else if (bits >= from || ((acc << (to - bits)) & maxv) !== 0) {
      throw new Error('kaspa: non-zero padding');
    }
    return out;
  }

  function checksum5(payload5, prefix) {
    const cs = polymod([...prefix5(prefix), ...payload5, 0, 0, 0, 0, 0, 0, 0, 0]);
    const out = [];
    // 40 bits, most significant group first.
    for (let i = 7; i >= 0; i--) out.push(Number((cs >> BigInt(5 * i)) & 0x1fn));
    return out;
  }

  /**
   * Encode `payload` (the key material, WITHOUT the version byte) as an
   * address under `prefix`.
   */
  function encodeAddress(prefix, version, payload) {
    const expected = VERSION_LENGTHS[version];
    if (expected === undefined) throw new Error(`kaspa: unknown address version ${version}`);
    const bytes = Uint8Array.from(payload);
    if (bytes.length !== expected) {
      throw new Error(
        `kaspa: version ${version} needs ${expected} bytes, got ${bytes.length}`,
      );
    }
    const payload5 = convertBits([version, ...bytes], 8, 5, true);
    const all = [...payload5, ...checksum5(payload5, prefix)];
    let out = '';
    for (const v of all) out += CHARSET[v];
    return `${prefix}:${out}`;
  }

  /**
   * Decode an address, verifying the checksum.
   *
   * `expectedPrefix`, when given, is checked too. That matters more here than
   * on most chains: the checksum covers the prefix, so a mainnet address will
   * fail to verify under a testnet prefix rather than silently decoding — but
   * only if the caller passes the prefix it meant, which is easy to forget.
   */
  function decodeAddress(address, expectedPrefix) {
    if (typeof address !== 'string') throw new Error('kaspa: address must be a string');
    const colon = address.indexOf(':');
    if (colon <= 0) throw new Error('kaspa: address has no prefix');
    const prefix = address.slice(0, colon);
    const body = address.slice(colon + 1);
    if (expectedPrefix !== undefined && prefix !== expectedPrefix) {
      throw new Error(`kaspa: expected prefix ${expectedPrefix}, got ${prefix}`);
    }
    if (body.length < 9) throw new Error('kaspa: address too short');

    const values = [];
    for (const ch of body) {
      const v = CHARSET_INV.get(ch);
      if (v === undefined) throw new Error(`kaspa: bad character ${JSON.stringify(ch)}`);
      values.push(v);
    }

    // polymod over prefix + everything (payload AND checksum) is 0 for a valid
    // address, which is the standard way to check without re-deriving.
    if (polymod([...prefix5(prefix), ...values]) !== 0n) {
      throw new Error('kaspa: bad checksum');
    }

    const payload5 = values.slice(0, values.length - 8);
    const bytes = convertBits(payload5, 5, 8, false);
    const version = bytes[0];
    const payload = Uint8Array.from(bytes.slice(1));
    const expected = VERSION_LENGTHS[version];
    if (expected === undefined) throw new Error(`kaspa: unknown address version ${version}`);
    if (payload.length !== expected) {
      throw new Error(`kaspa: version ${version} needs ${expected} bytes, got ${payload.length}`);
    }
    return { prefix, version, payload };
  }

  /** The standard Schnorr P2PK address for an x-only public key. */
  function addressFromPublicKey(xOnlyPubkey, prefix) {
    return encodeAddress(prefix || 'kaspa', 0, xOnlyPubkey);
  }

  const API = {
    CHARSET,
    encodeAddress,
    decodeAddress,
    addressFromPublicKey,
    // Exported for the test, which checks the polymod against CashAddr's own
    // documented behaviour rather than only through a whole address.
    _polymod: polymod,
    _convertBits: convertBits,
  };

  if (typeof module !== 'undefined' && module.exports) module.exports = API;
  if (typeof globalThis !== 'undefined') globalThis.KaspaAddress = API;
})();
