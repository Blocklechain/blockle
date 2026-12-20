// Persistent, idempotent payment ledger. Anything that moves value is written
// BEFORE it is sent and marked settled AFTER — so a crash can never double-pay.
//
// Idempotency key = a stable hash of the X-PAYMENT header (the facilitator
// already makes the underlying EIP-3009 authorization single-use, so one
// header == one payment). On a retry we look the row up and resume from where
// we left off (e.g. settled-but-not-yet-released) instead of paying twice.
//
// Row lifecycle:  verifying -> settled -> released       (happy path)
//                 verifying -> failed                    (verify/settle fail)
//
// SQLite via better-sqlite3 (synchronous, embedded, no server).

"use strict";

const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const Database = require("better-sqlite3");

function paymentIdFromHeader(xPaymentHeader) {
  return crypto.createHash("sha256").update(String(xPaymentHeader)).digest("hex");
}

class Ledger {
  constructor(dbPath) {
    fs.mkdirSync(path.dirname(dbPath), { recursive: true });
    this.db = new Database(dbPath);
    this.db.pragma("journal_mode = WAL");
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS payments (
        id          TEXT PRIMARY KEY,
        kind        TEXT NOT NULL,
        network     TEXT,
        usdc_micro  TEXT,
        payer       TEXT,
        pay_to      TEXT,
        status      TEXT NOT NULL,
        settle_txhash TEXT,
        result_txid TEXT,
        request_json TEXT,
        receipt_json TEXT,
        error       TEXT,
        created_at  INTEGER NOT NULL,
        updated_at  INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_payments_created ON payments(created_at);
      CREATE INDEX IF NOT EXISTS idx_payments_kind ON payments(kind);
    `);
    // Additive migration: `block_out` (BLOCK base units delivered by a buy) lets
    // the dashboard show a REAL BLOCK-denominated volume. Older rows are null.
    const hasCol = this.db
      .prepare("SELECT 1 FROM pragma_table_info('payments') WHERE name='block_out'")
      .get();
    if (!hasCol) this.db.exec("ALTER TABLE payments ADD COLUMN block_out TEXT");
  }

  get(id) {
    return this.db.prepare("SELECT * FROM payments WHERE id = ?").get(id);
  }

  /** Insert a new row in 'verifying' status, or return the existing one. */
  begin({ id, kind, network, usdcMicro, payTo, request }) {
    const now = Date.now();
    const existing = this.get(id);
    if (existing) return existing;
    this.db
      .prepare(
        `INSERT INTO payments (id, kind, network, usdc_micro, pay_to, status, request_json, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, 'verifying', ?, ?, ?)`,
      )
      .run(id, kind, network || null, usdcMicro || null, payTo || null, JSON.stringify(request || {}), now, now);
    return this.get(id);
  }

  markSettled(id, { payer, settleTxhash }) {
    this.db
      .prepare(
        `UPDATE payments SET status='settled', payer=?, settle_txhash=?, updated_at=? WHERE id=?`,
      )
      .run(payer || null, settleTxhash || null, Date.now(), id);
    return this.get(id);
  }

  markReleased(id, { resultTxid, receipt, blockOut }) {
    this.db
      .prepare(
        `UPDATE payments SET status='released', result_txid=?, receipt_json=?, block_out=?, updated_at=? WHERE id=?`,
      )
      .run(resultTxid || null, receipt ? JSON.stringify(receipt) : null, blockOut != null ? String(blockOut) : null, Date.now(), id);
    return this.get(id);
  }

  markFailed(id, error) {
    this.db
      .prepare(`UPDATE payments SET status='failed', error=?, updated_at=? WHERE id=?`)
      .run(String(error).slice(0, 500), Date.now(), id);
    return this.get(id);
  }

  /** Total micro-USDC settled/released today (UTC) — for the daily cap. */
  todayMicro() {
    const startOfDay = new Date();
    startOfDay.setUTCHours(0, 0, 0, 0);
    const rows = this.db
      .prepare(
        `SELECT usdc_micro FROM payments WHERE created_at >= ? AND status IN ('settled','released')`,
      )
      .all(startOfDay.getTime());
    let sum = 0n;
    for (const r of rows) {
      if (r.usdc_micro) sum += BigInt(r.usdc_micro);
    }
    return sum;
  }

  recent(limit = 100, { statuses } = {}) {
    // Optional status filter (e.g. ['settled','released']) so the public explorer
    // can show only genuine settlements and not a wall of abandoned/failed verify
    // attempts (malformed X-PAYMENT probes etc.).
    if (Array.isArray(statuses) && statuses.length) {
      const place = statuses.map(() => "?").join(",");
      return this.db
        .prepare(`SELECT * FROM payments WHERE status IN (${place}) ORDER BY created_at DESC LIMIT ?`)
        .all(...statuses, limit);
    }
    return this.db
      .prepare("SELECT * FROM payments ORDER BY created_at DESC LIMIT ?")
      .all(limit);
  }

  /** Public, no-PII aggregate for the Blockle402 dashboard. All figures are
   *  REAL (summed from the ledger), never estimated: a fresh ledger returns
   *  zeros. "Volume" counts payments that actually settled/released. */
  stats() {
    const now = Date.now();
    const since24h = now - 24 * 60 * 60 * 1000;
    const settled = "('settled','released')";
    const sumMicro = (sql, ...args) => {
      let s = 0n;
      for (const r of this.db.prepare(sql).all(...args)) {
        if (r.usdc_micro) s += BigInt(r.usdc_micro);
      }
      return s;
    };
    const vol24 = sumMicro(
      `SELECT usdc_micro FROM payments WHERE created_at >= ? AND status IN ${settled}`,
      since24h,
    );
    const volAll = sumMicro(`SELECT usdc_micro FROM payments WHERE status IN ${settled}`);
    const count = (sql, ...args) => this.db.prepare(sql).get(...args).c;
    const tx24 = count(
      `SELECT COUNT(*) c FROM payments WHERE created_at >= ? AND status IN ${settled}`,
      since24h,
    );
    const txAll = count(`SELECT COUNT(*) c FROM payments WHERE status IN ${settled}`);
    const byKind = {};
    for (const r of this.db
      .prepare(
        `SELECT kind, COUNT(*) c FROM payments WHERE status IN ${settled} GROUP BY kind`,
      )
      .all()) {
      byKind[r.kind] = r.c;
    }
    // Distinct paying agents (EVM payer addresses) seen, 24h + all-time.
    const payers24 = count(
      `SELECT COUNT(DISTINCT payer) c FROM payments WHERE created_at >= ? AND payer IS NOT NULL AND status IN ${settled}`,
      since24h,
    );
    // BLOCK delivered (base units, 1e8) — the real BLOCK-denominated volume.
    const blockSum = (sql, ...a) => {
      let s = 0n;
      for (const r of this.db.prepare(sql).all(...a)) {
        if (r.block_out) { try { s += BigInt(r.block_out); } catch (_) {} }
      }
      return s;
    };
    const bv24 = blockSum(
      `SELECT block_out FROM payments WHERE created_at >= ? AND status IN ${settled} AND block_out IS NOT NULL`,
      since24h,
    );
    const bvAll = blockSum(`SELECT block_out FROM payments WHERE status IN ${settled} AND block_out IS NOT NULL`);
    return {
      // micro-USDC (1e6). Divide by 1e6 for USDC at the display edge.
      volume24hUsdcMicro: vol24.toString(),
      volumeAllUsdcMicro: volAll.toString(),
      // BLOCK base units (1e8) actually delivered over the rail — the headline
      // "BLOCK volume". Always present (0 on a fresh ledger), so the dashboard
      // shows real BLOCK figures, not a USDC conversion.
      blockVolume24h: bv24.toString(),
      blockVolumeAll: bvAll.toString(),
      transactions24h: tx24,
      transactionsAll: txAll,
      distinctPayers24h: payers24,
      byKind,
      asOf: now,
    };
  }
}

module.exports = { Ledger, paymentIdFromHeader };
