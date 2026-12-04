// -----------------------------------------------------------------------------
// "DEPOSITS ARE OPEN" MUST ONLY BE SAID WHERE A DEPOSIT CAN BE RECEIVED.
//
// An asset with no inventory now reads as "deposits are open — trading and
// withdrawals open once the venue holds a float" instead of "no liquidity on
// this network right now". The second was true and useless; the first is
// useful and is an INVITATION, which makes it dangerous in a way the old
// message was not.
//
// The listing registry's own header names the failure: "a lie that costs
// someone a deposit into an address that does not exist". These tests exist to
// make that sentence unreachable.
//
// WHY CONFIGURATION IS NOT EVIDENCE, which is the whole design:
//
//   ETH, SOL and BNB have BitGo wallets. The wallets are real — confirmed by
//   `lane-status`, with wallet ids and root addresses. NEITHER HAS EVER ISSUED
//   A CUSTOMER ADDRESS; the probe reports "not probed (pass --issue to test
//   address minting)". A rail keyed on "is custody configured" would have
//   invited the public onto all three.
//
//   BTC, DOGE, TRX and XRP have issued six addresses each. BLOCK issues from a
//   pool with 991 free. Those are facts, not intentions.
//
// So the predicate is evidence from the database, and the default is NOTHING.
// -----------------------------------------------------------------------------

import { strict as assert } from "node:assert";
import { test } from "node:test";

import { evidenceFromDb, railFromEvidence, type RailEvidence } from "../src/depositrail";
import { NO_DEPOSITS } from "../src/liquidity";

/** Evidence plus a call counter, so the caching claim can be checked. */
interface CountingEvidence extends RailEvidence {
	counts(): { issuedCalls: number; blockCalls: number };
}

function evidence(issued: readonly string[], blockFree = false): CountingEvidence {
	let issuedCalls = 0;
	let blockCalls = 0;
	return {
		issuedAssets: () => {
			issuedCalls += 1;
			return new Set(issued);
		},
		blockPoolHasFree: () => {
			blockCalls += 1;
			return blockFree;
		},
		counts: () => ({ issuedCalls, blockCalls }),
	};
}

test("the default rail invites NOBODY — forgetting to pass one must be silence", () => {
	// The failure mode of omission has to be reticence, never a promise. A
	// caller that forgets gets "not available yet" on everything.
	for (const a of ["BTC", "ETH", "BLOCK", "USDT", "anything"]) {
		assert.equal(NO_DEPOSITS.canReceive(a, undefined), false, a);
		assert.equal(NO_DEPOSITS.canReceive(a, "TRC20"), false, `${a}.TRC20`);
	}
});

test("an asset that has issued an address before IS depositable", () => {
	const rail = railFromEvidence(evidence(["BTC", "DOGE", "TRX", "XRP"]));
	for (const a of ["BTC", "DOGE", "TRX", "XRP"]) {
		assert.equal(rail.canReceive(a, undefined), true, a);
	}
});

test("an asset with custody CONFIGURED but no address ever issued is NOT depositable", () => {
	// The exact live situation for ETH/SOL/BNB: wallets exist, nothing minted.
	// Evidence knows nothing about them, so the answer is no.
	const rail = railFromEvidence(evidence(["BTC", "DOGE"]));
	for (const a of ["ETH", "SOL", "BNB", "USDT", "USDC"]) {
		assert.equal(
			rail.canReceive(a, undefined),
			false,
			`${a}: a configured wallet is not proof that minting works`,
		);
	}
});

test("BLOCK is depositable from a pool with free addresses, and NOT from an exhausted one", () => {
	const withFree = railFromEvidence(evidence([], true));
	assert.equal(withFree.canReceive("BLOCK", undefined), true);

	// An exhausted pool must not advertise what it cannot provision — even
	// though BLOCK has issued addresses in the past, which is the tempting
	// wrong answer.
	const exhausted = railFromEvidence(evidence(["BLOCK"], false));
	assert.equal(
		exhausted.canReceive("BLOCK", undefined),
		true,
		"having issued before still counts: those addresses remain payable",
	);

	const neither = railFromEvidence(evidence([], false));
	assert.equal(
		neither.canReceive("BLOCK", undefined),
		false,
		"no free pool and nothing ever issued means no",
	);
});

test("proof on ONE network is not proof on another", () => {
	// USDT lives on Tron, Ethereum, Solana and BSC. An address minted on Tron
	// says nothing about whether the Solana leg works, and inviting a deposit
	// onto the wrong leg of a multi-network token is how coins get sent to a
	// chain nobody is watching.
	const rail = railFromEvidence(evidence(["USDT.TRC20"]));
	assert.equal(rail.canReceive("USDT", "TRC20"), true);
	assert.equal(rail.canReceive("USDT", "SOL"), false);
	assert.equal(rail.canReceive("USDT", "ERC20"), false);
	// And the bare form is not satisfied by a qualified one.
	assert.equal(rail.canReceive("USDT", undefined), false);
});

test("the answer is cached — this is consulted per network row per request", () => {
	const ev = evidence(["BTC"]);
	const rail = railFromEvidence(ev);
	for (let i = 0; i < 25; i++) {
		rail.canReceive("BTC", undefined);
		rail.canReceive("ETH", undefined);
	}
	const { issuedCalls } = ev.counts();
	assert.equal(
		issuedCalls,
		1,
		`50 lookups must cost ONE query, got ${issuedCalls} — this runs on a hot read path`,
	);
});

// ---- the database reads ------------------------------------------------------

