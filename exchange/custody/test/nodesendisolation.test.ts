// -----------------------------------------------------------------------------
// THE PROCESS THAT FACES THE INTERNET MUST NOT HOLD A SEND-CAPABLE HOT-WALLET
// ADAPTER — and the preflight must say so out loud while the credential behind
// it can still export keys.
//
// THE MEASURED POSITION THAT PRODUCED THESE TESTS (2026-11-26, on the box):
//
//   /etc/blockle/exchange-coins.env   mode 0640 root:www-data
//   loaded as an EnvironmentFile by   exchange-public-api.service
//                                     exchange-deposit-watcher.service
//                                     exchange-reconcile.service
//                                     exchange-payout-runner.service
//   every one of those                User=www-data
//   contents include                  CHAIN_{RTM,PEP,DINGO,PERBUG}_{URL,USER,PASS}
//                                     CHAIN_PEP_SEND=1, CHAIN_DINGO_SEND=1,
//                                     CHAIN_RTM_SEND=1, CHAIN_PERBUG_SEND=1
//   none of those daemons has         an rpcwhitelist line
//   no CHAIN_*_PASSPHRASE exists      and `getwalletinfo` on the perbug
//                                     exchange wallet reports no
//                                     `unlocked_until`, i.e. unencrypted
//
// So `allowSend` was derived from a flag in a file the internet-facing uid can
// read, and the HTTP process built a send-capable adapter for four live hot
// wallets it has never had any reason to send from.
//
// TWO DIFFERENT CLAIMS ARE TESTED HERE, AND CONFLATING THEM WOULD BE THE WHOLE
// MISTAKE:
//
//   (a) FIXED IN CODE. Sending now needs the environment to permit it AND the
//       calling process to ask. The read-only jobs do not ask, so no object in
//       them can send, whatever the env file says.
//
//   (b) NOT FIXED IN CODE, AND NOT FIXABLE IN CODE. The CREDENTIAL is still in
//       that process's environment, and `dumpwallet`/`sendtoaddress` do not go
//       through this service at all. That is a deployment change. What code can
//       do is refuse to call the venue ready while it is outstanding, which is
//       `custody:node-key-export`, tested below — including that an UNKNOWN
//       answer fails rather than passing quietly.
// -----------------------------------------------------------------------------

import { test } from "node:test";
import assert from "node:assert/strict";

import Database from "better-sqlite3";

import { BitcoinRpcAdapter, JsonRpc, adapterFromEnv } from "../src/chains";
import { nodeAdapters } from "../src/custodyrouting";
import { Ledger } from "../src/ledger";
import { preflight, type PreflightDeps } from "../src/golive";

/** The live shape of the env file, including the send flags it really has. */
const SHARED_ENV = {
	CHAIN_PEP_URL: "http://127.0.0.1:9001",
	CHAIN_PEP_USER: "exchange",
	CHAIN_PEP_PASS: "not-a-real-password",
	CHAIN_PEP_SEND: "1",
} as const;

/** A fetch double: every RPC call answers with `reply`, and calls are recorded. */
function rpcStub(reply: unknown, status = 200, rawBody?: string) {
	const calls: string[] = [];
	const fetchImpl = (async (_url: string, init?: { body?: string }) => {
		const body = JSON.parse(String(init?.body ?? "{}")) as { method: string };
		calls.push(body.method);
		return {
			ok: status >= 200 && status < 300,
			status,
			async text() {
				return rawBody ?? JSON.stringify(reply);
			},
		} as unknown as Response;
	}) as unknown as typeof fetch;
	return { calls, fetchImpl };
}

test("THE ENV FLAG ALONE NO LONGER GRANTS SEND — the caller must ask", async () => {
	const { fetchImpl } = rpcStub({ result: "0xtx" });
	const readOnly = adapterFromEnv({
		symbol: "PEP",
		route: "bitcoin-rpc",
		decimals: 8,
		env: SHARED_ENV,
		fetchImpl,
	})!;

	assert.equal(
		(await readOnly.probe()).canSend,
		false,
		"CHAIN_PEP_SEND=1 is in the environment and this adapter still must not send",
	);
	await assert.rejects(
		readOnly.send({ to: "PEPaddr", amount: 1n, idempotencyKey: "k" }),
		/read-only/,
		"the refusal must happen before any network call, not at the daemon",
	);
});

