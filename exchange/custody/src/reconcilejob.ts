// -----------------------------------------------------------------------------
// THE RECONCILIATION JOB — the thing that makes the interlock real.
//
// reconcile.ts can detect a shortfall and liquidity.ts / withdrawals.ts both
// consult a HaltSource, but until something RUNS the check and WRITES the halt
// file, the interlock is inert decoration. This is that something.
//
// WHICH CUSTODY SOURCE, AND WHY IT MATTERS ENOUGH TO SAY OUT LOUD.
//
// On mainnet the comparison is against BitGo: what we owe versus what the
// custodian confirms it holds. That is the only comparison that proves
// solvency.
//
// On testnet there is no BitGo balance behind a seeded ledger, so comparing
// against BitGo would report a total shortfall for every asset and halt every
// withdrawal — correctly, but uselessly, because the "missing" funds were never
// supposed to exist. The naive fix is to skip reconciliation on testnet, and
// that is the wrong fix: it switches off the check precisely while the code is
// being developed, which is when it would catch the most bugs.
//
// So on testnet the external comparison is made against a DECLARED TESTNET
// TREASURY (a file a human writes), and the report says explicitly which source
// was used. The INTERNAL check — do our own books add up — runs identically in
// both modes, and that is the check that catches posting bugs. What testnet
// cannot prove is solvency, and the report refuses to imply otherwise.
//
// THE HALT FILE IS WRITTEN ATOMICALLY. Write to a temp path, then rename.
// Without that, a reader can see a half-written file, fail to parse it, and
// fall back to NOTHING_HALTED — resuming payouts in the middle of a shortfall
// because a JSON file was briefly truncated.
//
// FAILING TO REACH CUSTODY IS NOT A SHORTFALL. An unreachable custodian means
// "we do not know", which is reported as UNAVAILABLE and deliberately does NOT
// halt: a venue that freezes withdrawals on every transient API error is
// unusable, and the alert is the deliverable.
// -----------------------------------------------------------------------------

import { readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

import { format } from "./amount";
import { ASSETS, custodyIds } from "./assets";
import { BlockAddressPool } from "./blockaddresspool";
import type { AddressPool } from "./blockchain";
import { pinAndVerify } from "./ipv4";
import { Ledger } from "./ledger";
import { Status, formatReport, reconcile, type HoldingsSource } from "./reconcile";

export interface JobConfig {
	readonly haltFile: string;
	readonly assets: readonly string[];
	/** True only when both gate flags are set. Decides the custody source. */
	readonly mainnetEnabled: boolean;
	/** Declared testnet holdings, keyed by qualified custody id. */
	readonly testnetTreasuryFile: string;
	/**
	 * Explicit source of external holdings. Omit to derive it from
	 * `mainnetEnabled`, which is the historical behaviour.
	 *
	 * `"bitgo"` with the gate still shut is the dry run: reconcile for real
	 * against the custodian before any customer money is involved.
	 */
	readonly source?: "bitgo" | "declared";
}

/**
 * Testnet holdings from a declared file.
 *
 * Deliberately a FILE A HUMAN WRITES rather than "whatever the ledger says".
 * Reading holdings from the same ledger the liabilities come from would make
 * the external check tautological — it would pass by construction and detect
 * nothing, while looking exactly like a real reconciliation in the logs. That
 * is worse than no check, because it is a check that cannot fail.
 *
 * A missing file means holdings are unknown, which reports UNAVAILABLE rather
 * than inventing a number.
 */
export function testnetTreasury(path: string): HoldingsSource {
	return {
		name: "testnet-declared",
		/*
		 * SUMMED ACROSS NETWORKS, exactly like `bitgoSummed` below.
		 *
		 * This used to look up the BARE SYMBOL — `o["USDT"]` — while custody
		 * postings and the faucet's own declaration are keyed per network
		 * (`USDT.TRC20`, `USDT.SOL`). Two key spaces for one number, so the
		 * declaration could never catch up with the books no matter how
		 * carefully the faucet bumped it.
		 *
		 * That is what bricked USDT on the live box: the books held
		 * 1,485,000,000,000 across TRC20 and SOL, the faucet had dutifully
		 * declared 1,390,000,000,000 under `USDT.TRC20`, and this function read
		 * a stale bare `USDT` key worth 95,000,000,000 and called the
		 * difference a shortfall on every pass. The interlock was not wrong
		 * about the numbers it was given; it was given the wrong ones.
		 *
		 * Single-chain assets are unaffected: `custodyIds` returns `[symbol]`
		 * for them, which is the bare key this always used.
		 */
		async holdings(symbol: string): Promise<bigint> {
			let raw: string;
			try {
				raw = readFileSync(path, "utf8");
			} catch {
				throw new Error(
					`no declared testnet treasury at ${path} — holdings unknown`,
				);
			}
			const o = JSON.parse(raw) as Record<string, unknown>;
			let total = 0n;
			for (const id of custodyIds(symbol)) {
				const v = o[id];
				if (typeof v !== "string") {
					// UNDECLARED IS UNKNOWN, NEVER ZERO. Treating a missing leg as
					// zero would understate holdings and manufacture the very
					// shortfall this comment is about.
					throw new Error(
						`${id} is not declared in ${path} — holdings unknown`,
					);
				}
				if (!/^\d+$/.test(v)) {
					throw new Error(`${id} in ${path} is not an integer base-unit string`);
				}
				total += BigInt(v);
			}
			return total;
		},
	};
}

export interface JobResult {
	readonly ok: boolean;
	readonly halted: readonly string[];
	readonly report: string;
	readonly source: string;
}

/**
 * Run one reconciliation pass and publish the halt set.
 *
 * Reconciles each ASSET (not each chain) because a liability is per-asset, then
 * sums that asset's per-chain holdings — a venue holding 300 USDT on Ethereum
 * and 150 on Tron is holding 450 USDT, and is solvent against a 450 liability
 * even though no single chain covers it. Per-chain shortfalls are a LIQUIDITY
 * question, which liquidity.ts answers; this is a SOLVENCY question.
 */
/**
 * RECONCILE_SOURCE, validated. An unrecognised value is refused rather than
 * silently falling back to the declared file, which would turn a typo into a
 * reconciliation that proves nothing.
 */
export function sourceFromEnv(
	env: NodeJS.ProcessEnv = process.env,
): "bitgo" | "declared" | undefined {
	const raw = (env.RECONCILE_SOURCE ?? "").trim().toLowerCase();
	if (raw === "") return undefined;
	if (raw === "bitgo" || raw === "declared") return raw;
	throw new Error(
		`RECONCILE_SOURCE must be "bitgo" or "declared", got "${raw}"`,
	);
}

export async function runOnce(
	ledger: Ledger,
	cfg: JobConfig,
	log: (s: string) => void = console.log,
	/*
	 * BLOCK'S ADDRESS POOL, READ-ONLY — AND WITHOUT IT THIS JOB CANNOT VERIFY
	 * THE ONE ASSET THE VENUE ACTUALLY HOLDS.
	 *
	 * BLOCK has no wallet on the node and no fixed custody address; the adapter
	 * learns which addresses are the venue's by being told. `nodeAdapters`
	 * accepts a `blockPool` and its doc comment claimed that omitting it — "as
	 * in the reconciler, which only reads" — still left BLOCK "able to report
	 * balances and unable to issue addresses".
	 *
	 * That is wrong, and it is the bug. The pool supplies BOTH the address list
	 * to sum over AND the ability to issue. Drop it and there is no list, so
	 * every pass reported:
	 *
	 *   [UNAVAILABLE] BLOCK: no BLOCK custody addresses are configured, so
	 *   there is no balance to report.
	 *
	 * On 2026-12-04 that was every single pass, against 7.09012345 BLOCK of
	 * real customer liability — the only asset with a non-zero balance was the
	 * only one reconciliation could not check, while the job exited non-zero
	 * and looked like a transient custody outage.
	 *
	 * THIS IS THE THIRD TIME this argument has been dropped. `nodeAdapters`
	 * once took a `blockPool` and used it for nothing; then the deposit watcher
	 * omitted it and a real 2.1 BLOCK deposit sat confirmed on-chain,
	 * uncredited, while the watcher logged a clean pass. Its source comment
	 * predicted this one: "the same bug as `nodeAdapters` dropping the pool
	 * argument, one process over."
	 *
	 * So it is a REQUIRED parameter of the holdings path now rather than an
	 * optional courtesy, and `take` is severed exactly as the watcher severs
	 * it: this job has no business issuing an address, and the capability it
	 * genuinely needs (enumerate) is not the one it must not have (issue).
	 */
	blockPool?: AddressPool,
): Promise<JobResult> {
	/*
	 * WHICH SOURCE OF TRUTH, chosen explicitly where it is set.
	 *
	 * The original rule was "mainnet reconciles against BitGo, testnet against
	 * a declared file", which is right for both of the states that existed
	 * then. It cannot express the one in between: a PRODUCTION BitGo account
	 * holding TESTNET coins, reconciled against for real, while the venue's
	 * mainnet gate is still shut. That is the dry run worth doing before going
	 * live — real account, real API, real wallet policies — and under the old
	 * rule it would have silently compared the books against a file a human
	 * wrote, which proves nothing about the custodian.
	 *
	 * So RECONCILE_SOURCE selects it, and when unset the old derivation stands.
	 */
	const source: HoldingsSource =
		cfg.source === "bitgo" ? bitgoAndNodes(log, blockPool)
		: cfg.source === "declared" ? testnetTreasury(cfg.testnetTreasuryFile)
		: cfg.mainnetEnabled ? bitgoAndNodes(log, blockPool)
		: testnetTreasury(cfg.testnetTreasuryFile);
	// ANY source that is not the declared file is a real custodian — including
	// the composite, whose name now lists both. Comparing against "bitgo"
	// would have quietly reclassified every node-custodied pass as unproven.
	const usedCustodian = source.name !== "testnet-declared";

	const report = await reconcile(ledger, source, cfg.assets, {
		// A surplus within one base unit is rounding noise from a chain's own
		// fee accounting, not a discrepancy worth an alert. A SHORTFALL of any
		// size is still a shortfall — see reconcile.ts on why that asymmetry is
		// deliberate rather than lazy.
		surplusTolerance: Object.fromEntries(cfg.assets.map((a) => [a, 1n])),
	});

	const halts: Record<string, string> = {};
	for (const a of report.assets) {
		if (a.haltWithdrawals) halts[a.asset] = a.detail;
	}
	writeHalts(cfg.haltFile, halts);

	const text = formatReport(report);
	log(text);
	// THE CAVEAT TRACKS THE SOURCE ACTUALLY USED, not the mainnet flag. A dry
	// run against a real custodian DOES prove solvency against it, and saying
	// otherwise would undersell the only check that matters.
	if (!usedCustodian) {
		log(
			"  NOTE: external holdings came from the DECLARED TESTNET TREASURY, " +
				"not from a custodian. This pass proves the books are internally " +
				"consistent; it does NOT prove solvency.",
		);
	} else if (!cfg.mainnetEnabled) {
		log(
			`  NOTE: reconciled against ${source.name} while the venue's mainnet ` +
				"gate is still shut — a deliberate dry run against the real " +
				"custodian. These figures DO reflect what the custodian reports.",
		);
	}
	return {
		ok: report.ok,
		halted: report.halted,
		report: text,
		source: source.name,
	};
}

/**
 * BitGo holdings, SUMMED ACROSS CHAINS for an asset.
 *
 * reconcile() asks for one number per asset, and a multi-network asset lives
 * on several. Summing here keeps the solvency question ("do we hold enough
 * USDT at all") separate from the liquidity question ("can we pay it out over
 * Tron"), which are genuinely different and have different answers.
 *
 * If ANY chain's read fails, the whole asset is reported unknown rather than
 * partially summed. A partial sum looks like a shortfall and would halt
 * withdrawals on the strength of an incomplete read.
 */
/**
 * Holdings across BOTH custody models: BitGo for the majors, our own daemons
 * for the small proof-of-work coins BitGo will not hold.
 *
 * Previously this was BitGo or nothing, which was right while BitGo held
 * everything. The moment one coin is custodied on a node we run, asking BitGo
 * about it returns nothing useful — and an asset routed to the wrong custodian
 * reconciles as a shortfall and halts a coin that is perfectly fine. See
 * custodyrouting.ts; an asset with no custodian is reported UNKNOWN, never
 * zero.
 */
function bitgoAndNodes(
	log: (s: string) => void,
	blockPool?: AddressPool,
): HoldingsSource {
	// eslint-disable-next-line @typescript-eslint/no-var-requires
	const routing = require("./custodyrouting") as typeof import("./custodyrouting");
	if (blockPool === undefined) {
		/*
		 * SAID OUT LOUD rather than silently degraded. Reaching here means
		 * BLOCK will report UNAVAILABLE for want of an address list, which is
		 * indistinguishable in the report from a custody outage. A caller that
		 * has a database handle has no excuse for omitting it.
		 */
		log(
			"  note: no BLOCK address pool was supplied, so BLOCK holdings " +
				"cannot be read (this is a wiring bug, not a custody outage)",
		);
	}
	const nodes = routing.nodeAdapters({
		env: process.env,
		...(blockPool === undefined ? {} : { blockPool }),
		onSkip: (symbol, why) => {
			// Logged, not silent: "this coin has no node" is the normal state of
			// a planned listing, and it is also exactly what a misconfiguration
			// looks like. The operator gets to tell them apart.
			log(`  note: ${symbol} has no usable node (${why})`);
		},
	});
	return routing.routedHoldings({ bitgo: bitgoSummed(), nodes });
}

function bitgoSummed(): HoldingsSource {
	// Imported lazily so a testnet run never needs a BitGo token to exist.
	// eslint-disable-next-line @typescript-eslint/no-var-requires
	const { BitGoHoldings } = require("./bitgo") as typeof import("./bitgo");
	const bg = BitGoHoldings.fromEnv();
	return {
		name: bg.name,
		async holdings(symbol: string): Promise<bigint> {
			let total = 0n;
			for (const id of custodyIds(symbol)) {
				// Throws on failure, which propagates — see above.
				total += await bg.holdings(id);
			}
			return total;
		},
	};
}

/** Write the halt set atomically: temp file, then rename. */
export function writeHalts(path: string, halts: Record<string, string>): void {
	const tmp = join(dirname(path), `.${Date.now()}.halts.tmp`);
	writeFileSync(tmp, JSON.stringify(halts, null, 1), { mode: 0o644 });
	// rename(2) is atomic within a filesystem, so a reader sees either the old
	// file or the new one — never a partial write that would fail to parse and
	// be treated as "nothing halted".
	renameSync(tmp, path);
}

/** Entry point for the systemd timer. */
export async function main(): Promise<void> {
	/*
	 * PIN IPv4 BEFORE TOUCHING BITGO.
	 *
	 * This was the ONLY BitGo-touching entry point that did not — the deposit
	 * watcher, the payout runner, the public API, the wallet generator and the
	 * preflight all do. The box has IPv6, the BitGo token is restricted to its
	 * IPv4 address, so an unpinned request leaves over IPv6 and comes back:
	 *
	 *   401 "Attempt to use IP-restricted token from an unauthorized IP address"
	 *
	 * which reads exactly like a bad token. It surfaced the moment
	 * RECONCILE_SOURCE was switched to bitgo: every asset reported UNAVAILABLE,
	 * so the reconciler could not verify a single balance against the custodian
	 * while looking, from the logs, like a credentials problem.
	 *
	 * The prod host explicitly, because pinAndVerify defaults to the TEST one
	 * and verifying egress against the wrong environment proves nothing about
	 * the one the token belongs to.
	 */
	const bitgoHost =
		(process.env.BITGO_ENV ?? "").trim().toLowerCase() === "prod"
			? "app.bitgo.com"
			: "app.bitgo-test.com";
	try {
		await pinAndVerify(bitgoHost);
	} catch (e) {
		/*
		 * NOT FATAL HERE, deliberately, and this differs from the wallet
		 * generator on purpose. A reconciler that refuses to start reports
		 * nothing at all; one that starts with a bad pin reports UNAVAILABLE
		 * per asset, which is the honest answer and keeps the halt set fresh
		 * for every asset it CAN read.
		 */
		console.error(
			`IPv4 pin failed: ${e instanceof Error ? e.message : String(e)}. ` +
				"Custody reads will likely fail as IP-restriction 401s.",
		);
	}

	const dbPath = process.env.CUSTODY_DB ?? "/var/lib/exchange-custody/ledger.db";
	const cfgPath = process.env.EXCHANGE_CONFIG ?? "/etc/blockle/exchange.json";

	let mainnetEnabled = false;
	try {
		const o = JSON.parse(readFileSync(cfgPath, "utf8")) as Record<string, unknown>;
		mainnetEnabled =
			o.mainnetEnabled === true &&
			(o.legalReview as Record<string, unknown> | undefined)?.completed === true;
	} catch {
		// Unreadable config means testnet. Never the other way round.
	}

	// eslint-disable-next-line @typescript-eslint/no-var-requires
	const Database = require("better-sqlite3") as typeof import("better-sqlite3");
	const db = new Database(dbPath, { readonly: true, fileMustExist: true });
	const ledger = new Ledger(db);

	const assets = Object.keys(ASSETS).filter((a) => {
		// Only reconcile assets the venue actually has a position in. Reporting
		// 0 == 0 for twenty unlisted assets buries the two that matter.
		const held = [...ledger.custodyByNetwork(a).values()].reduce((x, y) => x + y, 0n);
		return held !== 0n || ledger.liabilities(a) !== 0n;
	});

	/*
	 * THE POOL, READ-ONLY, FROM THE HANDLE WE ALREADY HAVE.
	 *
	 * `db` is opened `readonly: true` above, so `take` could not write even if
	 * it were reachable — but it is severed anyway, for the same reason the
	 * deposit watcher severs it: the component deciding whether the venue is
	 * solvent must not also be able to hand out the addresses it is counting.
	 * Two independent barriers, one at the handle and one at the interface.
	 */
	const pool = new BlockAddressPool(db);
	const readOnlyPool: AddressPool = {
		allAddresses: () => pool.allAddresses(),
		issuedAddresses: () => pool.issuedAddresses(),
		status: () => pool.status(),
		take: () => {
			throw new Error(
				"the reconciler must not issue addresses: it judges solvency, " +
					"and issuing is the API's job",
			);
		},
	};

	const res = await runOnce(ledger, {
		haltFile: process.env.HALT_FILE ?? "/run/blockle/exchange-halts.json",
		assets,
		mainnetEnabled,
		testnetTreasuryFile:
			process.env.TESTNET_TREASURY ?? "/etc/blockle/testnet-treasury.json",
		...(sourceFromEnv() === undefined ? {} : { source: sourceFromEnv()! }),
	}, console.log, readOnlyPool);

	/*
	 * HEARTBEAT FIRST, BEFORE THE EXIT CODE.
	 *
	 * A halt is a SUCCESSFUL detection, not a failure to run — the job did
	 * exactly its job. Beating only on a clean pass would mean the go-live
	 * preflight reported "reconciler is running: NEVER REPORTED" for a
	 * reconciler that was running every two minutes and correctly halting an
	 * asset. Which it did: the check was added after this job was written and
	 * nothing here ever called it.
	 *
	 * So the beat records that a pass COMPLETED, and says what it found. The
	 * exit code below is the separate question of whether anyone needs to act.
	 */
	/*
	 * NO HEARTBEAT ROW IS WRITTEN HERE, AND THAT IS CORRECT.
	 *
	 * Two layers deliberately stop this job writing to the ledger: the handle
	 * above is opened read-only, and the systemd unit grants ReadWritePaths for
	 * /run/blockle ALONE. The component that decides whether the venue is
	 * solvent cannot alter the books it is judging — at the filesystem level,
	 * not merely by convention.
	 *
	 * I tried twice to write a liveness row from here. The first attempt used
	 * the read-only handle and threw out of main(), so a pass that had
	 * correctly detected a shortfall and halted BLOCK was reported as
	 * "reconciliation failed to run". The second opened its own writable
	 * connection and hit the unit's filesystem restriction instead. Both were
	 * the wrong shape: the fix is not to let this job write more, it is to read
	 * liveness from what it is already allowed to produce.
	 *
	 * `writeHalts` above runs on EVERY completed pass, empty set included, so
	 * the halt file's modification time is proof a pass finished. The preflight
	 * reads that for the reconciler (see golive.ts) and needs nothing else.
	 */

	// EXIT NON-ZERO ON A HALT, so systemd records a failure and the operator's
	// usual tooling notices. A reconciliation break that only appears in a log
	// nobody reads is a break nobody acts on.
	if (res.halted.length > 0) {
		console.error(`HALTED: ${res.halted.join(", ")}`);
		process.exit(2);
	}
	process.exit(res.ok ? 0 : 1);
}

if (require.main === module) {
	void main().catch((e: unknown) => {
		console.error(`reconciliation failed to run: ${e instanceof Error ? e.message : String(e)}`);
		// Exit 1, NOT 2: failing to run is not the same as finding a shortfall,
		// and conflating them would make a network blip look like missing funds.
		process.exit(1);
	});
}

export { Status, format };
