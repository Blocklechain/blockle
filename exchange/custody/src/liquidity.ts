// -----------------------------------------------------------------------------
// WITHDRAWAL LIQUIDITY — what can actually be withdrawn, per chain, right now.
//
// WHY THIS IS PUBLISHED RATHER THAN HIDDEN.
//
// A customer holding 500 USDT does not hold "500 USDT". They hold a claim on
// inventory that physically sits on specific chains. If the venue has 500 units
// on Tron and nothing on BNB Smart Chain, a BSC withdrawal cannot be paid — and
// no conversion exists to fix that at the custody layer (see assets.ts).
//
// The dishonest options are: show the network picker anyway and fail after the
// customer commits, or silently queue them with no explanation. Both read to a
// customer as "the exchange has lost my money".
//
// The honest option is to say, up front and per chain, how much is available.
// That turns an inventory problem into an informed choice: the customer picks a
// chain that can actually pay, gets their funds immediately, and never sees a
// failure. It is also a live proof-of-reserves, which is worth something on its
// own for a venue nobody has heard of yet.
//
// AVAILABILITY IS NOT INVENTORY. Two deductions matter:
//
//   COMMITTED  withdrawals already approved for this chain but not yet on it.
//              Those units are spoken for. Ignoring them is how a venue
//              promises the same coins to two people.
//
//   HALTED     the reconciliation interlock. If books and custody disagree for
//              an asset, nothing is available on any of its chains, whatever
//              the inventory says — because the inventory number is exactly
//              what is in question.
//
// WHAT IS DELIBERATELY NOT PUBLISHED: customer balances, address-level
// holdings, or anything that identifies who holds what. Aggregate inventory per
// chain is a treasury fact; per-customer data is not.
// -----------------------------------------------------------------------------

import { ASSETS, custodyIds, networkOf, withdrawalNetworks } from "./assets";
import { AccountKind, type Ledger } from "./ledger";

/** Where pending per-network commitments come from. Injected, so testable. */
export interface CommitmentSource {
	/**
	 * Units already committed to each network by withdrawals that are
	 * requested/screened/approved/submitted but not yet settled.
	 *
	 * Keyed by qualified custody id, e.g. "USDT.TRC20".
	 */
	committedByNetwork(symbol: string): Map<string, bigint>;
}

/** Assets whose withdrawals the reconciler has halted. */
export interface HaltSource {
	halted(symbol: string): boolean;
	reason(symbol: string): string;
}

export const NOTHING_HALTED: HaltSource = {
	halted: () => false,
	reason: () => "",
};

/**
 * Can a customer actually be handed a receive address for this asset today?
 *
 * WHY THIS EXISTS. An asset with no inventory used to be reported as "no
 * liquidity on this network right now", which is true and useless: it reads as
 * a transient outage on a venue that has simply never been funded. The better
 * message is that deposits are open and trading follows — but ONLY where a
 * deposit can genuinely be received.
 *
 * Telling a customer to deposit into an asset whose address path does not work
 * is the single worst thing this service could say. It is the exact failure the
 * listing registry's header warns about: "a lie that costs someone a deposit
 * into an address that does not exist". So the invitation is gated on evidence,
 * and the evidence is supplied here rather than assumed from configuration —
 * a BitGo wallet existing is NOT proof that address minting works, which is why
 * ETH, SOL and BNB have wallets and have never issued an address.
 */
export interface DepositRail {
	/**
	 * `network` is undefined for a single-chain asset, matching the rule on
	 * `NetworkLiquidity.native`.
	 */
	canReceive(asset: string, network: string | undefined): boolean;
}

/**
 * The default: NOTHING is depositable.
 *
 * Fail closed, deliberately. A caller that forgets to supply a rail gets the
 * reticent message ("not available yet") rather than an invitation to deposit
 * into a rail nobody has verified. The failure mode of forgetting must be
 * silence, not a promise.
 */
export const NO_DEPOSITS: DepositRail = { canReceive: () => false };

