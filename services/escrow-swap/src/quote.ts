// Instant-swap quote math (relayer-as-counterparty: the user deposits `from`, the
// relayer pays `to` from its float). Pure + BigInt-exact. Prices are integer
// micro-units of a common numeraire (e.g. micro-USD) so there are no floats.
//
//   grossTo = depositFrom × priceFrom/priceTo × 10^(decTo − decFrom)
//   fee     = floor(grossTo × feeBps / 10000)         → swept to treasury[toChain]
//   gas     = ceil(gasCost × margin)                  → covers the payout send
//   net     = grossTo − fee − gas                     → paid to the user
//
// The relayer's profit per swap is `fee` (plus any spread baked into the prices).

export interface Quote {
  grossTo: bigint;
  fee: bigint;
  gas: bigint;
  net: bigint; // what the user receives in the `to` asset, base units
}

export function computeQuote(a: {
  depositFromBaseUnits: string | bigint;
  decFrom: number;
  priceFromMicro: string | bigint; // micro-numeraire per 1 whole `from`
  decTo: number;
  priceToMicro: string | bigint; // micro-numeraire per 1 whole `to`
  feeBps: number;
  gasCostBaseUnits: string | bigint;
  gasMarginX: number;
}): Quote {
  const dep = BigInt(a.depositFromBaseUnits);
  if (dep <= 0n) throw new Error("deposit must be positive");
  const pf = BigInt(a.priceFromMicro);
  const pt = BigInt(a.priceToMicro);
  if (pf <= 0n || pt <= 0n) throw new Error("prices must be positive");

  // grossTo = dep × pf/pt × 10^decTo / 10^decFrom, integer-exact via a single
  // numerator/denominator so no precision is lost before the final floor.
  const pow = (n: number) => 10n ** BigInt(Math.max(0, n));
  const numerator = dep * pf * pow(a.decTo);
  const denominator = pt * pow(a.decFrom);
  const grossTo = numerator / denominator; // floor

  const fee = (grossTo * BigInt(Math.max(0, Math.floor(a.feeBps)))) / 10000n;
  const marginMilli = BigInt(Math.max(0, Math.round(a.gasMarginX * 10000)));
  const gas = (BigInt(a.gasCostBaseUnits) * marginMilli + 9999n) / 10000n; // ceil, one payout send
  const net = grossTo - fee - gas;
  if (net <= 0n) throw new Error("amount too small to cover fee + gas");
  return { grossTo, fee, gas, net };
}
