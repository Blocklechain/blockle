// kaspa.test.js — vectors for the Kaspa-family address codec.
//
// WHERE THESE VECTORS COME FROM, because it is the only thing that makes them
// worth anything: each address below was handed to a REAL SYNCED NODE over its
// JSON wRPC as the `payAddress` of a `getBlockTemplate` call. That request path
// parses the address with the node's OWN implementation and answers
// "request deserialization error" for anything it cannot read, so an accepted
// template is the node certifying the string. Both chains were asked —
// kaspad 2.1.0 on mainnet and the ZKas fork 2.0.1 — and all six were accepted.
//
// This matters because a self-tested codec is worthless here. Encode/decode
// round-trips pass with the wrong polymod constants, with a 30-bit bech32
// checksum instead of CashAddr's 40-bit one, and with the final `^ 1` missing.
// Every one of those produces a string no node will take. The keys are fixed
// and trivially re-derivable (all 0x01, all 0xff, 0x00..0x1f) so anyone can
// repeat the check rather than trusting this comment.

const assert = require('assert');
const Kaspa = require('./kaspa.js');

const b = (fill) => Uint8Array.from(new Array(32).fill(fill));
const counting = Uint8Array.from(Array.from({ length: 32 }, (_, i) => i));

/** [label, 32-byte x-only pubkey, kaspa address, zkas address] */
const VECTORS = [
  [
    'all 0x01',
    b(1),
    'kaspa:qqqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszu8g5qjdh',
    'zkas:qqqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqsz5gryyjsz',
  ],
  [
    'all 0xff',
    b(255),
    'kaspa:qrllllllllllllllllllllllllllllllllllllllllllllllllll7dwxzl23r',
    'zkas:qrllllllllllllllllllllllllllllllllllllllllllllllllll79pdjm2vk',
  ],
  [
    '0x00..0x1f',
    counting,
    'kaspa:qqqqzqsrqszsvpcgpy9qkrqdpc83qygjzv2p29shrqv35xcur50p7u4jhsajr',
    'zkas:qqqqzqsrqszsvpcgpy9qkrqdpc83qygjzv2p29shrqv35xcur50p756e85a0k',
  ],
];

let checks = 0;
const check = (fn) => {
  fn();
  checks += 1;
};

// ── the vectors ───────────────────────────────────────────────────────────────

for (const [label, pub, kas, zkas] of VECTORS) {
  check(() => {
    assert.strictEqual(
      Kaspa.addressFromPublicKey(pub, 'kaspa'),
      kas,
      `${label}: kaspa address must match what kaspad accepted`,
    );
  });
  check(() => {
    assert.strictEqual(
      Kaspa.addressFromPublicKey(pub, 'zkas'),
      zkas,
      `${label}: zkas address must match what the ZKas node accepted`,
    );
  });
  check(() => {
    const back = Kaspa.decodeAddress(kas, 'kaspa');
    assert.strictEqual(back.version, 0, `${label}: schnorr P2PK is version 0`);
    assert.deepStrictEqual(Array.from(back.payload), Array.from(pub), `${label}: payload`);
  });
}

// ── the structural fact the vectors reveal ────────────────────────────────────

// For one key the DATA part is byte-identical across the two chains and only
// the 8-character checksum differs. That is a direct consequence of the prefix
// being folded into the checksum, and it is the property that makes a mainnet
// address fail to verify under a testnet prefix rather than silently decoding
// to the same key.
check(() => {
  for (const [label, , kas, zkas] of VECTORS) {
    const kasBody = kas.split(':')[1];
    const zkasBody = zkas.split(':')[1];
    assert.strictEqual(
      kasBody.slice(0, -8),
      zkasBody.slice(0, -8),
      `${label}: the payload must not depend on the prefix`,
    );
    assert.notStrictEqual(
      kasBody.slice(-8),
      zkasBody.slice(-8),
      `${label}: the checksum MUST depend on the prefix`,
    );
  }
});

