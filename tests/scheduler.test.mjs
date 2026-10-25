// Migration 0068 + scripts/worker.mjs: the timetable's slots, claiming a (job, slot) once, retries with a pause,
// crashed runs, the heartbeat for the uptime monitor and ops_health. Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';
import { slotFor, TIMETABLE } from '../scripts/worker.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0c8', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('slots: minute buckets, the Tehran day, a catch-up window, the week', () => {
  const at = new Date('2026-10-21T22:49:30Z');            // 02:19 on 1405/07/30 in Tehran (a Thursday)
  assert.equal(slotFor({ every: 1 }, at), '2026-10-21T22:49Z');
  assert.equal(slotFor({ every: 60 }, at), '2026-10-21T22:00Z');
  assert.equal(slotFor({ daily: '00:40' }, at), '2026-10-22', 'after 00:40 Tehran: today');
  assert.equal(slotFor({ daily: '03:00' }, at), '2026-10-21', 'before 03:00: still yesterday');
  assert.equal(slotFor({ daily: '09:00', window: 180 }, at), null, 'yesterday 09:00 digest is past its window: never an SMS at night');
  assert.equal(slotFor({ daily: '09:00', window: 180 }, new Date('2026-10-22T07:00:00Z')), '2026-10-22', '10:30 Tehran: inside the window');
  assert.equal(slotFor({ weekly: { dow: 5, at: '03:00' } }, at), 'W2026-10-16', 'last Friday');
  assert.equal(slotFor({ weekly: { dow: 5, at: '03:00' } }, new Date('2026-10-23T00:00:00Z')), 'W2026-10-23', 'Friday 03:30 Tehran');
  assert.equal(slotFor({ weekly: { dow: 5, at: '03:00' } }, new Date('2026-10-22T23:00:00Z')), 'W2026-10-16', 'Friday 02:30: not yet');
  // every job is unique, has steps (or is built in), and the nightly chain ends with suggestions, the insight cycle (0112),
  // the books, then the
  // audit chain's checkpoint (0091: it covers what the night wrote)
  assert.equal(new Set(TIMETABLE.map((j) => j.job)).size, TIMETABLE.length);
  for (const j of TIMETABLE) assert.ok(j.builtin || j.steps?.length, j.job);
  const nightly = TIMETABLE.find((j) => j.job === 'nightly').steps;
  // purge-history (0126) keeps the per-day outputs bounded; before the checkpoint, which covers what the night changed
  assert.deepEqual(nightly.slice(-6), ['generate-suggestions', 'execute-suggestions', 'refresh-insights', 'accounting-autopilot', 'purge-history', 'audit-checkpoint']);
  assert.ok(nightly.indexOf('refresh-analytics') < nightly.indexOf('generate-suggestions'));
  assert.ok(nightly.indexOf('refresh-reports') > nightly.indexOf('refresh-analytics'), 'reports after the snapshots (0092)');
  assert.ok(nightly.indexOf('calibrate-settings') > nightly.indexOf('refresh-analytics'), 'calibration measures the night\'s data (0094)');
  assert.ok(nightly.indexOf('queue-birthdays') < nightly.indexOf('execute-suggestions'), 'greetings are sent the same night (0102)');
});

test('claim: once per slot, never two at a time, retries after a pause, a crashed run is taken over; worker only', async () => {
  await asClaims(db, JOB, async () => {
    await asRole(db, 'app_worker', async () => {
      const claim = (slot, max = 3, backoff = '20 minutes', timeout = '10 minutes') =>
        q1('SELECT public.scheduler_claim($1, $2, $3, $4::interval, $5::interval) AS n', ['t-job', slot, max, timeout, backoff]).then((r) => r.n);
      const age = (slot, col, mins) => db.query(`UPDATE public.scheduler_runs SET ${col} = now() - make_interval(mins => $2) WHERE job = 't-job' AND slot = $1`, [slot, mins]);
      assert.equal(await claim('s1'), 1);
      assert.equal(await claim('s1'), null, 'running: not twice');
      assert.equal(await claim('s2'), null, 'the same job still runs another slot');
      await db.query("SELECT public.scheduler_finish('t-job', 's1', false, 1, 'boom')");
      assert.equal(await claim('s1'), null, 'failed a moment ago: waits for its pause');
      await age('s1', 'finished_at', 25);
      assert.equal(await claim('s1'), 2, 'after the pause: attempt 2');
      await db.query("SELECT public.scheduler_finish('t-job', 's1', false, 1, 'boom')");
      await age('s1', 'finished_at', 35);
      assert.equal(await claim('s1'), null, 'the pause grows: 2 x 20 min');
      await age('s1', 'finished_at', 41);
      assert.equal(await claim('s1'), 3);
      await db.query("SELECT public.scheduler_finish('t-job', 's1', false, 1, 'boom')");
      await age('s1', 'finished_at', 600);
      assert.equal(await claim('s1'), null, 'out of attempts');
      // a run that never finished (the worker died) is taken over after its timeout
      assert.equal(await claim('s3'), 1);
      await age('s3', 'started_at', 11);
      assert.equal(await claim('s3'), 2);
      await db.query("SELECT public.scheduler_finish('t-job', 's3', true, 0, NULL)");
      assert.equal(await claim('s3'), null, 'done: never again');
      assert.equal((await q1("SELECT status FROM public.scheduler_runs WHERE job = 't-job' AND slot = 's3'")).status, 'succeeded');
    });
    // a person (owner session) can neither claim nor read the run log
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    await expectSqlError(db, "SELECT public.scheduler_claim('t-job', 'x', 1, '1 minute', '1 minute')", [], '42501');
    await expectSqlError(db, 'SELECT count(*) FROM public.scheduler_runs', [], '42501');
  });
});

test('heartbeat for the uptime monitor and ops_health: a silent worker is critical, failed jobs are listed by name', async () => {
  await asClaims(db, JOB, async () => {
    const health = () => asRole(db, 'app_worker', () => q1('SELECT public.ops_health(now()) AS h')).then((r) => r.h);
    const check = (h, name) => h.checks.find((c) => c.check === name);
    await asRole(db, 'app_worker', async () => {
      await db.query("DELETE FROM public.scheduler_runs WHERE job = '_worker'");
      await db.query("SELECT public.scheduler_finish('_worker', 'heartbeat', true, 0, NULL)");
      await db.query("UPDATE public.scheduler_runs SET finished_at = now() - interval '2 minutes' WHERE job = '_worker'");
      await db.query("SELECT public.scheduler_finish('t-fail', 'x', false, 1, 'boom')");
    });
    let h = await health();
    assert.equal(check(h, 'minutes_since_scheduler').status, 'ok');
    assert.equal(Number(check(h, 'minutes_since_scheduler').value), 2);
    assert.equal(check(h, 'scheduled_job_failures_24h').status, 'warn');
    // the web app's role (no seller, no person) reads only the heartbeat: minutes and job names
    const hb = await asRole(db, 'app_runtime', () => q1('SELECT public.scheduler_heartbeat() AS h')).then((r) => r.h);
    assert.equal(Number(hb.minutes_since), 2);
    assert.ok(hb.failing.includes('t-fail'));
    await expectSqlError(db, 'SELECT count(*) FROM public.scheduler_runs', [], '42501');
    await asRole(db, 'app_worker', () => db.query("UPDATE public.scheduler_runs SET finished_at = now() - interval '20 minutes' WHERE job = '_worker'"));
    h = await health();
    assert.equal(check(h, 'minutes_since_scheduler').status, 'critical');
    assert.equal(h.status, 'critical');
  });
});