export interface NetworkLiquidity {
	/**
	 * The chain id — or, for a SINGLE-CHAIN asset, the asset symbol.
	 *
	 * The fallback is deliberate here: this view needs one row per holding and
	 * a row needs a name. But it is NOT a network id a caller may pass back,
	 * and `native` below is how to tell.
	 */
	readonly network: string;
	/**
	 * TRUE WHEN THE ASSET HAS NO NETWORKS AT ALL, so `network` above is a label
	 * rather than a chain.
	 *
	 * Added because the deposit screen could not tell the difference. It read
	 * `network: "BTC"` from /v1/withdrawal-options, put it in the chain
	 * dropdown, and sent `?asset=BTC&network=BTC` — which the deposit path
	 * refuses outright, correctly: a qualified id for a single-chain coin means
	 * the caller has confused it with a token. Every single-chain asset was
	 * therefore impossible to provision an address for, 578 requests all
	 * 400-ing, which is what kept `deposit:addresses` at NONE and the go-live
	 * gate shut.
	 *
	 * A caller that sees `native: true` must send NO network.
	 */
	readonly native: boolean;
	readonly label: string;
	/** Confirmed inventory on this chain, in base units. */
	readonly held: bigint;
	/** Already promised to other withdrawals on this chain. */
	readonly committed: bigint;
	/** held - committed, floored at zero. What a customer can take now. */
	readonly available: bigint;
	/** False when nothing can be withdrawn over this chain. */
	readonly open: boolean;
	/** Why it is closed, in words a customer can act on. */
	readonly closedReason: string | undefined;
	/**
	 * TRUE when the chain cannot pay out yet but CAN take a deposit.
	 *
	 * Distinct from `open` on purpose: `open` governs withdrawals and trading,
	 * and this governs whether the deposit screen should offer the asset. A row
	 * can be closed and depositable at the same time, which is precisely the
	 * state of an asset the venue has listed but not yet funded.
	 *
	 * NEVER true while `halted` — see the halt branch below.
	 */
	readonly depositOnly: boolean;
}

export interface AssetLiquidity {
	readonly asset: string;
	readonly decimals: number;
	/** Total owed to customers and fees across all chains. */
	readonly liabilities: bigint;
	/** Sum of inventory across all chains. */
	readonly totalHeld: bigint;
	/** Cheapest-first, which is the order a picker should offer. */
	readonly networks: readonly NetworkLiquidity[];
	/** The largest single withdrawal payable right now, on any one chain. */
	readonly maxSingleWithdrawal: bigint;
	readonly halted: boolean;
}

/**
 * Dust floor: below this a chain is treated as empty.
 *
 * A chain holding 3 base units is not usefully "open" — the withdrawal would
 * cost more in network fees than it moves, and showing it as available invites
 * a customer to pick a chain that will immediately reject them for being under
 * the minimum. Expressed in base units per asset's decimals.
 */
function dustFloor(decimals: number): bigint {
	// ~0.001 of a whole unit, which is a cent for a stablecoin.
	return decimals >= 3 ? 10n ** BigInt(decimals - 3) : 1n;
}

