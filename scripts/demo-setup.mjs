#!/usr/bin/env node
// «نسخه نمایشی» in one command: the sample stores (scripts/seed.mjs, marked sellers.is_demo) and one run of the
// nightly analyses for their data date, so every page has something to show when presenting the app.
//
//   DATABASE_URL="<the database's admin connection>" npm run demo:setup
//
// Safe to run again (the seed and the jobs are idempotent). Then on the web app: DEMO_ACCESS_CODE=<6+ characters>
// and ANALYTICS_AS_OF=2026-10-01 (the sample data's date); log in with «ورود سریع به نسخه نمایشی». Turn it off by
// clearing DEMO_ACCESS_CODE (every demo session ends); the sample stores stay until removed.
import { spawnSync } from 'node:child_process';
import { SEED_ANCHOR } from './seed.mjs';

const steps = [
  ['seed', ['scripts/seed.mjs', '--allow-nonlocal']],
  ['analytics', ['scripts/jobs/refresh-analytics.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['basket', ['scripts/jobs/refresh-affinity.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['suggestions', ['scripts/jobs/generate-suggestions.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['insights', ['scripts/jobs/refresh-insights.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['models', ['scripts/jobs/train-models.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['scores', ['scripts/jobs/score-models.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['forecast', ['scripts/jobs/forecast-sales.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['reports', ['scripts/jobs/refresh-reports.mjs', `--as-of=${SEED_ANCHOR}`]],
];
for (const [name, args] of steps) {
  console.log(`\n== ${name}`);
  const r = spawnSync(process.execPath, args, { stdio: 'inherit', env: process.env });
  if (r.status !== 0) { console.error(`❌ demo:setup stopped at «${name}»`); process.exit(r.status ?? 1); }
}
console.log(`\n✓ sample stores ready (data date ${SEED_ANCHOR}). On the web app set DEMO_ACCESS_CODE and ANALYTICS_AS_OF=${SEED_ANCHOR}.`);
