// Pure payout math — the revenue logic. A party's payout is the amount the
// COUNTERPARTY deposited, minus the protocol fee (bps) and minus the gas the
// relayer pays to send this payout (× margin), so every swap is net-positive for
// the operator and the fee is pure profit on top of covered costs.
//
//   fee   = floor(deposited × feeBps / 10000)
//   gas   = ceil(gasCostBaseUnits × gasMarginX)
//   net   = deposited − fee − gas         (what the recipient receives)
//
// All base units, BigInt-exact. Throws if the deposit can't cover fee+gas (the
// swap can't settle profitably → it refunds instead).

export interface PayoutBreakdown {
  deposited: bigint;
  fee: bigint; // → treasury
  gas: bigint; // retained to cover the on-chain send
  net: bigint; // → recipient
}

export function computePayout(args: {
  depositedBaseUnits: string | bigint;
  feeBps: number;
  gasCostBaseUnits: string | bigint;
  gasMarginX: number;
  /** On-chain sends this settlement makes from the deposit: the payout, plus the
   *  fee-to-treasury sweep (so the hot wallet never holds the fee) = 2 by default.
   *  Pass 1 for a refund (single send, no fee). */
  numSends?: number;
}): PayoutBreakdown {
  const deposited = BigInt(args.depositedBaseUnits);
  if (deposited <= 0n) throw new Error("deposit must be positive");
  const fee = (deposited * BigInt(Math.max(0, Math.floor(args.feeBps)))) / 10000n;
  // ceil(gasCost × margin) per send, × numSends. Margin to 4 dp, integer-exact.
  const gasCost = BigInt(args.gasCostBaseUnits);
  const marginMilli = BigInt(Math.max(0, Math.round(args.gasMarginX * 10000)));
  const perSend = (gasCost * marginMilli + 9999n) / 10000n; // ceil
  const gas = perSend * BigInt(Math.max(1, args.numSends ?? 2));
  const net = deposited - fee - gas;
  if (net <= 0n) {
    throw new Error("deposit too small to cover fee + gas");
  }
  return { deposited, fee, gas, net };
}