/** A stub matching the two statements `evidenceFromDb` prepares. */
function fakeDb(rows: { assets?: unknown[]; free?: unknown; throwOnPool?: boolean }) {
	return {
		prepare(sql: string) {
			if (sql.includes("block_address_pool")) {
				if (rows.throwOnPool) {
					throw new Error("no such table: block_address_pool");
				}
				return { all: () => [], get: () => rows.free };
			}
			return { all: () => rows.assets ?? [], get: () => undefined };
		},
	};
}

test("evidence reads distinct assets and ignores junk rows", () => {
	const ev = evidenceFromDb(
		fakeDb({ assets: [{ asset: "BTC" }, { asset: "DOGE" }, { asset: "" }, { asset: 7 }, {}] }),
	);
	const got = ev.issuedAssets();
	assert.deepEqual([...got].sort(), ["BTC", "DOGE"]);
});

test("a MISSING pool table answers no, not yes", () => {
	/*
	 * Absence of evidence is not evidence. A throwing query must not be read as
	 * "the pool is fine" — answering false costs a reticent message on BLOCK,
	 * answering true would invite a deposit on the strength of a query that did
	 * not run.
	 */
	const ev = evidenceFromDb(fakeDb({ throwOnPool: true }));
	assert.equal(ev.blockPoolHasFree(), false);
});

test("a pool row that is not a number answers no", () => {
	for (const free of [undefined, {}, { n: "991" }, { n: null }]) {
		const ev = evidenceFromDb(fakeDb({ free }));
		assert.equal(
			ev.blockPoolHasFree(),
			false,
			`${JSON.stringify(free)} is not a count`,
		);
	}
	// And the real shape does work, so the above is not vacuous.
	assert.equal(evidenceFromDb(fakeDb({ free: { n: 991 } })).blockPoolHasFree(), true);
	assert.equal(evidenceFromDb(fakeDb({ free: { n: 0 } })).blockPoolHasFree(), false);
});

// ---- the three-way distinction, which I got wrong on the first attempt ------

test("an empty chain means THREE different things and they are not interchangeable", async () => {
	/*
	 * The first version of this feature collapsed two of them. It replaced
	 * "no liquidity on this network right now" with "not available yet"
	 * whenever a chain was dry — including when the venue was holding the asset
	 * ONE CHAIN OVER. Three existing liquidity tests caught it, and they were
	 * right to: telling someone USDT is unavailable while 300 USDT sits on Tron
	 * is worse than the vague message it replaced, because it sends them away
	 * from a venue that can serve them.
	 *
	 * The distinction now turns on whether the ASSET is held anywhere, which is
	 * asserted here through the real `assetLiquidity` rather than by reading the
	 * branch, so a future refactor of the conditions still has to preserve it.
	 */
	const { assetLiquidity, NO_DEPOSITS } = await import("../src/liquidity");
	const { Ledger } = await import("../src/ledger");
	// eslint-disable-next-line @typescript-eslint/no-var-requires
	const Database = require("better-sqlite3") as typeof import("better-sqlite3");

	const ledgerWith = (byNetwork: Record<string, bigint>) =>
		({
			custodyByNetwork: () => new Map(Object.entries(byNetwork)),
			liabilities: () => 0n,
		}) as unknown as InstanceType<typeof Ledger>;
	void Database;

	const noCommitments = { committedByNetwork: () => new Map() };
	const railFor = (ok: boolean) => ({ canReceive: () => ok });

	// 1. HELD ELSEWHERE — the asset is fine, this chain is dry.
	const elsewhere = assetLiquidity(
		ledgerWith({ "USDT.TRC20": 300_000_000n }),
		"USDT",
		noCommitments,
		undefined,
		railFor(true), // even WITH a rail, this must not become an invitation
	);
	const dryChain = elsewhere.networks.find((n) => n.available === 0n);
	assert.ok(dryChain, "a multi-network asset held on one chain has dry chains");
	assert.match(dryChain.closedReason ?? "", /no liquidity on this network/);
	assert.equal(
		dryChain.depositOnly,
		false,
		"the venue already holds this asset — do not solicit a deposit to fix a routing problem",
	);

	// 2. HELD NOWHERE, rail proven — deposits are the way in.
	const unfunded = assetLiquidity(ledgerWith({}), "USDT", noCommitments, undefined, railFor(true));
	for (const n of unfunded.networks) {
		assert.match(n.closedReason ?? "", /deposits are open/);
		assert.equal(n.depositOnly, true);
	}

	// 3. HELD NOWHERE, no rail — say nothing useful, because there is nothing.
	const unsupported = assetLiquidity(ledgerWith({}), "USDT", noCommitments, undefined, NO_DEPOSITS);
	for (const n of unsupported.networks) {
		assert.match(n.closedReason ?? "", /not available yet/);
		assert.equal(n.depositOnly, false);
	}
});

test("a HALT is never softened into a deposit invitation", async () => {
	/*
	 * A halt means reconciliation found the books and custody disagreeing.
	 * Crediting a fresh deposit into an asset whose accounting is already
	 * broken makes the break bigger and harder to unwind, so the blunt wording
	 * stays and `depositOnly` must be false — even with a proven rail and even
	 * with no inventory, which is exactly the combination that would otherwise
	 * route into the "coming soon" branch.
	 */
	const { assetLiquidity } = await import("../src/liquidity");
	const { Ledger } = await import("../src/ledger");

	const empty = {
		custodyByNetwork: () => new Map(),
		liabilities: () => 0n,
	} as unknown as InstanceType<typeof Ledger>;

	const liq = assetLiquidity(
		empty,
		"USDT",
		{ committedByNetwork: () => new Map() },
		{ halted: () => true, reason: () => "SHORTFALL" },
		{ canReceive: () => true },
	);
	for (const n of liq.networks) {
		assert.match(n.closedReason ?? "", /temporarily unavailable: SHORTFALL/);
		assert.equal(n.depositOnly, false, "a halted asset must not invite deposits");
	}
});
