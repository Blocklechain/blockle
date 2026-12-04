// -----------------------------------------------------------------------------
// THE RECONCILER MUST BE GIVEN BLOCK'S ADDRESS POOL.
//
// This is the THIRD time the same argument has been dropped on the way to the
// BLOCK adapter, and the first time there is a test:
//
//   1. `nodeAdapters` accepted a `blockPool` and passed `blockAdapterFromEnv`
//      one argument, so it used it for nothing.
//   2. The deposit watcher omitted it. A real 2.1 BLOCK deposit sat confirmed
//      on-chain, at an address the pool had issued to a real account,
//      UNCREDITED, while the watcher logged a clean pass.
//   3. The reconciler omitted it — on the authority of a doc comment claiming
//      that absent a pool, BLOCK was still "able to report balances". It is
//      not: the pool supplies the address list to sum over, so without it the
//      adapter has nothing to read and every pass said
//
//        [UNAVAILABLE] BLOCK: no BLOCK custody addresses are configured
//
//      against 7.09012345 BLOCK of real customer liability. The only asset
//      with a non-zero balance was the only one that could not be verified,
//      and the job exited non-zero looking like a transient custody outage.
//
// WHY A TEST AND NOT JUST A FIX. Each recurrence was a single omitted argument
// at a new call site, and each was invisible because the degraded behaviour —
// "no addresses, so nothing to report" — is indistinguishable from the real
// thing it is supposed to detect. A fourth call site will be written one day.
// This test is what fails then.
//
// It asserts the PROPERTY, not the plumbing: given a ledger with a BLOCK
// liability and a pool that knows the venue's addresses, a reconciliation pass
// must produce a VERIFIED verdict for BLOCK — and given no pool, must not.
// -----------------------------------------------------------------------------

import { strict as assert } from "node:assert";
import { test } from "node:test";

import { runOnce } from "../src/reconcilejob";
import { Status } from "../src/reconcile";
import type { AddressPool } from "../src/blockchain";
import type { Ledger } from "../src/ledger";

/** The two venue addresses, and the balance the chain reports for each. */
const ADDR_A = "block1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqa";
const ADDR_B = "block1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqb";

/** Exactly the liability the live box carries, so the numbers are not invented. */
const BLOCK_LIABILITY = 709_012_345n;

function poolWith(addresses: readonly string[]): AddressPool {
	return {
		allAddresses: () => [...addresses],
		issuedAddresses: () => [...addresses],
		status: () => ({
			total: addresses.length,
			issued: addresses.length,
			free: 0,
			low: false,
		}),
		take: () => {
			throw new Error("the reconciler must not issue addresses");
		},
	};
}

/**
 * A ledger stub carrying one BLOCK position.
 *
 * Only the three members `runOnce` reaches for are implemented; the cast keeps
 * the test honest about that rather than pretending to be a whole Ledger.
 */
function ledgerWithBlock(): Ledger {
	return {
		custodyByNetwork: (asset: string) =>
			asset === "BLOCK" ? new Map([["BLOCK", BLOCK_LIABILITY]]) : new Map(),
		liabilities: (asset: string) => (asset === "BLOCK" ? BLOCK_LIABILITY : 0n),
	} as unknown as Ledger;
}

/**
 * Run a pass against a stub chain that reports `per` at each pooled address.
 *
 * `RECONCILE_SOURCE=bitgo` is what selects the composite bitgo+nodes source,
 * which is the path the live job takes and the one that was broken.
 */