test("the payout runner, which asks, still gets what it needs", async () => {
	const { fetchImpl } = rpcStub({ result: "0xtx" });
	const payer = adapterFromEnv({
		symbol: "PEP",
		route: "bitcoin-rpc",
		decimals: 8,
		env: SHARED_ENV,
		fetchImpl,
		canSend: true,
	})!;
	assert.equal((await payer.probe()).canSend, true);
});

test("ASKING IS NOT ENOUGH EITHER: without the env flag, sending stays refused", async () => {
	const { fetchImpl } = rpcStub({ result: "0xtx" });
	const noFlag = adapterFromEnv({
		symbol: "PEP",
		route: "bitcoin-rpc",
		decimals: 8,
		env: { ...SHARED_ENV, CHAIN_PEP_SEND: "0" },
		fetchImpl,
		canSend: true,
	})!;
	assert.equal((await noFlag.probe()).canSend, false);
});

test("nodeAdapters is READ-ONLY BY DEFAULT, so every job but one is safe by omission", async () => {
	/*
	 * The default matters more than the option. publicapi, depositwatchercli
	 * and reconcilejob each call `nodeAdapters({ env: process.env, … })` and
	 * pass no capability — the same shape as before this change — so the fix
	 * applies to them without any of them having been edited. Only
	 * payoutrunnercli passes canSend: true.
	 */
	const coins = [{ symbol: "PEP", custody: "bitcoin-rpc", decimals: 8 }] as never;
	const def = nodeAdapters({ env: SHARED_ENV as never, coins });
	assert.equal(def.size, 1);
	/*
	 * Asserted on the OBJECT's capability, not on `probe()`. probe() reports
	 * canSend only after a live `getwalletinfo` succeeds, so against no daemon
	 * it answers false for both — which would make this test pass for the wrong
	 * reason and keep passing if the fix were reverted.
	 */
	const readOnly = def.get("PEP") as BitcoinRpcAdapter;
	assert.equal(readOnly.canSend, false);
	await assert.rejects(
		readOnly.send({ to: "PEPaddr", amount: 1n, idempotencyKey: "k" }),
		/read-only/,
	);

	const payer = nodeAdapters({ env: SHARED_ENV as never, coins, canSend: true });
	assert.equal((payer.get("PEP") as BitcoinRpcAdapter).canSend, true);
});

/* --------------------------------------------- what the CREDENTIAL can do */

function adapter(reply: unknown, status = 200, rawBody?: string): BitcoinRpcAdapter {
	const { fetchImpl } = rpcStub(reply, status, rawBody);
	return new BitcoinRpcAdapter(
		"PEP",
		new JsonRpc({ url: "http://127.0.0.1:9001", user: "u", password: "p", fetchImpl }),
		8,
	);
}

test("A CREDENTIAL THAT CAN RUN dumpprivkey IS REPORTED AS 'permitted'", async () => {
	/*
	 * -5 is RPC_INVALID_ADDRESS_OR_KEY: the method RAN and rejected the
	 * argument, which is the dangerous verdict — a real address would have been
	 * answered with its private key. This is what the four live daemons return
	 * today, because none of them has an rpcwhitelist.
	 */
	const a = adapter({ error: { code: -5, message: "Invalid address" } });
	assert.equal(await a.keyExportCapability(), "permitted");
});

test("an rpcwhitelist or -disablewallet is reported as 'refused'", async () => {
	assert.equal(
		await adapter({ error: { code: -32601, message: "Method not found" } }).keyExportCapability(),
		"refused",
	);
	// bitcoind's HTTP layer answers a whitelist violation with 403 and an empty
	// body — no JSON-RPC error object at all, which is why the message has to
	// be read as well as the code.
	assert.equal(await adapter({}, 403, "").keyExportCapability(), "refused");
});

