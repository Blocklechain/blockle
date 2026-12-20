// Blockle402 marketplace registry — a FREE, public directory of the agents,
// APIs and merchants that accept BLOCK via the x402 rail. Registration costs
// nothing and needs no account (the incentive is discovery + advertising that
// you accept BLOCK). Reads are public and account-free.
//
// Trust model: a listing is SELF-REPORTED. It is marked `verified:false` until
// it has real on-chain x402 activity (the dashboard/explorer join against the
// payments ledger — the chain itself can't be faked here). We never invent
// volume for a listing; unverified listings simply show no activity. Keep this
// honest: the directory lists who SAYS they accept BLOCK; the ledger says who
// actually has.
//
// SQLite (better-sqlite3), own table; shares the service DB file.

"use strict";

const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const Database = require("better-sqlite3");

const KINDS = new Set(["agent", "api", "merchant"]);
const MAX = { name: 120, description: 1000, url: 300, endpoint: 300, contact: 200, blockAddress: 120, tag: 40, tags: 10 };

function slugify(name) {
  const base = String(name)
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 48);
  return base || "listing";
}

function cleanStr(v, max) {
  if (v == null) return null;
  const s = String(v).trim();
  if (!s) return null;
  return s.slice(0, max);
}

function looksLikeUrl(u) {
  if (!u) return true; // optional
  try {
    const p = new URL(u);
    return p.protocol === "https:" || p.protocol === "http:";
  } catch {
    return false;
  }
}

class Registry {
  constructor(dbPath) {
    fs.mkdirSync(path.dirname(dbPath), { recursive: true });
    this.db = new Database(dbPath);
    this.db.pragma("journal_mode = WAL");
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS listings (
        id            TEXT PRIMARY KEY,
        kind          TEXT NOT NULL,          -- agent | api | merchant
        name          TEXT NOT NULL,
        description   TEXT,
        url           TEXT,                   -- homepage / listing URL
        endpoint      TEXT,                   -- x402 resource endpoint (agents/APIs)
        block_address TEXT,                   -- BLOCK address the provider receives at
        contact       TEXT,
        tags_json     TEXT,                   -- JSON array of short tags
        verified      INTEGER NOT NULL DEFAULT 0,
        created_at    INTEGER NOT NULL,
        updated_at    INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_listings_kind ON listings(kind);
      CREATE INDEX IF NOT EXISTS idx_listings_created ON listings(created_at);
    `);
  }

  /** Register a listing. FREE, no auth. Throws Error(message) on bad input. */
  register(input) {
    const kind = cleanStr(input && input.kind, 16);
    if (!kind || !KINDS.has(kind)) throw new Error("kind must be one of: agent, api, merchant");
    const name = cleanStr(input.name, MAX.name);
    if (!name) throw new Error("name is required");
    const url = cleanStr(input.url, MAX.url);
    const endpoint = cleanStr(input.endpoint, MAX.endpoint);
    if (!looksLikeUrl(url)) throw new Error("url must be http(s)");
    if (!looksLikeUrl(endpoint)) throw new Error("endpoint must be http(s)");
    const description = cleanStr(input.description, MAX.description);
    const blockAddress = cleanStr(input.blockAddress || input.block_address, MAX.blockAddress);
    const contact = cleanStr(input.contact, MAX.contact);
    let tags = [];
    if (Array.isArray(input.tags)) {
      tags = input.tags
        .map((t) => cleanStr(t, MAX.tag))
        .filter(Boolean)
        .slice(0, MAX.tags);
    }

    const now = Date.now();
    // Stable-ish id: slug + short random suffix (lets a provider list more than
    // one service and avoids collisions without needing accounts).
    const id = `${slugify(name)}-${crypto.randomBytes(3).toString("hex")}`;
    this.db
      .prepare(
        `INSERT INTO listings (id, kind, name, description, url, endpoint, block_address, contact, tags_json, verified, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)`,
      )
      .run(id, kind, name, description, url, endpoint, blockAddress, contact, JSON.stringify(tags), now, now);
    return this.get(id);
  }

  get(id) {
    const r = this.db.prepare("SELECT * FROM listings WHERE id = ?").get(id);
    return r ? this._view(r) : null;
  }

  /** Public list (optionally by kind), newest first. */
  list({ kind, limit = 200 } = {}) {
    const lim = Math.max(1, Math.min(Number(limit) || 200, 500));
    const rows = kind
      ? this.db.prepare("SELECT * FROM listings WHERE kind=? ORDER BY created_at DESC LIMIT ?").all(kind, lim)
      : this.db.prepare("SELECT * FROM listings ORDER BY created_at DESC LIMIT ?").all(lim);
    return rows.map((r) => this._view(r));
  }

  /** Real counts for the dashboard (zeros on a fresh registry). */
  stats() {
    const c = (sql, ...a) => this.db.prepare(sql).get(...a).c;
    return {
      agents: c("SELECT COUNT(*) c FROM listings WHERE kind='agent'"),
      apis: c("SELECT COUNT(*) c FROM listings WHERE kind='api'"),
      merchants: c("SELECT COUNT(*) c FROM listings WHERE kind='merchant'"),
      total: c("SELECT COUNT(*) c FROM listings"),
      verified: c("SELECT COUNT(*) c FROM listings WHERE verified=1"),
      asOf: Date.now(),
    };
  }

  /** Mark a listing verified (operator/automation only — call when the ledger
   *  shows real x402 activity for it). No HTTP route exposes this. */
  markVerified(id, verified = true) {
    this.db.prepare("UPDATE listings SET verified=?, updated_at=? WHERE id=?").run(verified ? 1 : 0, Date.now(), id);
    return this.get(id);
  }

  _view(r) {
    return {
      id: r.id,
      kind: r.kind,
      name: r.name,
      description: r.description || null,
      url: r.url || null,
      endpoint: r.endpoint || null,
      blockAddress: r.block_address || null,
      contact: r.contact || null,
      tags: r.tags_json ? JSON.parse(r.tags_json) : [],
      verified: !!r.verified,
      createdAt: r.created_at,
    };
  }
}

module.exports = { Registry };