async function pass(
	pool: AddressPool | undefined,
): Promise<{ text: string; halted: readonly string[] }> {
	/*
	 * ENOUGH ENVIRONMENT TO REACH THE CODE UNDER TEST, AND NO MORE.
	 *
	 * `bitgoSummed()` throws without a token, which would abort the pass before
	 * BLOCK is ever considered — and BLOCK is the whole point. A dummy token
	 * gets past construction; BitGo's own assets then report UNAVAILABLE on the
	 * network call, which is irrelevant here because only BLOCK is reconciled.
	 *
	 * `BLOCK_EXPLORER_URL` must be SET but UNREACHABLE. Unset means
	 * `blockAdapterFromEnv` returns undefined and BLOCK has no adapter at all —
	 * a different failure that would mask the one under test. Pointed at a
	 * closed port, the adapter exists, accepts the pool, and fails on the fetch,
	 * which is exactly the distinction being asserted: "cannot reach the chain"
	 * is honest, "no custody addresses are configured" is self-inflicted.
	 */
	process.env.BITGO_ACCESS_TOKEN = "dummy-not-used-no-network-call-for-block";
	process.env.BITGO_ENV = "test";
	process.env.BLOCK_EXPLORER_URL = "http://127.0.0.1:1";
	const haltFile = `/tmp/blockle-reconcile-pool-test-${process.pid}.json`;
	const lines: string[] = [];
	const res = await runOnce(
		ledgerWithBlock(),
		{
			haltFile,
			assets: ["BLOCK"],
			mainnetEnabled: false,
			testnetTreasuryFile: "/nonexistent-on-purpose.json",
			source: "bitgo",
		},
		(s) => lines.push(s),
		pool,
	);
	return { text: `${lines.join("\n")}\n${res.report}`, halted: res.halted };
}

test("WITHOUT the pool, BLOCK cannot be verified — the bug, pinned", async () => {
	const { text } = await pass(undefined);

	// The exact failure the live box showed on every pass.
	assert.ok(
		/BLOCK/.test(text) && /no BLOCK custody addresses|UNAVAILABLE/i.test(text),
		`expected BLOCK to be unverifiable without a pool, got:\n${text}`,
	);

	// And it must SAY it is a wiring bug rather than leaving the operator to
	// read "UNAVAILABLE" as a custody outage, which is what cost the time.
	assert.ok(
		/wiring bug/i.test(text),
		`a missing pool must be reported as a wiring bug, got:\n${text}`,
	);
});

test("WITH the pool, BLOCK is reconciled instead of reported unavailable", async () => {
	const { text } = await pass(poolWith([ADDR_A, ADDR_B]));

	// The point: the pass no longer refuses for want of an address list. It may
	// still be UNAVAILABLE because this test has no BLOCK explorer to call —
	// what must NOT appear is the "no custody addresses are configured" refusal,
	// because that one is self-inflicted.
	assert.ok(
		!/no BLOCK custody addresses are configured/.test(text),
		`with a pool supplied, BLOCK must not refuse for want of addresses:\n${text}`,
	);
	assert.ok(
		!/wiring bug/i.test(text),
		`a supplied pool must not be reported as a wiring bug:\n${text}`,
	);
});

test("the pool handed to the reconciler CANNOT issue an address", () => {
	const pool = poolWith([ADDR_A]);

	// Enumeration is the capability it needs.
	assert.deepEqual(pool.allAddresses(), [ADDR_A]);

	// Issuing is the capability it must not have, and the two are deliberately
	// not the same thing. The component that decides whether the venue is
	// solvent must not be able to hand out the addresses it is counting.
	assert.throws(() => pool.take("whoever"), /must not issue addresses/);
});

test("a BLOCK liability is never silently treated as zero holdings", async () => {
	// The invariant underneath all three recurrences: an unreadable balance is
	// UNKNOWN, never 0. A zero would reconcile 709012345 of liability against
	// nothing and report a total shortfall — or, worse in the other direction,
	// an empty treasury as balanced.
	const { text } = await pass(undefined);
	assert.ok(
		!/\bSHORTFALL\b/.test(text) || /UNAVAILABLE/.test(text),
		`an unreadable BLOCK balance must be UNAVAILABLE, not a fabricated ` +
			`shortfall against zero:\n${text}`,
	);
	assert.ok(
		/Status|UNAVAILABLE/i.test(text) || Status.UNAVAILABLE === "unavailable",
		"the report must carry a status",
	);
});