test("an encrypted wallet is its own verdict, not a pass", async () => {
	// -13 is RPC_WALLET_UNLOCK_NEEDED. The method is permitted; the credential
	// alone is not sufficient. Distinguished because encrypting the wallets is
	// the half of the remedy an operator can do in one command.
	const a = adapter({ error: { code: -13, message: "Error: Please enter the wallet passphrase" } });
	assert.equal(await a.keyExportCapability(), "encrypted");
});

test("AN UNREACHABLE DAEMON IS 'unknown', NEVER 'refused'", async () => {
	const fetchImpl = (async () => {
		throw new Error("ECONNREFUSED");
	}) as unknown as typeof fetch;
	const a = new BitcoinRpcAdapter(
		"PEP",
		new JsonRpc({ url: "http://127.0.0.1:9001", fetchImpl }),
		8,
	);
	assert.equal(
		await a.keyExportCapability(),
		"unknown",
		"guessing in the safe-sounding direction is how a check becomes decoration",
	);
});

/* ------------------------------- the PERBUG false pass, 2026-12-03 -------- */

/**
 * A fetch double that answers PER METHOD, which the single-reply stub above
 * cannot do — and not being able to express "this method is absent but that one
 * works" is why the gap below went unnoticed for a week.
 */
function byMethod(replies: Record<string, unknown>, fallback?: unknown) {
	const seen: string[] = [];
	const fetchImpl = (async (_url: string, init: { body: string }) => {
		const { method, id } = JSON.parse(init.body) as { method: string; id: string };
		seen.push(method);
		const hit = method in replies ? replies[method] : fallback;
		if (hit === undefined) {
			return {
				ok: true,
				status: 200,
				text: async () =>
					JSON.stringify({ result: null, error: { code: -32601, message: "Method not found" }, id }),
			};
		}
		return { ok: true, status: 200, text: async () => JSON.stringify({ ...(hit as object), id }) };
	}) as unknown as typeof fetch;
	return { fetchImpl, seen: () => seen };
}

function adapterByMethod(replies: Record<string, unknown>) {
	const { fetchImpl, seen } = byMethod(replies);
	return {
		adapter: new BitcoinRpcAdapter(
			"PERBUG",
			new JsonRpc({ url: "http://127.0.0.1:9342/wallet/pool", user: "u", password: "p", fetchImpl }),
			8,
		),
		seen,
	};
}

test("A DESCRIPTOR WALLET THAT HANDS OVER ITS xprv IS NOT 'refused'", async () => {
	/*
	 * THE EXACT MEASURED SHAPE OF PERBUG, 2026-12-03, on the box:
	 *
	 *   dumpprivkey      -> -32601 Method not found
	 *   dumpwallet       -> -32601 Method not found
	 *   listdescriptors  -> 200 OK, and with private=true, the wallet's xprv
	 *   getwalletinfo    -> 200 OK, NO unlocked_until (unencrypted)
	 *
	 * Modern Core implements neither legacy dump method for descriptor wallets.
	 * The old probe asked only `dumpprivkey`, read -32601 as "the credential
	 * cannot export keys", and reported the chain as hardened — while anyone
	 * with the RPC password could read the master private key out of it. The
	 * preflight was about to pass the venue to mainnet on that basis.
	 *
	 * This test is the regression. It fails against the single-method probe.
	 */
	const { adapter: a } = adapterByMethod({
		listdescriptors: { result: [{ desc: "wpkh([abc/84h/0h/0h]xpub.../0/*)#ck", active: true }] },
		getwalletinfo: { result: { walletname: "pool", balance: 0 } }, // no unlocked_until
		// dumpprivkey and dumpwallet fall through to -32601, as measured.
	});
	assert.equal(
		await a.keyExportCapability(),
		"permitted",
		"listdescriptors is a key-export route; a check that misses it endorses the chain",
	);
});

