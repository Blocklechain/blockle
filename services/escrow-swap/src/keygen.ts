#!/usr/bin/env node
// Generate the relayer hot wallets, one per chain family, and write them to a
// git-ignored env file (chmod 600). ONLY public addresses are printed — private
// keys never touch stdout. The EVM key is a BIP32 SEED (per-swap HD deposit
// addresses); the same seed serves every EVM chain.
//
//   npm run genkeys               # writes ./.hotkeys.env
//   npm run genkeys -- /secure/path.env
//
// SECURITY: for MAINNET, generate on the box that will run the service, in a
// secure environment, and treat .hotkeys.env as a secret (back it up offline,
// never commit, never paste). This tool is the bootstrap, not a vault.
import * as fs from "fs";
import { ethers } from "ethers";
import { Keypair } from "@solana/web3.js";
import { deriveEvmKey } from "./chains/evm";
import * as bitcoin from "bitcoinjs-lib";
import { ECPairFactory } from "ecpair";
import * as ecc from "@bitcoinerlab/secp256k1";
import * as crypto from "crypto";

bitcoin.initEccLib(ecc);
const ECPair = ECPairFactory(ecc);

const LITECOIN = {
  messagePrefix: "\x19Litecoin Signed Message:\n",
  bech32: "ltc",
  bip32: { public: 0x019da462, private: 0x019d9cfe },
  pubKeyHash: 0x30,
  scriptHash: 0x32,
  wif: 0xb0,
} as bitcoin.networks.Network;
const DOGECOIN = {
  messagePrefix: "\x19Dogecoin Signed Message:\n",
  bech32: "",
  bip32: { public: 0x02facafd, private: 0x02fac398 },
  pubKeyHash: 0x1e,
  scriptHash: 0x16,
  wif: 0x9e,
} as bitcoin.networks.Network;

function utxoAddresses(keyHex: string): Record<string, string> {
  const key = ECPair.fromPrivateKey(Buffer.from(keyHex, "hex"));
  const pubkey = Buffer.from(key.publicKey);
  const btc = bitcoin.payments.p2wpkh({ pubkey, network: bitcoin.networks.bitcoin }).address!;
  const ltc = bitcoin.payments.p2wpkh({ pubkey, network: LITECOIN }).address!;
  const doge = bitcoin.payments.p2pkh({ pubkey, network: DOGECOIN }).address!;
  return { bitcoin: btc, litecoin: ltc, dogecoin: doge };
}

function main(): void {
  const out = process.argv[2] || "./.hotkeys.env";

  const evm = ethers.Wallet.createRandom();
  const sol = Keypair.generate();
  const utxoKey = crypto.randomBytes(32).toString("hex");
  const utxoAddr = utxoAddresses(utxoKey);

  const evmKey = evm.privateKey.replace(/^0x/, "");
  const solKey = Buffer.from(sol.secretKey).toString("hex");

  const lines = [
    "# Relayer hot keys — SECRET. git-ignored. Do not commit or paste.",
    `# generated ${new Date().toISOString()}`,
    "",
    "# EVM (one SEED → every EVM chain; per-swap HD deposit addresses at",
    "#  m/44'/60'/0'/0/<index>. Index 0 is the primary/float address below.)",
    `ESCROW_HOTKEY_EVM=${evmKey}`,
    "",
    "# Solana (64-byte secret key, hex)",
    `ESCROW_HOTKEY_SOLANA=${solKey}`,
    "",
    "# UTXO family (one 32-byte key → BTC/LTC/DOGE addresses)",
    `ESCROW_HOTKEY_BITCOIN=${utxoKey}`,
    `ESCROW_HOTKEY_LITECOIN=${utxoKey}`,
    `ESCROW_HOTKEY_DOGECOIN=${utxoKey}`,
    "",
  ].join("\n");

  fs.writeFileSync(out, lines, { mode: 0o600 });
  try {
    fs.chmodSync(out, 0o600);
  } catch {
    /* best effort */
  }

  // Public addresses only — safe to display. Keys stay in the file.
  console.log(`\nWrote hot keys to ${out} (chmod 600 — keep secret, never commit).\n`);
  console.log("Fund these relayer hot addresses (public):");
  // The EVM key is a BIP32 SEED; the primary/float address is the index-0
  // derivation (NOT the raw key's address). Per-swap deposits derive their own
  // addresses at index >= 1 and are funded by the depositor, not the operator.
  console.log(`  EVM float (m/44'/60'/0'/0/0): ${deriveEvmKey(evmKey, 0).address}`);
  console.log(`  Solana:               ${sol.publicKey.toBase58()}`);
  console.log(`  Bitcoin:              ${utxoAddr.bitcoin}`);
  console.log(`  Litecoin:             ${utxoAddr.litecoin}`);
  console.log(`  Dogecoin:             ${utxoAddr.dogecoin}`);
  console.log(
    "\nLoad before starting the service, e.g.:  set -a; . ./.hotkeys.env; set +a; npm start\n",
  );
}

main();
