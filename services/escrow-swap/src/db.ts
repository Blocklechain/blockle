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

    -- P2P ORDER BOOK. A maker posts an order (gives give_asset, wants want_asset)
    -- and deposits give_amount to deposit_address. Once that deposit confirms the
    -- order is 'open' and advertised. A taker fill creates a matched swap (id =
    -- order id) in the swaps/ledger tables above, which drives settlement; if the
    -- order expires funded-but-unfilled the maker is refunded. give_remaining is
    -- for future partial fills (v1 is full-fill only).
    CREATE TABLE IF NOT EXISTS orders (
      id              TEXT PRIMARY KEY,
      maker           TEXT NOT NULL,
      give_chain      TEXT NOT NULL,
      give_asset      TEXT NOT NULL,
      give_amount     TEXT NOT NULL,
      give_remaining  TEXT NOT NULL,
      want_chain      TEXT NOT NULL,
      want_asset      TEXT NOT NULL,
      want_amount     TEXT NOT NULL,
      receive_to      TEXT NOT NULL,   -- maker payout addr (on want_chain)
      refund_to       TEXT NOT NULL,   -- maker refund addr (on give_chain)
      deposit_address TEXT NOT NULL,   -- where the maker deposits give_asset
      memo            TEXT,
      deposit_txid    TEXT,            -- maker-reported deposit hint
      created         INTEGER NOT NULL,
      expiry          INTEGER NOT NULL,
      funded          INTEGER NOT NULL DEFAULT 0,  -- maker deposit confirmed
      state           TEXT NOT NULL,   -- open | matched | expired | refunding | refunded
      fill_id         TEXT,            -- the matched swap id (= order id)
      taker           TEXT
    );
    CREATE INDEX IF NOT EXISTS orders_book ON orders (state, give_chain, give_asset, want_chain, want_asset);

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
  `);
}