export function assetLiquidity(
	ledger: Ledger,
	symbol: string,
	commitments: CommitmentSource,
	halts: HaltSource = NOTHING_HALTED,
	rail: DepositRail = NO_DEPOSITS,
): AssetLiquidity {
	const def = ASSETS[symbol];
	if (def === undefined) throw new Error(`unknown asset ${symbol}`);

	const inventory = ledger.custodyByNetwork(symbol);
	/*
	 * DOES THE VENUE HOLD THIS ASSET AT ALL, anywhere?
	 *
	 * Needed before the per-network loop because it decides which of three
	 * different things an empty chain means, and they are not interchangeable:
	 *
	 *   held elsewhere  -> this NETWORK is dry; the asset is fine and the
	 *                      customer should be sent to the chain that has it
	 *   held nowhere,   -> the venue has never been funded; deposits are the
	 *   rail proven        way in, and saying so is useful
	 *   held nowhere,   -> nothing a customer can do here
	 *   no rail
	 *
	 * Conflating the first with the third is what the earlier wording did, and
	 * it is the worse direction to err: it tells someone an asset is
	 * unavailable while the venue is holding it one chain over.
	 */
	const heldAnywhere = [...inventory.values()].reduce((a, b) => a + b, 0n);
	const committed = commitments.committedByNetwork(symbol);
	const halted = halts.halted(symbol);
	const haltReason = halts.reason(symbol);
	const floor = dustFloor(def.decimals);

	// Single-chain assets still get one "network" row, so a caller never has
	// to branch on whether an asset is multi-chain. The label is the asset
	// itself, which is what a customer expects to see for BTC.
	const ids =
		def.networks.length === 0
			? [{ id: symbol, label: symbol }]
			: withdrawalNetworks(symbol).map((n) => ({
					id: `${symbol}.${n.id}`,
					label: n.label,
				}));

	const networks: NetworkLiquidity[] = ids.map(({ id, label }) => {
		const held = inventory.get(id) ?? 0n;
		const promised = committed.get(id) ?? 0n;
		const available = held - promised > 0n ? held - promised : 0n;

		let open = true;
		let closedReason: string | undefined;
		let depositOnly = false;
		if (halted) {
			/*
			 * A HALT IS A SAFETY INTERLOCK AND IS NOT SOFTENED.
			 *
			 * `halted` means reconciliation found the books and custody
			 * disagreeing. Deposits are NOT invited in that state and the
			 * wording stays blunt: crediting a new deposit into an asset whose
			 * accounting is already broken makes the break worse and harder to
			 * unwind. `depositOnly` stays false here, deliberately.
			 */
			open = false;
			closedReason = `temporarily unavailable: ${haltReason}`;
		} else if (available < floor) {
			open = false;
			if (promised > 0n && held >= floor) {
				// Inventory exists but is spoken for. Not a funding problem,
				// and not something a deposit from this customer fixes.
				closedReason = "fully committed to withdrawals already in progress";
			} else if (heldAnywhere >= floor) {
				/*
				 * THE ASSET IS FINE; THIS CHAIN IS DRY. Unchanged wording,
				 * because it was always right for this case — the venue holds
				 * the asset, just not here, and `canPay` tells the caller which
				 * network to use instead.
				 */
				closedReason = "no liquidity on this network right now";
			} else if (rail.canReceive(symbol, networkOf(id))) {
				/*
				 * THE "COMING SOON" STATE, and it is an invitation only because
				 * the rail is known to work. Phrased as what the customer can
				 * do now and what happens next, with no date attached — a date
				 * would be a promise about funding nobody here controls.
				 */
				closedReason =
					"deposits are open — trading and withdrawals open once the " +
					"venue holds a float on this network";
				depositOnly = true;
			} else {
				/*
				 * Reticent on purpose. Nothing held anywhere AND no verified way
				 * to receive any, so there is nothing a customer can usefully do
				 * and nothing to invite them into.
				 */
				closedReason = "not available yet";
			}
		}

		const chain = networkOf(id);
		return {
			network: chain ?? symbol,
			native: chain === undefined,
			label,
			held,
			committed: promised,
			available,
			open,
			closedReason,
			depositOnly,
		};
	});

	let totalHeld = 0n;
	for (const v of inventory.values()) totalHeld += v;

	const maxSingle = networks.reduce(
		(m, n) => (n.open && n.available > m ? n.available : m),
		0n,
	);

	return {
		asset: symbol,
		decimals: def.decimals,
		liabilities: ledger.liabilities(symbol),
		totalHeld,
		networks,
		maxSingleWithdrawal: maxSingle,
		halted,
	};
}

/**
 * Can this exact withdrawal be paid over this exact chain?
 *
 * The question `withdrawals.request()` must ask before accepting, and the
 * question the UI must ask before offering a network. Returning a reason rather
 * than a boolean is deliberate: "insufficient liquidity" with no number tells a
 * customer nothing, and they will try again immediately.
 */
