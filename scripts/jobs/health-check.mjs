#!/usr/bin/env node
// Monitoring job (migration 0054): runs ops_health for every active seller, prints the result, optionally posts
// the problems to an ops webhook, and exits 3 when anything is critical (so a plain cron alerts too); 1 = the check itself failed.
//
//   node scripts/jobs/health-check.mjs [--now=ISO]
//
// OPS_ALERT_WEBHOOK_URL (optional, https only): a Slack-compatible incoming webhook; it receives {text} with
// the seller name and the failing checks - counts and times only, never customer data.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0c8';

/** The alert text for the problems of one or more sellers (pure, tested). */
export function alertText(results) {
  const lines = [];
  for (const r of results) {
    const bad = r.health.checks.filter((c) => c.status !== 'ok');
    if (!bad.length) continue;
    lines.push(`${r.health.status === 'critical' ? '🔴' : '🟠'} ${r.name}: ` + bad.map((c) => `${c.check}=${c.value ?? '—'} (${c.status})`).join(', '));
  }
  return lines.length ? `bi-smart-marketing health\n${lines.join('\n')}` : null;
}

export async function postWebhook(url, text, fetchImpl = fetch) {
  const u = new URL(url);
  if (u.protocol !== 'https:') throw new Error('OPS_ALERT_WEBHOOK_URL must be https');
  const res = await fetchImpl(u, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ text }),
    redirect: 'error', signal: AbortSignal.timeout(10_000) });
  if (!res.ok) throw new Error(`webhook HTTP ${res.status}`);
}

async function main() {
  const now = process.argv.find((a) => a.startsWith('--now='))?.split('=')[1] ?? new Date().toISOString();
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  const results = [];
  try {
    for (const s of await activeSellers(client)) {
      await client.query('BEGIN');
      try {
        await client.query('SET LOCAL ROLE app_worker');
        await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: s.id })]);
        const health = (await client.query('SELECT public.ops_health($1::timestamptz) AS h', [now])).rows[0].h;
        await client.query('COMMIT');
        results.push({ name: s.name, health });
        const bad = health.checks.filter((c) => c.status !== 'ok').map((c) => `${c.check} ${c.status}`);
        console.log(`${health.status === 'ok' ? '✓' : health.status === 'warn' ? '!' : '✗'} ${s.name}: ${health.status}${bad.length ? ` (${bad.join(', ')})` : ''}`);
      } catch (e) {
        await client.query('ROLLBACK').catch(() => {});
        results.push({ name: s.name, health: { status: 'critical', checks: [{ check: 'health_check_failed', value: e.message.slice(0, 120), status: 'critical' }] } });
        console.error(`✗ ${s.name}: health check failed: ${e.message}`);
      }
    }
  } finally {
    await client.end();
  }
  const text = alertText(results);
  if (text && process.env.OPS_ALERT_WEBHOOK_URL) {
    await postWebhook(process.env.OPS_ALERT_WEBHOOK_URL, text).catch((e) => console.error(`✗ webhook: ${e.message}`));
  }
  // 3, not 1: the scheduler records "ran and found problems" as a run that worked (the problems are on /status)
  if (results.some((r) => r.health.status === 'critical')) process.exit(3);
}

if (isMain(import.meta.url)) {
  main().catch((e) => { console.error(`❌ health-check.mjs: ${e.message}`); process.exit(1); });
}