test("the descriptor probe never requests the PRIVATE form", async () => {
	/*
	 * A security check that pulls the secret it is checking for into this
	 * process's memory has made the exposure worse, not better. The verdict is
	 * assembled from `listdescriptors false` (public only) plus the encryption
	 * flag, so no call in this probe can return key material.
	 */
	const { fetchImpl, seen } = byMethod({
		listdescriptors: { result: [] },
		getwalletinfo: { result: { walletname: "pool" } },
	});
	const bodies: string[] = [];
	const recording = (async (url: string, init: { body: string }) => {
		bodies.push(init.body);
		return (fetchImpl as unknown as (u: string, i: unknown) => Promise<unknown>)(url, init);
	}) as unknown as typeof fetch;
	const a = new BitcoinRpcAdapter(
		"PERBUG",
		new JsonRpc({ url: "http://127.0.0.1:9342/wallet/pool", user: "u", password: "p", fetchImpl: recording }),
		8,
	);
	await a.keyExportCapability();
	const ld = bodies.filter((b) => b.includes("listdescriptors"));
	assert.equal(ld.length, 1, "listdescriptors is asked exactly once");
	assert.match(ld[0]!, /"params":\s*\[false\]/, "must ask for PUBLIC descriptors");
	assert.ok(
		!ld.some((b) => /"params":\s*\[true\]/.test(b)),
		"asking private=true would put the wallet's xprv in this process",
	);
	assert.ok(seen().includes("getwalletinfo"), "the lock state is read, not assumed");
});

test("an ENCRYPTED descriptor wallet is 'encrypted', so encryption is still a remedy", async () => {
	const { adapter: a } = adapterByMethod({
		listdescriptors: { result: [] },
		getwalletinfo: { result: { walletname: "pool", unlocked_until: 0 } },
	});
	assert.equal(await a.keyExportCapability(), "encrypted");
});

test("a LEGACY wallet has no descriptor route, and that really is 'refused'", async () => {
	// The measured RTM/PEP/DINGO shape after encryption: both dump methods
	// answer -13, listdescriptors does not exist. The worst verdict is what
	// an operator can act on, so it must not be diluted to 'refused' by the
	// absent third route.
	const { adapter: a } = adapterByMethod({
		dumpprivkey: { error: { code: -13, message: "Error: Please enter the wallet passphrase" } },
		dumpwallet: { error: { code: -13, message: "Error: Please enter the wallet passphrase" } },
	});
	assert.equal(await a.keyExportCapability(), "encrypted");
});

test("dumpwallet alone is enough to condemn a chain", async () => {
	/*
	 * -8 is "Cannot open wallet dump file" — the method ran, cleared the lock
	 * check, and failed only on the deliberately impossible path. A writable
	 * path would have produced every private key in the wallet. A fork that
	 * whitelists dumpprivkey away but forgets dumpwallet must not pass.
	 */
	const { adapter: a } = adapterByMethod({
		dumpwallet: { error: { code: -8, message: "Cannot open wallet dump file" } },
	});
	assert.equal(await a.keyExportCapability(), "permitted");
});

