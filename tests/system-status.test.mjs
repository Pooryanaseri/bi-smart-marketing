// Migration 0070 + src/modules/status/status.mjs: the owner's system-status page. Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';
import { TIMETABLE } from '../scripts/worker.mjs';
import { CHECKS, JOBS, jobState, overall } from '../src/modules/status/status.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0c8', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('the page knows every job of the timetable (same attempts) and every health check, in Persian', async () => {
  assert.deepEqual(Object.keys(JOBS).sort(), TIMETABLE.map((j) => j.job).sort());
  for (const j of TIMETABLE) assert.equal(JOBS[j.job].attempts, j.attempts, j.job);
  const h = await asClaims(db, JOB, () => asRole(db, 'app_worker', () => q1('SELECT public.ops_health(now()) AS h')).then((r) => r.h));
  for (const c of h.checks) assert.ok(CHECKS[c.check]?.alert && CHECKS[c.check]?.fa && CHECKS[c.check]?.fix, `no words for ${c.check}`);
});

test('job states and the verdict in plain words', () => {
  const now = new Date('2026-10-22T10:00:00Z');
  const ago = (m) => new Date(now.getTime() - m * 60000).toISOString();
  const row = (o) => ({ job: 'nightly', slot: 's', status: 'succeeded', attempts: 1, started_at: ago(60), finished_at: ago(59), last_success_at: ago(59), ...o });
  assert.equal(jobState('nightly', undefined, now).state, 'never');
  assert.equal(jobState('nightly', row({}), now).state, 'ok');
  assert.equal(jobState('nightly', row({ status: 'running' }), now).state, 'running');
  assert.equal(jobState('nightly', row({ status: 'failed', attempts: 1 }), now).state, 'retrying', '1 of 3 attempts');
  assert.equal(jobState('nightly', row({ status: 'failed', attempts: 3 }), now).state, 'failed');
  assert.equal(jobState('nightly', row({ last_success_at: ago(27 * 60) }), now).state, 'late');
  assert.equal(jobState('outbox', row({ job: 'outbox', last_success_at: ago(20) }), now).state, 'late');

  const all = (o = {}) => ({ worker_minutes: 1, jobs: Object.keys(JOBS).map((job) => row({ job, finished_at: ago(5), last_success_at: ago(5) })), health: { status: 'ok', checks: [] },
    pending: {}, books: {}, last_sale_at: null, messaging_enabled: true, owner_notify_enabled: true, ...o });
  assert.equal(overall(all(), now).level, 'success');
  assert.equal(overall(all({ worker_minutes: null }), now).level, 'warning', 'never set up');
  assert.match(overall(all({ worker_minutes: 42 }), now).text, /۴۲ دقیقه/);
  assert.equal(overall(all({ worker_minutes: 42 }), now).level, 'danger');
  assert.equal(overall(all({ jobs: [row({ status: 'failed', attempts: 3 })] }), now).level, 'danger');
  assert.equal(overall(all({ health: { status: 'warn', checks: [{ check: 'model_drift', status: 'warn', value: 1 }] } }), now).level, 'warning');
});

test('system_status: owner only; job names, states and times, never the run notes', async () => {
  await asClaims(db, tenant(A), () => expectSqlError(db, 'SELECT public.system_status()', [], '42501'));
  await asClaims(db, JOB, async () => {
    await asRole(db, 'app_worker', async () => {
      await db.query("SELECT public.scheduler_finish('_worker', 'heartbeat', true, 0, NULL)");
      await db.query("SELECT public.scheduler_finish('nightly', 'old', true, 0, NULL)");
      await db.query("UPDATE public.scheduler_runs SET started_at = now() - interval '1 day' WHERE job = 'nightly' AND slot = 'old'");
      await db.query("SELECT public.scheduler_finish('nightly', 'new', false, 1, 'فروشگاه دیگر: خطا')");
    });
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const s = (await q1('SELECT public.system_status() AS s')).s;
    for (const k of ['worker_minutes', 'jobs', 'health', 'pending', 'books', 'last_sale_at', 'messaging_enabled', 'owner_notify_enabled']) assert.ok(k in s, k);
    const n = s.jobs.find((j) => j.job === 'nightly');
    assert.equal(n.slot, 'new', 'the latest run');
    assert.equal(n.status, 'failed');
    assert.ok(n.last_success_at, 'and when it last succeeded');
    assert.ok(!s.jobs.some((j) => j.job === '_worker'));
    assert.ok(!JSON.stringify(s).includes('فروشگاه دیگر'), 'run notes never reach a store owner');
    assert.ok(Number(s.worker_minutes) < 1);
    assert.ok(s.last_sale_at, 'the seeded store has sales');
  });
});
