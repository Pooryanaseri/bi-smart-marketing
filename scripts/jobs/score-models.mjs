#!/usr/bin/env node
// Nightly job: scores for every customer from each model (champion, or the rule as fallback),
// then the live check of predictions a full horizon old (PDF §21 drift / error).
//
//   node scripts/jobs/score-models.mjs [--as-of=YYYY-MM-DD]
//
// Models: churn_logreg (90 days), next_purchase_30d, clv_180d (app.ml_spec).
// Each seller in its own transaction as app_worker with that seller's claim.
// Idempotent: one prediction per (model, customer, day); a re-run scores nothing new.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0bb';
const MODELS = ['churn_logreg', 'next_purchase_30d', 'clv_180d'];

async function runSeller(client, sellerId, asOf) {
  const out = [];
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
    for (const key of MODELS) {
      const score = (await client.query('SELECT public.ml_score($1, $2::date) AS r', [key, asOf])).rows[0].r;
      const evaluation = (await client.query('SELECT public.ml_evaluate($1, $2::date) AS r', [key, asOf])).rows[0].r;
      out.push({ key, score, evaluation });
    }
    await client.query('COMMIT');
    return out;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function main() {
  const arg = process.argv.find((a) => a.startsWith('--as-of='))?.split('=')[1];
  const asOf = arg ?? (process.env.ANALYTICS_AS_OF?.trim() || defaultAsOf());
  if (!/^\d{4}-\d{2}-\d{2}$/.test(asOf)) throw new Error(`invalid as-of date: ${asOf}`);
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      try {
        for (const { key, score, evaluation } of await runSeller(client, s.id, asOf)) {
          console.log(`✓ ${s.name} · ${key}: ${score.scored} scored by ${score.source}${score.model_version ? ` ${score.model_version}` : ''} in ${score.duration_ms} ms`
            + `${score.psi !== null && score.psi !== undefined ? `, PSI ${score.psi}${score.drift ? ' (DRIFT)' : ''}` : ''}; live check: ${evaluation.evaluated} evaluated (${asOf})`);
        }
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

main().catch((e) => { console.error(`❌ score-models.mjs: ${e.message}`); process.exit(1); });
