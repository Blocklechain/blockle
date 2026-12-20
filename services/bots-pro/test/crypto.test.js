import { test } from 'node:test';
import assert from 'node:assert/strict';
import { encryptSecret, decryptSecret, signToken, verifyToken, clientOrderId, last4 } from '../src/crypto.js';

const K1 = Buffer.alloc(32, 1).toString('base64');
const K2 = Buffer.alloc(32, 2).toString('base64');

test('envelope: round-trips and binds to AAD', () => {
  const rec = encryptSecret('super-secret-key', { masterKeyB64: K1, aad: 'u1:binance' });
  assert.equal(decryptSecret(rec, { masterKeysB64: [K1], aad: 'u1:binance' }), 'super-secret-key');
  // wrong AAD (swapped owner) must fail to authenticate
  assert.throws(() => decryptSecret(rec, { masterKeysB64: [K1], aad: 'u2:binance' }));
});

test('envelope: rotation — decrypts with prev key, rejects unknown key', () => {
  const rec = encryptSecret('abc', { masterKeyB64: K1, aad: '' });
  assert.equal(decryptSecret(rec, { masterKeysB64: [K2, K1] }), 'abc'); // current fails, prev works
  assert.throws(() => decryptSecret(rec, { masterKeysB64: [K2] }));
});

test('envelope: tampered ciphertext fails the auth tag', () => {
  const rec = encryptSecret('abc', { masterKeyB64: K1 });
  const bad = { ...rec, ct: Buffer.from('zzzz').toString('base64') };
  assert.throws(() => decryptSecret(bad, { masterKeysB64: [K1] }));
});

test('signed token: verifies and expires', () => {
  const t = signToken({ a: 1 }, 'sek', 1000);
  assert.equal(verifyToken(t, 'sek').a, 1);
  assert.equal(verifyToken(t, 'wrong'), null);
  const expired = signToken({ a: 1 }, 'sek', -1);
  assert.equal(verifyToken(expired, 'sek'), null);
});

test('clientOrderId is deterministic per (bot,intent) — idempotency key', () => {
  assert.equal(clientOrderId('bot1', 'grid:3:buy'), clientOrderId('bot1', 'grid:3:buy'));
  assert.notEqual(clientOrderId('bot1', 'grid:3:buy'), clientOrderId('bot1', 'grid:4:buy'));
});

test('last4 only exposes the tail', () => { assert.equal(last4('ABCDEFGH'), 'EFGH'); });
