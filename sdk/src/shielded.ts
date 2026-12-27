// Shielded (private) BLOCK sends — the SDK's reach into BLOCK's native,
// post-quantum STARK shielded pool (docs/shielded-block.md, Phase 1).
//
// BLOCK already has a shielded pool in consensus (note commitments, nullifiers,
// winterfell STARK spend/transfer proofs, in-consensus verification) and a full
// shielded wallet in the Rust node CLI (shield / unshield / zsend / zaddress /
// scan / viewkey). This module is the SDK-facing surface so the marketplace /
// portal / an agent can *request* a shielded BLOCK send.
//
// WHAT IS AND ISN'T HERE (honest scope):
//   * The address + note framing below is byte-identical to consensus and the
//     node CLI (ML-KEM-768 shielded addresses, SPEC §6 memo layout). It is pure
//     and fully testable.
//   * Producing a *submittable* shielded transaction needs the winterfell STARK
//     prover + the spender's note store + the on-chain note tree. That prover is
//     Rust; it is NOT yet compiled to wasm (Phase-1-remaining per the design
//     doc). So this module takes a pluggable `ShieldedProver` backend and, when
//     none is wired, FAILS CLOSED — it never emits an unprovable transaction and
//     never silently downgrades a requested shielded send to a transparent one
//     (that would leak the very thing the caller asked to hide).
//
// Amounts are BASE UNITS (bigint). Note secrets are keys: a ShieldedProver must
// keep them in the agent's own process / signer, never in a shared service.

/** Human-readable prefix of a shielded address (an ML-KEM-768 encapsulation
 *  key, hex-encoded). Matches `blockle zaddress`. */
export const ZADDR_PREFIX = "zblockpk";

/** ML-KEM-768 (FIPS 203) sizes, in bytes. */
export const KEM_EK_LEN = 1184; // encapsulation key = the shielded-address payload
export const KEM_CT_LEN = 1088; // ciphertext
export const KEM_DK_LEN = 2400; // decapsulation key = incoming viewing key

/** On-chain encrypted-note memo length: `kem_ct(1088) ‖ enc(value)(8) ‖ tag(32)`. */
export const MEMO_LEN = KEM_CT_LEN + 8 + 32; // 1128

/** How a BLOCK send should be routed. `transparent` is the ordinary public
 *  send; `shielded` routes through the native shielded pool (hidden amount). */
export type PrivacyMode = "transparent" | "shielded";

/** A parsed, validated shielded address. */
export interface ShieldedAddress {
  /** The full `zblockpk…` string. */
  readonly address: string;
  /** Hex of the raw ML-KEM-768 encapsulation key (no prefix). */
  readonly ekHex: string;
}

const HEX_RE = /^[0-9a-fA-F]*$/;

/**
 * Parse and validate a `zblockpk…` shielded address. Fails closed on a bad
 * prefix, non-hex payload, or wrong length (does not confirm the key is a valid
 * ML-KEM point — that check lives in the prover/wasm, which has the KEM lib).
 */
export function parseShieldedAddress(addr: string): ShieldedAddress {
  if (typeof addr !== "string" || !addr.startsWith(ZADDR_PREFIX)) {
    throw new Error(`shielded address must start with "${ZADDR_PREFIX}"`);
  }
  const ekHex = addr.slice(ZADDR_PREFIX.length);
  if (!HEX_RE.test(ekHex)) {
    throw new Error("shielded address payload is not valid hex");
  }
  if (ekHex.length !== KEM_EK_LEN * 2) {
    throw new Error(
      `shielded address is ${ekHex.length / 2} bytes, expected ${KEM_EK_LEN} (ML-KEM-768)`,
    );
  }
  return { address: addr, ekHex: ekHex.toLowerCase() };
}

/** True if `addr` is a syntactically valid shielded address. */
export function isShieldedAddress(addr: string): boolean {
  try {
    parseShieldedAddress(addr);
    return true;
  } catch {
    return false;
  }
}

/** What the SDK hands a prover backend to build a hidden-amount shielded send. */
export interface ShieldedSendRequest {
  /** Recipient shielded address (`zblockpk…`). */
  to: string;
  /** Amount to send, base units. */
  amount: bigint;
  /** Fee, base units (public on a shielded transfer — only the fee is). */
  fee: bigint;
}

/** The raw signed transaction a prover produced, ready to submit. */
export interface ShieldedBuiltTx {
  txid: string;
  /** hex bincode transaction to submit to the node. */
  raw: string;
  fee?: bigint;
}

/**
 * The backend that actually builds a shielded transaction: it holds the
 * spender's note store, derives the anchor + merkle branch from the on-chain
 * note tree, and runs the winterfell STARK prover (natively, or via a future
 * `blockle-wasm` / `blockle-shielded-ffi` prover). It is injected by the host
 * so note secrets never leave the agent's own process.
 */
export interface ShieldedProver {
  buildShieldedSend(req: ShieldedSendRequest): Promise<ShieldedBuiltTx>;
}

/**
 * Error thrown when a shielded send is requested but no prover backend is
 * configured. Callers must treat this as a hard stop — NOT a cue to fall back to
 * a transparent send, which would publicly reveal the amount and recipient the
 * caller asked to shield.
 */
export class ShieldedProverUnavailableError extends Error {
  constructor() {
    super(
      "shielded send requested but no ShieldedProver is configured. The STARK " +
        "prover is not yet compiled to wasm (docs/shielded-block.md Phase 1 " +
        "remaining); wire a prover backend via setShieldedProver(). Refusing to " +
        "fall back to a transparent send — that would leak the amount/recipient.",
    );
    this.name = "ShieldedProverUnavailableError";
  }
}

/**
 * Fail-closed resolution of a prover for a shielded send: validates the
 * recipient address and returns the prover, or throws if none is configured.
 * Pure (no I/O), so the gating is unit-testable without a wallet or wasm.
 */
export function resolveShieldedSend(
  prover: ShieldedProver | null | undefined,
  req: ShieldedSendRequest,
): ShieldedProver {
  // Validate the recipient up front so a bad address fails before anything is
  // built, regardless of whether a prover is present.
  parseShieldedAddress(req.to);
  if (req.amount <= 0n) throw new Error("shielded amount must be positive");
  if (req.fee < 0n) throw new Error("shielded fee must be non-negative");
  if (!prover) throw new ShieldedProverUnavailableError();
  return prover;
}
