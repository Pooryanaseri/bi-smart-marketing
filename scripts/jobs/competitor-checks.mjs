#!/usr/bin/env node
// Worker: competitor price checks from the queue (PDF §17; migration 0038).
//
//   COMPETITOR_CRAWLER_ENABLED=true node scripts/jobs/competitor-checks.mjs
//
// Kill switches: this global env flag (off unless exactly "true"), each seller's connector switch
// (POST /competitors/crawler/disable) and a per-connector circuit breaker in SQL. Connectors run only
// after the owner recorded a legal attestation. Rate limit, backoff and the circuit live in SQL
// (claim_competitor_checks / complete_competitor_check), so every worker instance shares them.
//
// Adapters: only "fixture" ships - it reads prices from a local JSON file (COMPETITOR_FIXTURE_FILE,
// {"<url or identifier>": {"price": 123, "availability": "in_stock"}}) and never touches the network.
// A real source (an official API or a permitted aggregator) is added here only after legal review;
// until then a check of any other source fails with "no adapter" and backs off.
import { readFile } from 'node:fs/promises';
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0be';
const TIMEOUT_MS = 10_000;

export const crawlerEnabled = (env = process.env) => env.COMPETITOR_CRAWLER_ENABLED === 'true';

export const ADAPTERS = {
  /** Local file only: for tests and demos. */
  async fixture(check, env = process.env) {
    if (!env.COMPETITOR_FIXTURE_FILE) throw new Error('COMPETITOR_FIXTURE_FILE is not set');
    const data = JSON.parse(await readFile(env.COMPETITOR_FIXTURE_FILE, 'utf8'));
    const hit = data[check.source_url] ?? data[check.competitor_product_identifier];
    if (!hit || !(Number(hit.price) > 0)) throw new Error('not found in fixture');
    return { price: Number(hit.price), availability: ['in_stock', 'out_of_stock'].includes(hit.availability) ? hit.availability : 'unknown' };
  },
};

const withTimeout = (p, ms) => Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error(`timeout after ${ms} ms`)), ms))]);

/** One seller: claim due checks, fetch through the adapter, report each result (never throws for a single check). */
export async function runSeller(client, sellerId, { adapters = ADAPTERS, env = process.env } = {}) {
  const claims = JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId });
  const inTx = async (fn) => {
    await client.query('BEGIN');
    try {
      await client.query('SET LOCAL ROLE app_worker');
      await client.query("SELECT set_config('request.jwt.claims', $1, true)", [claims]);
      const out = await fn();
      await client.query('COMMIT');
      return out;
    } catch (e) { await client.query('ROLLBACK').catch(() => {}); throw e; }
  };
  const checks = await inTx(async () => (await client.query('SELECT * FROM public.claim_competitor_checks(20)')).rows);
  const stats = { done: 0, failed: 0 };
  for (const c of checks) {
    let result = null, error = null;
    try {
      const adapter = adapters[c.source];
      if (!adapter) throw new Error(`no adapter for source "${c.source}" (legal review pending)`);
      result = await withTimeout(adapter(c, env), TIMEOUT_MS);
    } catch (e) { error = e.message; }
    await inTx(() => client.query('SELECT public.complete_competitor_check($1, $2, $3, $4, $5)',
      [c.check_id, !error, result?.price ?? null, result?.availability ?? null, error]));
    stats[error ? 'failed' : 'done']++;
  }
  return { claimed: checks.length, ...stats };
}

async function main() {
  if (!crawlerEnabled()) {
    console.log('competitor crawler: global kill switch is off (COMPETITOR_CRAWLER_ENABLED != "true"); nothing checked');
    return;
  }
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      try {
        const r = await runSeller(client, s.id);
        console.log(`✓ ${s.name}: ${r.claimed} claimed, ${r.done} done, ${r.failed} failed (retried with backoff)`);
      } catch (e) {
        failed++;
        console.error(`✗ ${s.name}: ${e.message}`);
      }
    }
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main().catch((e) => { console.error(`❌ competitor-checks.mjs: ${e.message}`); process.exit(1); });
}
