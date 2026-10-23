#!/usr/bin/env node
// Nightly job (migration 0091): verify each store's whole audit hash chain once and keep the result, so the dashboard
// only checks the rows written since (before, every dashboard view rehashed the whole chain).
//
//   node scripts/jobs/audit-checkpoint.mjs
//
// Each seller in its own transaction as app_worker with that seller's claim. Idempotent: a rerun verifies again and
// overwrites the checkpoint with the same or a later one. Up to 3 attempts per seller.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0d1';
const MAX_ATTEMPTS = 3;

async function runSeller(client, sellerId) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const { rows: [r] } = await client.query('SELECT public.checkpoint_audit_chain() AS r');
    await client.query('COMMIT');
    return r.r;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function main() {
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      for (let attempt = 1; ; attempt++) {
        try {
          const r = await runSeller(client, s.id);
          console.log(r.ok
            ? `✓ ${s.name}: audit chain intact, ${r.rows} rows verified`
            : `✗ ${s.name}: audit chain broken at row ${r.first_broken_seq} (${r.rows} rows)`);
          break;
        } catch (e) {
          if (attempt >= MAX_ATTEMPTS) { failed++; console.error(`✗ ${s.name}: giving up after ${attempt} attempts — ${e.message}`); break; }
          await new Promise((res) => setTimeout(res, 500 * 2 ** (attempt - 1)));
        }
      }
    }
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

main().catch((e) => { console.error(`❌ audit-checkpoint.mjs: ${e.message}`); process.exit(1); });
