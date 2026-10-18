// Migration 0054: ops_health checks and the alert text. Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';
import { alertText, postWebhook } from '../scripts/jobs/health-check.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0c8', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const check = (h, name) => h.checks.find((c) => c.check === name);

test('fresh analytics is ok, stale is critical; a stuck message and a failed job are critical', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const now = '2026-10-02T06:00:00Z';
    const health = async () => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
      try { return (await asRole(db, 'app_worker', () => q1('SELECT public.ops_health($1::timestamptz) AS h', [now]))).h; }
      finally { await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]); }
    };
    await asRole(db, 'none', async () => {
      await db.query(`INSERT INTO public.job_runs (seller_id, job_type, idempotency_key, status, started_at, finished_at)
        VALUES ($1, 'analytics_snapshot', $2, 'succeeded', $3::timestamptz - interval '10 hours', $3::timestamptz - interval '10 hours')`, [A, `t-${randomUUID()}`, now]);
    });
    let h = await health();
    assert.equal(check(h, 'hours_since_nightly_analytics').status, 'ok');
    assert.equal(Number(check(h, 'hours_since_nightly_analytics').value), 10);
    // a failed job and a message stuck in 'sending'
    await asRole(db, 'none', async () => {
      await db.query(`INSERT INTO public.job_runs (seller_id, job_type, idempotency_key, status, started_at) VALUES ($1, 'market_basket', $2, 'failed', $3::timestamptz - interval '1 hour')`, [A, `t-${randomUUID()}`, now]);
      await db.query('SET LOCAL session_replication_role = replica');
      const camp = (await q1(`INSERT INTO public.campaigns (seller_id, name, objective, audience, message, channel, status) VALUES ($1, 'پایش', 'retention', '{"segments": []}', 'سلام', 'sms', 'running') RETURNING id`, [A])).id;
      const cust = (await q1('SELECT id FROM public.customers WHERE seller_id = $1 LIMIT 1', [A])).id;
      await db.query(`INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, queued_at, next_attempt_at, attempts, idempotency_key)
        VALUES ($1, $2, $3, 'sending', $4::timestamptz - interval '3 hours', $4::timestamptz - interval '2 hours', 1, $5)`, [A, camp, cust, now, `t-${randomUUID()}`]);
      await db.query('SET LOCAL session_replication_role = origin');
    });
    h = await health();
    assert.equal(check(h, 'job_failures_24h').status, 'critical');
    assert.equal(check(h, 'messages_stuck_sending').status, 'critical');
    assert.equal(h.status, 'critical');
    // stale: the same seller checked at a moment long after its last nightly run
    const before = async (at) => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
      try { return (await asRole(db, 'app_worker', () => q1('SELECT public.ops_health($1::timestamptz) AS h', [at]))).h; }
      finally { await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]); }
    };
    assert.equal(check(await before('2026-10-04T12:00:00Z'), 'hours_since_nightly_analytics').status, 'critical', '62 h after the last run before it');  });
});

test('alert text lists only the failing checks; the webhook must be https', async () => {
  const t = alertText([
    { name: 'فروشگاه الف', health: { status: 'ok', checks: [{ check: 'x', status: 'ok', value: 0 }] } },
    { name: 'فروشگاه ب', health: { status: 'critical', checks: [{ check: 'messages_stuck_sending', status: 'critical', value: 2 }, { check: 'model_drift', status: 'ok', value: 0 }] } },
  ]);
  assert.equal(t, 'bi-smart-marketing health\n🔴 فروشگاه ب: messages_stuck_sending=2 (critical)');
  assert.equal(alertText([{ name: 'a', health: { status: 'ok', checks: [] } }]), null);
  await assert.rejects(postWebhook('http://hooks.example/x', 't', async () => ({ ok: true })), /https/);
  const sent = [];
  await postWebhook('https://hooks.example/x', 'متن', async (u, init) => { sent.push([String(u), init.body]); return { ok: true }; });
  assert.deepEqual(sent, [['https://hooks.example/x', JSON.stringify({ text: 'متن' })]]);
});
