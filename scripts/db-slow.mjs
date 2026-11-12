#!/usr/bin/env node
// The database's slowest queries (pg_stat_statements): by mean time, with calls and total time — what to optimise
// first. Read-only. Needs the extension (on Supabase: Database -> Extensions -> pg_stat_statements; self-hosted:
// shared_preload_libraries = 'pg_stat_statements' and CREATE EXTENSION pg_stat_statements); says so when missing.
//
//   npm run db:slow [-- --top=15] [--min-calls=5]
// DATABASE_URL: a role that may read pg_stat_statements (the owner, or pg_read_all_stats).
import pg from 'pg';
import { isMain } from './lib/is-main.mjs';

const arg = (k, d) => Number(process.argv.find((a) => a.startsWith(`--${k}=`))?.split('=')[1] ?? d);

/** One line per query: mean ms, calls, total s, the query's first 140 characters (pure, tested). */
export function slowLines(rows) {
  return rows.map((r) => `${Number(r.mean_ms).toFixed(1).padStart(9)} ms  ${String(r.calls).padStart(8)} calls  ${Number(r.total_s).toFixed(1).padStart(8)} s  `
    + String(r.query).replace(/\s+/g, ' ').slice(0, 140));
}

export async function slowQueries(client, { top = 15, minCalls = 5 } = {}) {
  const ext = (await client.query("SELECT extversion FROM pg_extension WHERE extname = 'pg_stat_statements'")).rows[0];
  if (!ext) return { ok: false, reason: 'pg_stat_statements is not installed' };
  const rows = (await client.query(`SELECT mean_exec_time AS mean_ms, calls, total_exec_time / 1000 AS total_s, query
    FROM pg_stat_statements WHERE calls >= $1 AND query NOT ILIKE '%pg_stat_statements%'
    ORDER BY mean_exec_time DESC LIMIT $2`, [minCalls, top])).rows;
  return { ok: true, rows };
}

async function main() {
  const client = new pg.Client({ connectionString: process.env.DATABASE_URL });
  await client.connect();
  try {
    const r = await slowQueries(client, { top: arg('top', 15), minCalls: arg('min-calls', 5) });
    if (!r.ok) {
      console.log(`${r.reason}. Supabase: Database -> Extensions -> pg_stat_statements. Self-hosted: shared_preload_libraries = 'pg_stat_statements', restart, CREATE EXTENSION pg_stat_statements.`);
      return;
    }
    console.log('  mean           calls      total  query');
    for (const l of slowLines(r.rows)) console.log(l);
    if (!r.rows.length) console.log('(no query called often enough yet)');
  } finally { await client.end(); }
}

if (isMain(import.meta.url)) main().catch((e) => { console.error(`❌ db-slow: ${e.message}`); process.exit(1); });
