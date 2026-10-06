#!/usr/bin/env node
// Nightly job: expire what is left of wallet credits whose deadline passed (PDF §12, §20).
//
//   node scripts/jobs/expire-wallet.mjs [--now=ISO-8601]
//
// Each seller in its own transaction as app_worker with that seller's claim;
// expire_wallet_credits runs as app_definer, RLS-scoped to the same seller.
// Idempotent (GR-04): an expired lot has nothing left, so a re-run expires nothing. Up to 3 attempts per seller.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0b6';
const MAX_ATTEMPTS = 3;

async function runSeller(client, sellerId, now) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const { rows: [r] } = await client.query('SELECT public.expire_wallet_credits($1::timestamptz) AS r', [now]);
    await client.query('COMMIT');
    return r.r;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function main() {
  const now = process.argv.find((a) => a.startsWith('--now='))?.split('=')[1] ?? new Date().toISOString();
  if (Number.isNaN(Date.parse(now))) throw new Error(`invalid --now: ${now}`);
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      for (let attempt = 1; ; attempt++) {
        try {
          const r = await runSeller(client, s.id, now);
          console.log(`✓ ${s.name}: ${r.accounts} wallets, ${r.expired_amount} expired (${now})`);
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

main().catch((e) => { console.error(`❌ expire-wallet.mjs: ${e.message}`); process.exit(1); });