export function canPay(
	liq: AssetLiquidity,
	networkId: string,
	amount: bigint,
): { ok: true } | { ok: false; reason: string; available: bigint } {
	const net = liq.networks.find((n) => n.network === networkId);
	if (net === undefined) {
		return {
			ok: false,
			reason: `${liq.asset} is not withdrawable over ${networkId}`,
			available: 0n,
		};
	}
	if (!net.open) {
		return {
			ok: false,
			reason: `${net.label}: ${net.closedReason ?? "unavailable"}`,
			available: net.available,
		};
	}
	if (amount > net.available) {
		return {
			ok: false,
			reason:
				`${net.label} has ${net.available} available, which is less than ` +
				`the ${amount} requested. Another network may have more.`,
			available: net.available,
		};
	}
	return { ok: true };
}

/**
 * The public projection — what gets served to a browser.
 *
 * Amounts are rendered as decimal STRINGS, never JSON numbers. A JSON number
 * is a double, and a USDT balance above ~9e15 base units would be silently
 * mangled on the way out — the exact class of bug found in TradeXPro's PHP
 * helpers. Strings cost nothing and cannot be wrong.
 */
export interface PublicLiquidity {
	readonly asset: string;
	readonly decimals: number;
	readonly networks: readonly {
		network: string;
		label: string;
		available: string;
		open: boolean;
		note?: string;
		/** Present and true only when the chain can take a deposit but not pay one out. */
		depositOnly?: boolean;
	}[];
	readonly maxSingleWithdrawal: string;
	readonly updatedAt: string;
}

export function publish(
	liq: AssetLiquidity,
	format: (base: bigint, decimals: number) => string,
	now: () => number = () => Date.now(),
): PublicLiquidity {
	return {
		asset: liq.asset,
		decimals: liq.decimals,
		networks: liq.networks.map((n) => ({
			network: n.network,
			label: n.label,
			available: format(n.available, liq.decimals),
			open: n.open,
			...(n.closedReason !== undefined ? { note: n.closedReason } : {}),
			/*
			 * DEPOSITS OPEN WHILE WITHDRAWALS ARE CLOSED is a state the client
			 * cannot infer from `open` — which governs paying OUT — so it has
			 * to travel. Without it the deposit screen can only guess, and the
			 * safe guess ("closed means closed") hides the one action a
			 * customer can actually take on an unfunded asset.
			 *
			 * Emitted only when true, so the shape every existing client parses
			 * is unchanged for every asset that is simply open or simply shut.
			 */
			...(n.depositOnly ? { depositOnly: true } : {}),
		})),
		maxSingleWithdrawal: format(liq.maxSingleWithdrawal, liq.decimals),
		updatedAt: new Date(now()).toISOString(),
	};
}

/**
 * Reserves disclosure: what we owe against what we hold, per asset.
 *
 * Deliberately reports BOTH numbers rather than a ratio. A ratio of "100%"
 * invites rounding and hides a small shortfall; two exact figures a reader can
 * subtract do not. Publishing this is the venue's own claim, not an audit —
 * labelled as such, because calling self-reported figures "proof of reserves"
 * is the kind of overstatement that destroys the trust it was meant to build.
 */
export interface ReservesStatement {
	readonly asset: string;
	readonly owed: string;
	readonly held: string;
	readonly fullyBacked: boolean;
	readonly perNetwork: readonly { network: string; held: string }[];
}

export function reserves(
	ledger: Ledger,
	symbol: string,
	format: (base: bigint, decimals: number) => string,
): ReservesStatement {
	const def = ASSETS[symbol];
	if (def === undefined) throw new Error(`unknown asset ${symbol}`);
	const inv = ledger.custodyByNetwork(symbol);
	let held = 0n;
	for (const v of inv.values()) held += v;
	const owed = ledger.liabilities(symbol);

	return {
		asset: symbol,
		owed: format(owed, def.decimals),
		held: format(held, def.decimals),
		// >= not ==: a surplus is still fully backed. Only a shortfall is not.
		fullyBacked: held >= owed,
		perNetwork: custodyIds(symbol).map((id) => ({
			network: networkOf(id) ?? symbol,
			held: format(inv.get(id) ?? 0n, def.decimals),
		})),
	};
}

/** Accounts that count as a liability — exported so callers cannot disagree. */
export const LIABILITY_KINDS: readonly AccountKind[] = [
	AccountKind.USER,
	AccountKind.FEES,
	AccountKind.INFLIGHT,
];
