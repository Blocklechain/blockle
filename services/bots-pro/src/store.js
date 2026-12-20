// Bots Pro's OWN database. Append/replace JSON store with atomic writes + an in-process
// write queue so concurrent requests can't corrupt a collection. One file per collection
// under dataDir. Deliberately swappable for Postgres/SQLite later — every caller goes
// through these methods, never the filesystem. (Independent from the main Blockle DB.)
import fs from 'node:fs';
import path from 'node:path';

export class Store {
  constructor(dataDir) {
    this.dir = dataDir;
    fs.mkdirSync(this.dir, { recursive: true });
    this.cache = new Map();
    this.queue = Promise.resolve();
  }

  _file(name) { return path.join(this.dir, `${name}.json`); }

  _load(name) {
    if (this.cache.has(name)) return this.cache.get(name);
    let obj = {};
    try { obj = JSON.parse(fs.readFileSync(this._file(name), 'utf8')) || {}; } catch { obj = {}; }
    this.cache.set(name, obj);
    return obj;
  }

  _flush(name) {
    const obj = this.cache.get(name) || {};
    const tmp = this._file(name) + '.tmp';
    fs.writeFileSync(tmp, JSON.stringify(obj), { mode: 0o600 });
    fs.renameSync(tmp, this._file(name));
  }

  get(name, key) { const v = this._load(name)[key]; return v === undefined ? null : structuredClone(v); }
  all(name) { return Object.values(this._load(name)).map((v) => structuredClone(v)); }
  entries(name) { return Object.entries(this._load(name)).map(([k, v]) => [k, structuredClone(v)]); }
  find(name, pred) { return this.all(name).find(pred) ?? null; }
  filter(name, pred) { return this.all(name).filter(pred); }

  _enqueue(fn) {
    const result = this.queue.then(fn);
    this.queue = result.then(() => {}, () => {});
    return result;
  }

  put(name, key, value) { return this._enqueue(() => { this._load(name)[key] = value; this._flush(name); }); }
  del(name, key) { return this._enqueue(() => { delete this._load(name)[key]; this._flush(name); }); }

  update(name, key, fn) {
    return this._enqueue(() => {
      const coll = this._load(name);
      const next = fn(coll[key] ? structuredClone(coll[key]) : null);
      if (next === undefined) return;
      coll[key] = next;
      this._flush(name);
    });
  }

  // All-or-nothing multi-collection transaction under the same write queue.
  txn(fn) {
    return this._enqueue(() => {
      const writes = [];
      const view = {
        get: (name, key) => {
          for (let i = writes.length - 1; i >= 0; i--) {
            const [n, k, v] = writes[i];
            if (n === name && k === key) return v === undefined ? null : structuredClone(v);
          }
          const v = this._load(name)[key];
          return v === undefined ? null : structuredClone(v);
        },
        all: (name) => {
          const base = Object.entries(this._load(name));
          const map = new Map(base);
          for (const [n, k, v] of writes) if (n === name) { if (v === undefined) map.delete(k); else map.set(k, v); }
          return [...map.values()].map((v) => structuredClone(v));
        },
        set: (name, key, value) => { writes.push([name, key, structuredClone(value)]); },
        del: (name, key) => { writes.push([name, key, undefined]); },
      };
      const out = fn(view);
      const touched = new Set();
      for (const [name, key, value] of writes) {
        const coll = this._load(name);
        if (value === undefined) delete coll[key]; else coll[key] = value;
        touched.add(name);
      }
      for (const name of touched) this._flush(name);
      return out;
    });
  }

  async drain() { await this.queue; }
}
