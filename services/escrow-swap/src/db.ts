// SQLite persistence. Everything that can move value survives a crash: the swap
// + its two sides, an append-only idempotent LEDGER (every payout/refund is
// written PENDING before any send and deduped by a deterministic id, so a crash
// or retry can never double-pay), a per-UTC-day payout tally for the caps, and an
// append-only audit log.
import Database from "better-sqlite3";
import * as fs from "fs";
import * as path from "path";

export type DB = Database.Database;

export function openDb(dbPath: string): DB {
  if (dbPath !== ":memory:") fs.mkdirSync(path.dirname(dbPath), { recursive: true });
  const db = new Database(dbPath);
  db.pragma("journal_mode = WAL");
  db.pragma("foreign_keys = ON");
  migrate(db);
  return db;
}

function migrate(db: DB): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS swaps (
      id        TEXT PRIMARY KEY,
      state     TEXT NOT NULL,          -- awaiting_deposits | paying_out | done | refunding | refunded | failed | expired
      created   INTEGER NOT NULL,
      deadline  INTEGER NOT NULL,
      instant   INTEGER NOT NULL DEFAULT 0  -- 1 = relayer-filled instant swap (one user deposit)
    );

    -- Two rows per swap (idx 0,1). Each side: one party DEPOSITS depositAsset and
    -- is PAID OUT the counterparty's deposit (net of fee+gas) to payoutTo.
    CREATE TABLE IF NOT EXISTS swap_sides (
      swap_id          TEXT NOT NULL,
      idx              INTEGER NOT NULL,     -- 0 or 1
      party            TEXT NOT NULL,        -- the depositor's identity/address
      deposit_chain    TEXT NOT NULL,
      deposit_asset    TEXT NOT NULL,
      deposit_amount   TEXT NOT NULL,        -- base units (what this side must deposit)
      deposit_address  TEXT NOT NULL,        -- relayer address this side deposits to
      memo             TEXT,
      deposit_txid     TEXT,
      deposit_confirmed INTEGER NOT NULL DEFAULT 0,
      payout_chain     TEXT NOT NULL,        -- = the OTHER side's deposit_chain
      payout_asset     TEXT NOT NULL,
      payout_to        TEXT NOT NULL,        -- this party's signed receive address
      refund_to        TEXT NOT NULL,        -- this party's signed refund address
      -- Instant swaps (relayer fills from float): the quoted payout is fixed at
      -- request time rather than derived from a counterparty deposit.
      quoted_net       TEXT,                 -- net paid to the user (to-asset base units)
      quoted_fee       TEXT,                 -- fee swept to treasury (to-asset base units)
      PRIMARY KEY (swap_id, idx)
    );

    -- Idempotent money-movement ledger. id is deterministic (e.g.
    -- "payout:<swap>:<idx>" / "refund:<swap>:<idx>"), so a retry is a no-op.
    CREATE TABLE IF NOT EXISTS ledger (
      id       TEXT PRIMARY KEY,
      swap_id  TEXT NOT NULL,
      kind     TEXT NOT NULL,          -- payout | refund | fee
      chain    TEXT NOT NULL,
      asset    TEXT NOT NULL,
      amount   TEXT NOT NULL,          -- base units actually sent to 'to_addr'
      fee      TEXT NOT NULL DEFAULT '0',
      gas      TEXT NOT NULL DEFAULT '0',
      to_addr  TEXT NOT NULL,
      txid     TEXT,
      state    TEXT NOT NULL,          -- pending | sent | failed
      created  INTEGER NOT NULL,
      updated  INTEGER NOT NULL
    );

    -- Per-UTC-day payout tally per chain, for the daily caps.
    CREATE TABLE IF NOT EXISTS daily_payout (
      day     TEXT NOT NULL,           -- 'YYYY-MM-DD' UTC
      chain   TEXT NOT NULL,
      total   TEXT NOT NULL DEFAULT '0',
      PRIMARY KEY (day, chain)
    );

    CREATE TABLE IF NOT EXISTS audit (
      id      INTEGER PRIMARY KEY AUTOINCREMENT,
      ts      INTEGER NOT NULL,
      swap_id TEXT,
      event   TEXT NOT NULL,
      detail  TEXT
    );

    CREATE TABLE IF NOT EXISTS nonces (
      nonce   TEXT PRIMARY KEY,
      address TEXT NOT NULL,
      chain   TEXT NOT NULL,
      created INTEGER NOT NULL,
      expires INTEGER NOT NULL,
      used    INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS sessions (
      token      TEXT PRIMARY KEY,
      address    TEXT NOT NULL,
      chain      TEXT NOT NULL,
      public_key TEXT,
      created    INTEGER NOT NULL,
      expires    INTEGER NOT NULL
    );

    -- P2P ORDER BOOK (wait-for-counterparty model, zero float). A MAKER posts an
    -- order and deposits give_total of give_asset to the relayer; TAKERS fill it
    -- (fully or partially) by depositing the proportional want_asset. The rate is
    -- want_total/give_total (the maker sets the price). give_remaining is the
    -- unfilled amount still offered (reserved when a fill is opened, released if
    -- that fill expires unpaid). On order expiry the remainder refunds to the
    -- maker (amount - gas, no fee). Hot wallets never hold anything but in-flight
    -- deposits.
    CREATE TABLE IF NOT EXISTS orders (
      id                 TEXT PRIMARY KEY,
      maker              TEXT NOT NULL,
      give_chain         TEXT NOT NULL,
      give_asset         TEXT NOT NULL,
      give_total         TEXT NOT NULL,   -- base units the maker deposits
      give_remaining     TEXT NOT NULL,   -- unfilled + unreserved give still open
      want_chain         TEXT NOT NULL,
      want_asset         TEXT NOT NULL,
      want_total         TEXT NOT NULL,   -- want for give_total (defines the rate)
      deposit_address    TEXT NOT NULL,   -- relayer address the maker deposits to
      memo               TEXT,
      deposit_txid       TEXT,
      deposit_confirmed  INTEGER NOT NULL DEFAULT 0,
      receive_to         TEXT NOT NULL,   -- maker's want_asset payout address
      refund_to          TEXT NOT NULL,   -- maker's give_asset refund address
      state              TEXT NOT NULL,   -- pending_deposit|open|done|expiring|refunded|cancelled
      created            INTEGER NOT NULL,
      expiry             INTEGER NOT NULL -- created + duration (1h..7d)
    );
    CREATE INDEX IF NOT EXISTS idx_orders_book
      ON orders (state, give_chain, give_asset, want_chain, want_asset);

    -- One taker fill against an order. The taker deposits want_amount of the
    -- order's want_asset and receives give_amount of give_asset; the maker
    -- receives the want_amount. Settles as soon as the taker deposit confirms
    -- (the maker's is already escrowed) → single-confirmation latency.
    CREATE TABLE IF NOT EXISTS fills (
      id                 TEXT PRIMARY KEY,
      order_id           TEXT NOT NULL,
      taker              TEXT NOT NULL,
      give_amount        TEXT NOT NULL,   -- order give_asset the taker receives
      want_amount        TEXT NOT NULL,   -- want_asset the taker deposits
      deposit_address    TEXT NOT NULL,   -- relayer address the taker deposits to
      memo               TEXT,
      deposit_txid       TEXT,
      deposit_confirmed  INTEGER NOT NULL DEFAULT 0,
      receive_to         TEXT NOT NULL,   -- taker's give_asset payout address
      refund_to          TEXT NOT NULL,   -- taker's want_asset refund address
      state              TEXT NOT NULL,   -- pending_deposit|settling|done|expired|refunded
      created            INTEGER NOT NULL,
      expiry             INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_fills_order ON fills (order_id, state);

    -- Crash-safe MONOTONIC per-chain deposit-index allocator for EVM per-swap HD
    -- custody. 'next' is the highest index handed out for a chain; the next
    -- allocation is next+1, bumped in the SAME transaction as the row it belongs
    -- to (see allocateDepositIndex), so an index is committed atomically with its
    -- swap-side / order / fill and can NEVER be reused — even across a crash.
    -- Index 0 is reserved for the chain's primary/float key (legacy + relayer-
    -- float sends); per-swap deposit addresses start at 1.
    CREATE TABLE IF NOT EXISTS deposit_index_seq (
      chain TEXT PRIMARY KEY,
      next  INTEGER NOT NULL        -- highest index allocated so far (0 = none yet)
    );
  `);

  // --- additive column migration (never destructive) -----------------------
  // Per-swap-side / per-order / per-fill HD deposit index. NULL on legacy rows
  // (pre-migration single shared-address swaps) — those keep settling via the
  // chain's primary key (fromIndex null → index 0). The order book has no legacy
  // rows, but the column is still nullable for uniformity + idempotent re-runs.
  addColumnIfMissing(db, "swap_sides", "deposit_index", "INTEGER");
  addColumnIfMissing(db, "orders", "deposit_index", "INTEGER");
  addColumnIfMissing(db, "fills", "deposit_index", "INTEGER");
}

/** Add a column only if it isn't already present. SQLite has no
 *  `ADD COLUMN IF NOT EXISTS`, and ADD COLUMN on an existing name throws, so we
 *  probe PRAGMA table_info first. Purely additive — existing rows get NULL. */
function addColumnIfMissing(db: DB, table: string, column: string, decl: string): void {
  const cols = db.prepare(`PRAGMA table_info(${table})`).all() as { name: string }[];
  if (cols.some((c) => c.name === column)) return;
  db.exec(`ALTER TABLE ${table} ADD COLUMN ${column} ${decl}`);
}

/** Allocate the next monotonic deposit index for [chain]. MUST be called inside
 *  the same better-sqlite3 transaction that inserts the row it belongs to, so the
 *  index and its row commit together: a crash either rolls both back (index not
 *  consumed) or commits both (index bound to that row) — it is never reused and
 *  never handed to two swaps. Index 0 is reserved (primary/float), so the first
 *  allocation returns 1. */
export function allocateDepositIndex(db: DB, chain: string): number {
  const row = db
    .prepare(
      `INSERT INTO deposit_index_seq (chain, next) VALUES (?, 1)
       ON CONFLICT(chain) DO UPDATE SET next = next + 1
       RETURNING next`,
    )
    .get(chain) as { next: number };
  return row.next;
}
