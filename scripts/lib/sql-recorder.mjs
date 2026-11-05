// Preloaded (node --import) by scripts/build-supabase-demo.mjs: every statement a script sends through node-postgres
// is also appended to SQL_RECORD_FILE as plain SQL, its parameters written in as literals (sent untyped, exactly as
// node-postgres sends them, so the database reads them the same way), one JSON line per statement tagged with its
// connection: a job may run sellers side by side, and the file replays each connection's statements together.
// Local use only; records no connection details.
import { appendFileSync } from 'node:fs';
import pg from 'pg';
import utils from 'pg/lib/utils.js';

const file = process.env.SQL_RECORD_FILE;
const orig = pg.Client.prototype.query;
const ids = new WeakMap();
let next = 0;
const literal = (v) => (v === null || v === undefined ? 'NULL' : utils.escapeLiteral(String(utils.prepareValue(v))));

pg.Client.prototype.query = function (config, values, cb) {
  if (file) {
    const text = typeof config === 'string' ? config : config?.text;
    const params = Array.isArray(values) ? values : (config?.values ?? []);
    if (typeof text === 'string') {
      const sql = text.replace(/\$(\d+)\b/g, (m, n) => (Number(n) <= params.length ? literal(params[Number(n) - 1]) : m));
      if (!ids.has(this)) ids.set(this, `${process.pid}:${next++}`);
      appendFileSync(file, `${JSON.stringify({ c: ids.get(this), sql: `${sql.trim().replace(/;\s*$/, '')};` })}\n`);
    }
  }
  return orig.call(this, config, values, cb);
};
