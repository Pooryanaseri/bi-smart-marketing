#!/usr/bin/env node
// Monitoring job (migration 0054): runs ops_health for every active seller, prints the result, optionally posts
// the problems to an ops webhook, and exits 3 when anything is critical (so a plain cron alerts too); 1 = the check itself failed.
//
//   node scripts/jobs/health-check.mjs [--now=ISO]
//
// OPS_ALERT_WEBHOOK_URL (optional, https only): a Slack-compatible incoming webhook; it receives {text} with
// the seller name and the failing checks - counts and times only, never customer data.
// Owner alerts (migration 0071): with OWNER_NOTIFICATIONS_ENABLED=true and APP_BASE_URL, a store whose status is red
// gets one SMS to its owner per problem and day (claim_owner_alert decides; never in the store's quiet hours).
// 0172: in Bale first when the owner linked it (and Bale is on), else or on failure by SMS, as the morning digest.
import pg from 'pg';
import { forEachSeller, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { providerFromEnv } from '../lib/sms-providers.mjs';
import { CHECKS } from '../../src/modules/status/status.mjs';
import { baleEnabled, baleProvider } from '../../src/lib/bale.mjs';
import { errorsAlertLine } from '../../src/lib/app-errors.mjs';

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

/** The owner's SMS for new critical problems (pure, tested): plain words and a link to /status, no customer data. */
export function ownerAlertText(checks, baseUrl) {
  const words = checks.map((c) => CHECKS[c]?.alert ?? c);
  return `هشدار سامانه: ${words.join('، ')}.\nچه باید کرد: ${String(baseUrl).replace(/\/$/, '')}/status`;
}

/** Claim, send and record one store's owner alert; { sent, checks } or null when there is nothing (new) to say. */
export async function alertOwner(client, sellerId, now, { provider, baseUrl, bale = null }) {
  const inTx = async (fn) => {
    await client.query('BEGIN');
    try {
      await client.query('SET LOCAL ROLE app_worker');
      await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
      const r = await fn();
      await client.query('COMMIT');
      return r;
    } catch (e) { await client.query('ROLLBACK').catch(() => {}); throw e; }
  };
  const claim = await inTx(async () => (await client.query('SELECT * FROM public.claim_owner_alert($1::timestamptz)', [now])).rows[0]);
  if (!claim) return null;
  const text = ownerAlertText(claim.checks, baseUrl);
  // 0172: the owner's Bale chat first when linked (and Bale is on); SMS if Bale fails or there is no chat
  let r = { ok: false, error: 'no channel' }, used = provider;
  if (claim.bale_chat_id && bale) { r = await bale.send({ chatId: claim.bale_chat_id, text }); used = bale; }
  if (!r.ok && claim.phone && provider) { r = await provider.send({ to: claim.phone, text, idempotencyKey: `${sellerId}:${claim.idempotency_key}` }); used = provider; }
  await inTx(async () => {
    for (const id of claim.notification_ids) {
      await client.query('SELECT public.record_owner_notification($1, $2, $3, $4, $5, $6)', [id, text, r.ok, used?.name ?? 'none', r.providerMessageId ?? null, r.error ?? null]);
    }
  });
  return { sent: r.ok, checks: claim.checks, error: r.error, via: used?.name };
}

/**
 * The SMS panel's credit (0114), read once per run for the whole platform and recorded for ops_health's 'sms_credit'.
 * Nothing when the provider cannot tell its balance (sandbox, an http panel without a balance URL).
 */
export async function recordSmsCredit(client, provider) {
  if (typeof provider?.balance !== 'function') return null;
  const b = await provider.balance();
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query('SELECT public.record_sms_credit($1, $2, $3)', [provider.name, b.ok ? b.creditToman : null, b.ok ? null : b.error]);
    await client.query('COMMIT');
  } catch (e) { await client.query('ROLLBACK').catch(() => {}); throw e; }
  return b;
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
  const owners = process.env.OWNER_NOTIFICATIONS_ENABLED === 'true';
  if (owners && !process.env.APP_BASE_URL) console.error('owner alerts: APP_BASE_URL is required (the link in the SMS); none sent');
  const provider = owners && process.env.APP_BASE_URL ? providerFromEnv(process.env, { purpose: 'service' }) : null;
  const bale = provider && baleEnabled() ? baleProvider({ token: process.env.BALE_BOT_TOKEN }) : null;
  let errLine = null;
  try {
    if (process.env.MESSAGING_ENABLED === 'true' || owners) {
      const credit = await recordSmsCredit(client, providerFromEnv(process.env)).catch((e) => ({ ok: false, error: e.message }));
      if (credit) console.log(credit.ok ? `SMS credit: ${credit.creditToman} toman` : `SMS credit: not readable (${credit.error})`);
    }
    await forEachSeller(client, async (c, s) => {
      await c.query('BEGIN');
      try {
        await c.query('SET LOCAL ROLE app_worker');
        await c.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: s.id })]);
        const health = (await c.query('SELECT public.ops_health($1::timestamptz) AS h', [now])).rows[0].h;
        await c.query('COMMIT');
        results.push({ id: s.id, name: s.name, health });
        const bad = health.checks.filter((c) => c.status !== 'ok').map((c) => `${c.check} ${c.status}`);
        console.log(`${health.status === 'ok' ? '✓' : health.status === 'warn' ? '!' : '✗'} ${s.name}: ${health.status}${bad.length ? ` (${bad.join(', ')})` : ''}`);
        if (provider && health.status === 'critical') {
          const a = await alertOwner(c, s.id, now, { provider, baseUrl: process.env.APP_BASE_URL, bale })
            .catch((e) => ({ sent: false, checks: [], error: e.message }));
          if (a) console.log(`  owner alert ${a.sent ? `sent (${a.via})` : `failed (${a.error})`}: ${a.checks.join(', ')}`);
        }
      } catch (e) {
        await c.query('ROLLBACK').catch(() => {});
        results.push({ name: s.name, health: { status: 'critical', checks: [{ check: 'health_check_failed', value: e.message.slice(0, 120), status: 'critical' }] } });
        console.error(`✗ ${s.name}: health check failed: ${e.message}`);
      }
    });
    // 0195: the server's own errors of the last hour (no store's data), for the same ops alert
    await client.query('BEGIN');
    try {
      await client.query('SET LOCAL ROLE app_worker');
      errLine = errorsAlertLine((await client.query('SELECT public.app_errors_recent(60) AS r')).rows[0].r);
      await client.query('COMMIT');
      if (errLine) console.log(`! ${errLine}`);
    } catch (e) { await client.query('ROLLBACK').catch(() => {}); console.error(`✗ server errors not read: ${e.message}`); }
  } finally {
    await client.end();
  }
  const text = [alertText(results), errLine].filter(Boolean).join('\n');
  if (text && process.env.OPS_ALERT_WEBHOOK_URL) {
    await postWebhook(process.env.OPS_ALERT_WEBHOOK_URL, text).catch((e) => console.error(`✗ webhook: ${e.message}`));
  }
  // 3, not 1: the scheduler records "ran and found problems" as a run that worked (the problems are on /status)
  if (results.some((r) => r.health.status === 'critical')) process.exit(3);
}

if (isMain(import.meta.url)) {
  main().catch((e) => { console.error(`❌ health-check.mjs: ${e.message}`); process.exit(1); });
}
