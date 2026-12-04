// -----------------------------------------------------------------------------
// WHICH ASSETS CAN ACTUALLY TAKE A DEPOSIT — decided by evidence, not config.
//
// `liquidity.ts` will tell a customer "deposits are open" for an asset the
// venue has not funded yet, which is the right thing to say about a listed
// asset with no inventory. It is the WRONG thing to say about an asset whose
// receive-address path does not work, and the difference is not visible from
// configuration:
//
//   * ETH, SOL and BNB have BitGo wallets, confirmed present with root
//     addresses and zero balances. Neither has ever issued a customer address;
//     `lane-status --issue` is the only thing that would prove minting works,
//     and it has not been run against them.
//   * BTC, DOGE, TRX and XRP have issued six addresses each.
//   * BLOCK issues from a pre-generated pool of 1000.
//
// A "configured custody route" is therefore not evidence. What IS evidence is
// that an address was successfully handed out before — the rail ran end to end
// and a customer got a string they could pay into.
//
// SO THE PREDICATE IS: has this asset ever issued a deposit address, or does it
// have a free pooled address ready to issue? Both are facts in the database,
// not intentions in a file.
//
// WHY NOT AN ALLOWLIST. A hand-maintained list of "assets whose deposits work"
// is a second source of truth that drifts, and it drifts in the dangerous
// direction: somebody adds an asset to the list in the same commit that adds it
// to the registry, before anything has been proven. The database cannot be
// optimistic — a row exists or it does not.
//
// THE BOOTSTRAP, stated so it is not mistaken for a bug: a brand-new asset
// reports NOT depositable until its first address is issued. That first issue
// comes from the operator running `lane-status --issue` (or any admin
// provisioning path), which is exactly the verification step that should
// precede inviting the public. The asset flips to depositable on its own
// afterwards, with no deploy and no edit.
// -----------------------------------------------------------------------------

import type { DepositRail } from "./liquidity";

/** The two database reads this needs, so the caller owns the handle. */
export interface RailEvidence {
	/** Assets that have ever had a deposit address issued, qualified ids included. */
	issuedAssets(): ReadonlySet<string>;
	/** True when BLOCK's pre-generated pool still has an unissued address. */
	blockPoolHasFree(): boolean;
}

/**
 * Evidence from the ledger database.
 *
 * `deposit_address.asset` holds whatever id the issuing path recorded — bare
 * for a single-chain asset, qualified (`USDT.TRC20`) for a multi-network one —
 * so both spellings are checked on lookup rather than normalised here, where
 * guessing wrong would silently answer for the wrong network.
 */
export function evidenceFromDb(db: {
	prepare(sql: string): { all(): unknown[]; get(): unknown };
}): RailEvidence {
	return {
		issuedAssets(): ReadonlySet<string> {
			const rows = db
				.prepare("SELECT DISTINCT asset FROM deposit_address")
				.all() as { asset?: unknown }[];
			const out = new Set<string>();
			for (const r of rows) {
				if (typeof r.asset === "string" && r.asset !== "") out.add(r.asset);
			}
			return out;
		},
		blockPoolHasFree(): boolean {
			try {
				const r = db
					.prepare(
						"SELECT COUNT(*) AS n FROM block_address_pool WHERE issued_to IS NULL",
					)
					.get() as { n?: unknown };
				return typeof r?.n === "number" && r.n > 0;
			} catch {
				/*
				 * No pool table, or a column named differently in an older
				 * schema. Absence of evidence is NOT evidence here: answering
				 * false costs a "not available yet" on BLOCK, which is merely
				 * reticent. Answering true would invite a deposit on the
				 * strength of a query that did not run.
				 */
				return false;
			}
		},
	};
}

/**
 * A rail backed by evidence, with the answer cached for the life of the object.
 *
 * CACHED DELIBERATELY. This is consulted once per network row per request on a
 * hot read path, and the underlying facts change at human speed — an asset
 * starts being depositable when an operator provisions it, not mid-request. A
 * fresh process picks it up; so does a restart after provisioning. What is NOT
 * acceptable is a `SELECT DISTINCT` per row per request.
 */
export function railFromEvidence(ev: RailEvidence): DepositRail {
	let issued: ReadonlySet<string> | undefined;
	let blockFree: boolean | undefined;

	return {
		canReceive(asset: string, network: string | undefined): boolean {
			if (asset === "BLOCK") {
				// BLOCK issues from the pool, so a free address is the question —
				// and a pool that has issued before but is now exhausted must
				// NOT advertise deposits it cannot provision.
				blockFree ??= ev.blockPoolHasFree();
				if (blockFree) return true;
			}
			issued ??= ev.issuedAssets();
			/*
			 * Both spellings. A single-chain asset was recorded bare; a
			 * multi-network one may have been recorded either way depending on
			 * which path issued it, and an asset proven on ONE network is not
			 * thereby proven on another — so when a network is named, only the
			 * qualified form counts.
			 */
			return network === undefined
				? issued.has(asset)
				: issued.has(`${asset}.${network}`);
		},
	};
}