// And so a well-formed address under the wrong prefix is rejected, not misread.
check(() => {
  const [, , kas] = VECTORS[0];
  const swapped = `zkas:${kas.split(':')[1]}`;
  assert.throws(
    () => Kaspa.decodeAddress(swapped, 'zkas'),
    /bad checksum/,
    'a kaspa payload relabelled zkas must fail the checksum',
  );
});

// ── rejections ────────────────────────────────────────────────────────────────

check(() => {
  const [, , kas] = VECTORS[0];
  // Flip one data character. A 40-bit checksum must catch it.
  const body = kas.split(':')[1];
  const flipped = `kaspa:${body[0] === 'q' ? 'p' : 'q'}${body.slice(1)}`;
  assert.throws(() => Kaspa.decodeAddress(flipped, 'kaspa'), /bad checksum/, 'single-char typo');
});

check(() => {
  // `b`, `i`, `o` and `1` are excluded from the charset precisely because they
  // are the characters people confuse when copying by hand. Substituted into a
  // FULL-LENGTH address, so the length check does not fire first and mask this.
  const body = VECTORS[0][2].split(':')[1];
  for (const bad of ['b', 'i', 'o', '1']) {
    const mangled = `kaspa:${bad}${body.slice(1)}`;
    assert.throws(
      () => Kaspa.decodeAddress(mangled, 'kaspa'),
      /bad character/,
      `${bad} is not in the charset`,
    );
  }
});

check(() => {
  assert.throws(() => Kaspa.decodeAddress('no-colon-here'), /no prefix/);
  assert.throws(() => Kaspa.decodeAddress('kaspa:qqq'), /too short/);
  assert.throws(() => Kaspa.decodeAddress(42), /must be a string/);
});

check(() => {
  const [, , kas] = VECTORS[0];
  assert.throws(
    () => Kaspa.decodeAddress(kas, 'kaspatest'),
    /expected prefix kaspatest/,
    'an explicit prefix mismatch is reported as such, before the checksum',
  );
});

// A truncated key is the dangerous one: it is not a typo a human makes, it is a
// slice() bug, and an address built from one is a payment nobody can recover.
check(() => {
  assert.throws(
    () => Kaspa.encodeAddress('kaspa', 0, new Uint8Array(31)),
    /needs 32 bytes, got 31/,
  );
  assert.throws(
    () => Kaspa.encodeAddress('kaspa', 0, new Uint8Array(33)),
    /needs 32 bytes, got 33/,
  );
});

check(() => {
  assert.throws(() => Kaspa.encodeAddress('kaspa', 7, new Uint8Array(32)), /unknown address version 7/);
  // Version 1 is ECDSA P2PK and takes a 33-byte COMPRESSED key, so a 32-byte
  // one must be refused rather than encoded into a dead address.
  assert.throws(() => Kaspa.encodeAddress('kaspa', 1, new Uint8Array(32)), /needs 33 bytes/);
});

// ── the pieces, checked independently of a whole address ──────────────────────

// If convertBits silently padded on the 5->8 direction, trailing garbage would
// decode to a valid-looking key. It must not.
check(() => {
  assert.throws(() => Kaspa._convertBits([1, 2, 3], 5, 8, false), /non-zero padding/);
});

check(() => {
  // The polymod of a valid address (prefix + data + checksum) is 0. That is the
  // identity the decoder relies on, asserted here directly so a change to the
  // constants fails here and not only through an address.
  const [, , kas] = VECTORS[0];
  const [prefix, body] = kas.split(':');
  const values = [];
  for (const ch of prefix) values.push(ch.charCodeAt(0) & 0x1f);
  values.push(0);
  for (const ch of body) values.push(Kaspa.CHARSET.indexOf(ch));
  assert.strictEqual(Kaspa._polymod(values), 0n, 'a valid address polymods to zero');
});

console.log(`kaspa address codec: ${checks} checks passed`);
