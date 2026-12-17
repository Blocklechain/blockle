// Address-derivation cross-checks. A payout sent to the wrong address is lost, so
// each signer's hot address is verified against an INDEPENDENT derivation (@noble
// + bech32/bs58), not the same library that builds it. This catches a wrong curve,
// hash, network byte, or encoding before any real funds move.
import { test } from "node:test";
import assert from "node:assert/strict";
import { secp256k1 } from "@noble/curves/secp256k1";
import { ed25519 } from "@noble/curves/ed25519";
import { sha256 } from "@noble/hashes/sha256";
import { ripemd160 } from "@noble/hashes/ripemd160";
import { keccak_256 } from "@noble/hashes/sha3";
import { bech32 } from "bech32";
import bs58mod from "bs58";
import { EvmHotSigner } from "../src/chains/evm";
import { SolanaHotSigner } from "../src/chains/solana";
import { UtxoHotSigner } from "../src/chains/utxo";

const bs58 = (bs58mod as any).default ?? bs58mod;
const PRIV = "59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d";
const hex = (u: Uint8Array) => Buffer.from(u).toString("hex");
const DUMMY = "http://127.0.0.1:1"; // providers are lazy; no network on construct

function b58check(version: number, payload: Uint8Array): string {
  const body = Uint8Array.from([version, ...payload]);
  const chk = sha256(sha256(body)).slice(0, 4);
  return bs58.encode(Uint8Array.from([...body, ...chk]));
}
function p2wpkh(hrp: string, pub: Uint8Array): string {
  const h160 = ripemd160(sha256(pub));
  return bech32.encode(hrp, [0x00, ...bech32.toWords(h160)]);
}

test("EVM hot address = keccak256(uncompressed pubkey)[-20:] (independent)", () => {
  const pub = secp256k1.getPublicKey(PRIV, false); // 65 bytes, 0x04||X||Y
  const expected = "0x" + hex(keccak_256(pub.slice(1)).slice(-20));
  const s = new EvmHotSigner({ chain: "ethereum", rpcUrl: DUMMY, nativeSymbol: "ETH", privateKeyHex: PRIV });
  assert.equal(s.address.toLowerCase(), expected);
});

test("Solana hot address = base58(ed25519 pubkey) (independent)", () => {
  const pub = ed25519.getPublicKey(PRIV); // seed → 32-byte pubkey
  const expected = bs58.encode(pub);
  const s = new SolanaHotSigner({ rpcUrl: DUMMY, privateKeyHex: PRIV });
  assert.equal(s.address, expected);
});

test("Bitcoin hot address = bech32 P2WPKH over hash160(pubkey) (independent)", () => {
  const pub = secp256k1.getPublicKey(PRIV, true); // compressed
  const expected = p2wpkh("bc", pub);
  const s = new UtxoHotSigner({ chain: "bitcoin", apiUrl: DUMMY, nativeSymbol: "BTC", privateKeyHex: PRIV });
  assert.equal(s.address, expected);
});

test("Litecoin hot address = bech32 'ltc' P2WPKH (independent)", () => {
  const pub = secp256k1.getPublicKey(PRIV, true);
  const expected = p2wpkh("ltc", pub);
  const s = new UtxoHotSigner({ chain: "litecoin", apiUrl: DUMMY, nativeSymbol: "LTC", privateKeyHex: PRIV });
  assert.equal(s.address, expected);
});

test("Dogecoin hot address = base58check(0x1e, hash160(pubkey)) (independent)", () => {
  const pub = secp256k1.getPublicKey(PRIV, true);
  const expected = b58check(0x1e, ripemd160(sha256(pub)));
  const s = new UtxoHotSigner({ chain: "dogecoin", apiUrl: DUMMY, nativeSymbol: "DOGE", privateKeyHex: PRIV });
  assert.equal(s.address, expected);
});

test("EVM depositStatus returns unseen without a txid hint", async () => {
  const s = new EvmHotSigner({ chain: "base", rpcUrl: DUMMY, nativeSymbol: "ETH", privateKeyHex: PRIV });
  assert.deepEqual(await s.depositStatus({}), { confirmations: 0, amountBaseUnits: "0" });
});

test("send refuses an unconfigured token (never sends the wrong asset)", async () => {
  const evm = new EvmHotSigner({ chain: "ethereum", rpcUrl: DUMMY, nativeSymbol: "ETH", privateKeyHex: PRIV });
  await assert.rejects(() => evm.send({ chain: "ethereum", to: "0x0", asset: "USDC", amountBaseUnits: "1" }), /no ERC-20/);
  const sol = new SolanaHotSigner({ rpcUrl: DUMMY, privateKeyHex: PRIV });
  await assert.rejects(
    () => sol.send({ chain: "solana", to: "11111111111111111111111111111111", asset: "USDC", amountBaseUnits: "1" }),
    /no SPL/,
  );
});