test("the dumpwallet probe cannot write a file anywhere", async () => {
	const { fetchImpl } = byMethod({});
	const bodies: string[] = [];
	const recording = (async (url: string, init: { body: string }) => {
		bodies.push(init.body);
		return (fetchImpl as unknown as (u: string, i: unknown) => Promise<unknown>)(url, init);
	}) as unknown as typeof fetch;
	const a = new BitcoinRpcAdapter(
		"PEP",
		new JsonRpc({ url: "http://127.0.0.1:9001", user: "u", password: "p", fetchImpl: recording }),
		8,
	);
	await a.keyExportCapability();
	const dw = bodies.find((b) => b.includes("dumpwallet"))!;
	assert.ok(dw, "dumpwallet is probed");
	/*
	 * The path must be under /dev/null, so open() fails with ENOTDIR before any
	 * key is serialised. A plausible-looking path like /tmp/probe.txt would
	 * write the entire wallet on an unencrypted daemon.
	 */
	assert.match(dw, /\/dev\/null\//, "the dump destination must be impossible to open");
});

test("ONE OPEN ROUTE OUTRANKS TWO CLOSED ONES", async () => {
	// The ordering property stated as a property: refused < encrypted < unknown
	// < permitted, so a chain scores 'refused' only when EVERY route refuses.
	const closed = { error: { code: -32601, message: "Method not found" } };
	const cases: Array<[Record<string, unknown>, string]> = [
		[{ dumpprivkey: { error: { code: -5, message: "Invalid address" } } }, "permitted"],
		[{ dumpprivkey: closed, dumpwallet: closed }, "refused"],
		[
			{
				dumpprivkey: { error: { code: -13, message: "passphrase" } },
				dumpwallet: closed,
				listdescriptors: closed,
			},
			"encrypted",
		],
		[
			// An unmeasurable route must not be averaged away by a safe one.
			{ dumpprivkey: { error: { code: -99, message: "who knows" } }, dumpwallet: closed },
			"unknown",
		],
	];
	for (const [replies, want] of cases) {
		const { adapter: a } = adapterByMethod(replies);
		assert.equal(await a.keyExportCapability(), want, JSON.stringify(replies));
	}
});

test("the probe never asks about a real address, so it cannot receive a key", async () => {
	const { calls, fetchImpl } = rpcStub({ error: { code: -5, message: "Invalid address" } });
	const seen: string[] = [];
	const spy = (async (url: string, init?: { body?: string }) => {
		seen.push(String(init?.body ?? ""));
		return fetchImpl(url as never, init as never);
	}) as unknown as typeof fetch;
	await new BitcoinRpcAdapter(
		"PEP",
		new JsonRpc({ url: "http://127.0.0.1:9001", fetchImpl: spy }),
		8,
	).keyExportCapability();

	/*
	 * The probe now covers three export routes, so pinning the call list to
	 * exactly ["dumpprivkey"] would be pinning the gap that let PERBUG through.
	 * What matters is the SAFETY property, asserted directly: not one of these
	 * calls may name a real address, a writable path, or the private form of a
	 * descriptor — so none of them can return key material.
	 */
	assert.deepEqual(calls, ["dumpprivkey", "dumpwallet", "listdescriptors"]);
	assert.match(seen.join("\n"), /not-an-address/);
	for (const body of seen) {
		assert.ok(
			!/"params":\s*\[true\]/.test(body),
			`a private=true descriptor request would return an xprv: ${body}`,
		);
	}
	const dumped = seen.find((b) => b.includes("dumpwallet"))!;
	assert.match(dumped, /\/dev\/null\//, "the dump path must be impossible to open");
});

/* --------------------------------------------------------- the go-live gate */

function deps(
	extra: Partial<PreflightDeps> = {},
): PreflightDeps {
	const db = new Database(":memory:");
	return {
		db,
		ledger: new Ledger(db),
		configPath: "/nonexistent/exchange.json",
		env: {},
		...extra,
	} as PreflightDeps;
}

const check = (r: { checks: readonly { id: string; pass: boolean; evidence: string; fundsCritical: boolean }[] }) =>
	r.checks.find((c) => c.id === "custody:node-key-export")!;

test("THE PREFLIGHT FAILS, FUNDS-CRITICAL, WHILE THE CREDENTIAL CAN EXPORT KEYS", async () => {
	const r = await preflight(
		deps({
			nodeKeyExport: async () => [
				{ chain: "PEP", verdict: "permitted" },
				{ chain: "RTM", verdict: "refused" },
			],
		}),
	);
	const c = check(r);
	assert.equal(c.pass, false);
	assert.equal(c.fundsCritical, true, "this failure takes 100% of the rail's deposits");
	assert.match(c.evidence, /PEP=permitted/);
	assert.match(c.evidence, /rpcwhitelist/, "the remedy must be in the evidence the operator reads");
	assert.ok(r.blocking.some((b) => b.id === "custody:node-key-export"));
	assert.equal(r.ready, false);
});

test("UNKNOWN FAILS TOO — an unprobed credential is not a safe one", async () => {
	// No dep at all: nothing asked the daemons. That is the state every caller
	// but golivecli is in, and it must not read as a pass.
	assert.equal(check(await preflight(deps())).pass, false);
	// And a probe that throws is the same answer, not an absent check.
	const threw = await preflight(
		deps({
			nodeKeyExport: async () => {
				throw new Error("the daemon did not answer");
			},
		}),
	);
	assert.equal(check(threw).pass, false);
	assert.match(check(threw).evidence, /did not answer/);
});

test("it passes only when every self-custodied chain refuses the method", async () => {
	const r = await preflight(
		deps({
			nodeKeyExport: async () => [
				{ chain: "PEP", verdict: "refused" },
				{ chain: "RTM", verdict: "refused" },
			],
		}),
	);
	assert.equal(check(r).pass, true);
});

/* ------------------- 'encrypted' is conditional, not forbidden ------------ */
//
// THIS BLOCK REPLACES AN ASSERTION THAT 'encrypted' CAN NEVER PASS. That
// assertion had a real concern behind it — "the passphrase lives in a file on
// the same host" — but it made the gate unsatisfiable: REMEDY step (3) tells
// the operator to run `encryptwallet`, step (4) says the verdict must then be
// "'refused' or 'encrypted'", and PEP 1.1.0 / Dingocoin 1.18.2 have no
// `rpcwhitelist` to produce 'refused' with at all. So the old rule told the
// operator to do the one thing it would then fail them for.
//
// The fix is not to relax the rule but to CHECK THE CONCERN: encryption counts
// only while the service account cannot read the passphrase. These tests pin
// both directions, with real files and real modes rather than a stub, because
// the thing being asserted is a permission bit.

import { chmodSync, mkdtempSync, writeFileSync } from "node:fs";
import { join } from "node:path";

/**
 * A spend-secret file whose readability by `serviceUser` is decided by its
 * mode. The service user is this process's own user, so the test is
 * deterministic on any host — naming `www-data` would silently pass on a
 * machine where that account does not exist, which is the wrong reason to be
 * green.
 */
function spendFile(mode: number): { path: string; user: string } {
	/*
	 * /tmp, NOT os.tmpdir(). On macOS tmpdir() is a per-user /var/folders/...
	 * directory with mode 700, so `nobody` cannot traverse into it and the
	 * check short-circuits on the parent before the file's own mode is ever
	 * read — the "readable" case then looks unreadable and the "unreadable"
	 * case passes for a reason that has nothing to do with what is being
	 * tested. /tmp is 1777 on both macOS and Linux.
	 */
	const dir = mkdtempSync("/tmp/blockle-spend-");
	// The service account must be able to TRAVERSE to the file, or the check
	// short-circuits on the directory and the file's own mode is never read —
	// which would make the "readable" case pass for the wrong reason.
	chmodSync(dir, 0o755);
	const path = join(dir, "exchange-spend.env");
	writeFileSync(path, "CHAIN_PEP_PASSPHRASE=not-a-real-passphrase\n");
	chmodSync(path, mode);
	/*
	 * `nobody` rather than this process's own user, and rather than www-data.
	 * readableByService resolves users out of /etc/passwd, where macOS keeps
	 * only system accounts — so a developer's own username does not resolve and
	 * the check returns "undetermined", which this test would then have read as
	 * a pass. `nobody` is in /etc/passwd on both macOS and Linux, and owns
	 * nothing here, so the mode bits decide the answer and nothing else does.
	 */
	return { path, user: "nobody" };
}

test("ENCRYPTED PASSES when the service account cannot read the passphrase", async () => {
	// 0600 owned by this test's user: exactly the deployed shape (0600
	// root:root) as seen by a service account that is not the owner.
	const { path, user } = spendFile(0o600);
	const r = await preflight(
		deps({
			nodeKeyExport: async () => [
				{ chain: "PEP", verdict: "encrypted" },
				{ chain: "DINGO", verdict: "encrypted" },
				{ chain: "PERBUG", verdict: "refused" },
			],
			spendSecretPath: path,
			serviceUser: user,
		}),
	);
	assert.equal(check(r).pass, true, check(r).evidence);
	assert.match(check(r).evidence, /has no read bit/);
});

test("ENCRYPTED FAILS when the passphrase is readable by the service account", async () => {
	/*
	 * The failure this catches is a plausible half-done remediation: the
	 * operator encrypts the wallets but leaves CHAIN_*_PASSPHRASE in
	 * exchange-coins.env, which is 0640 root:www-data. The verdict still reads
	 * 'encrypted' and nothing has actually changed — that credential can call
	 * walletpassphrase and then dumpprivkey.
	 */
	// 0644: world-readable, so `nobody` can read it — the half-done
	// remediation this check exists to catch.
	const { path, user } = spendFile(0o644);
	const r = await preflight(
		deps({
			nodeKeyExport: async () => [{ chain: "PEP", verdict: "encrypted" }],
			spendSecretPath: path,
			serviceUser: user,
		}),
	);
	assert.equal(check(r).pass, false);
	assert.match(check(r).evidence, /is not a control/);
	assert.equal(check(r).fundsCritical, true);
});

test("ENCRYPTED FAILS when nothing said where the passphrase lives", async () => {
	// Unverifiable is a failure, like 'unknown' — the check must not assume the
	// half of the control it cannot see.
	const r = await preflight(
		deps({ nodeKeyExport: async () => [{ chain: "PEP", verdict: "encrypted" }] }),
	);
	assert.equal(check(r).pass, false);
	assert.match(check(r).evidence, /could not be checked/);
});

test("a 'permitted' chain still fails even beside encrypted ones", async () => {
	const { path, user } = spendFile(0o600);
	const r = await preflight(
		deps({
			nodeKeyExport: async () => [
				{ chain: "PEP", verdict: "encrypted" },
				{ chain: "DINGO", verdict: "permitted" },
			],
			spendSecretPath: path,
			serviceUser: user,
		}),
	);
	assert.equal(check(r).pass, false, "one open chain is enough to hold the gate shut");
	assert.match(check(r).evidence, /'permitted'/);
});

test("AN UNRESOLVABLE SERVICE USER IS NOT A PASS", async () => {
	/*
	 * THE FALSE PASS THIS CHECK ITSELF HAD. readableByService answers out of
	 * /etc/passwd and returns ok:false when the user has no line there. This
	 * caller inverts that result — it is asserting the account CANNOT read the
	 * passphrase — so "the user does not exist" came back as "the secret is
	 * unreachable", and the funds-critical check went green on a host where
	 * nothing had been verified at all.
	 *
	 * It is caught here with a user that cannot exist, which is also what a
	 * typo'd EXCHANGE_SERVICE_USER would look like in production.
	 */
	const { path } = spendFile(0o600);
	const r = await preflight(
		deps({
			nodeKeyExport: async () => [{ chain: "PEP", verdict: "encrypted" }],
			spendSecretPath: path,
			serviceUser: "definitely-not-a-user-on-this-host",
		}),
	);
	assert.equal(check(r).pass, false, "ignorance must not read as safety");
	assert.match(check(r).evidence, /could not be determined|Not determined is not a pass/);
	assert.equal(check(r).fundsCritical, true);
});

test("a MISSING spend file is undetermined, not safe", async () => {
	// A path that does not exist means the passphrase is somewhere else, and
	// this check has no idea where. That is not the same as unreachable.
	const r = await preflight(
		deps({
			nodeKeyExport: async () => [{ chain: "PEP", verdict: "encrypted" }],
			spendSecretPath: "/nonexistent/blockle/exchange-spend.env",
			serviceUser: "nobody",
		}),
	);
	assert.equal(check(r).pass, false);
	assert.match(check(r).evidence, /could not be determined|Not determined is not a pass/);
});
