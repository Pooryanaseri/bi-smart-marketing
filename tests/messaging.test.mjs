import {reversibleFixture} from './support/migration-boundary.mjs';
// Outbox worker, retries/dead letter, kill switches, quiet hours, opt-out and
// delivery receipts. The worker commits, so this suite builds its own
// disposable database on TEST_MIGRATIONS_DATABASE_URL and clears it after.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { buildDataset, seed, seedUuid } from '../scripts/seed.mjs';
import { runOutbox } from '../scripts/jobs/send-outbox.mjs';
import { kavenegarProvider } from '../scripts/lib/sms-providers.mjs';
import { createOptOutToken, verifyOptOutToken } from '../src/lib/opt-out-token.mjs';
import { asRole, client, expectSqlError } from './helpers.mjs';

const url = process.env.TEST_MIGRATIONS_DATABASE_URL;
const skip = !url && 'TEST_MIGRATIONS_DATABASE_URL not set';
const A = seedUuid('seller:negarin');
const SECRET = 'test-opt-out-secret-0123456789abcdef-xyz';
const BASE = 'https://bi.example';
const T0 = '2026-10-01T07:00:00Z';                       // 10:30 Tehran
const at = (minutes) => new Date(Date.parse(T0) + minutes * 60_000).toISOString();
let db;
let campaignId;
let failPhone, recoveringPhone;
let recoveringAttempts = 0;
const sends = [];

const fakeProvider = {
  name: 'fake',
  async send({ to, text, idempotencyKey }) {
    sends.push({ to, text, idempotencyKey });
    if (to === recoveringPhone && ++recoveringAttempts === 1) return { ok:false, error:'temporary provider outage' };
    if (to === failPhone) return { ok: false, error: 'fake: handset unreachable' };
    return { ok: true, providerMessageId: `fake-${idempotencyKey}` };
  },
};

function migrate(...args) {
  const r = spawnSync(process.execPath, ['scripts/migrate.mjs', ...args], {
    env: { ...process.env, MIGRATE_DATABASE_URL: url }, encoding: 'utf8',
  });
  assert.equal(r.status, 0, r.stderr);
}

async function asA(fn) {
  await db.query('BEGIN');
  try {
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)",
      [JSON.stringify({ sub: seedUuid('user:negarin:owner'), role: 'authenticated', seller_id: A, seller_role: 'owner' })]);
    const r = await fn();
    await db.query('COMMIT');
    return r;
  } catch (e) {
    await db.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function asPublic(fn) {
  await db.query('BEGIN');
  try {
    await db.query('SET LOCAL ROLE app_public_actions');
    const r = await fn();
    await db.query('COMMIT');
    return r;
  } catch (e) {
    await db.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

const outbox = (now) => runOutbox({ client: db, provider: fakeProvider, now, baseUrl: BASE, secret: SECRET, sellerIds: [A] })
  .then((s) => s[A]);
const logs = async () => (await db.query(
  'SELECT id, customer_id, status, attempts, last_error, provider_message_id, suppression_reason FROM public.campaign_logs WHERE campaign_id = $1',
  [campaignId])).rows;

before(async () => {
  if (skip) return;
  migrate('shim');
  migrate('down', '--all');
  await reversibleFixture(url);
  db = client(url);
  await db.connect();
  await seed(db, buildDataset());
  campaignId = await asA(async () => {
    const id = (await db.query(
      `INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct, attribution_window_days)
       VALUES ('آزمون ارسال', 'winback', '{"segments":["At Risk","Churned"]}', 'سلام، مجموعه جدید رسیده است.', 'sms', 20, 7)
       RETURNING id`)).rows[0].id;
    const sub = await asRole(db, 'app_worker', async () =>
      (await db.query("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id])).rows[0].r);
    assert.equal(sub.status, 'approved');
    await asRole(db, 'app_worker', () => db.query('SELECT app.dispatch_campaign_at($1, $2::timestamptz)', [id, T0]));
    return id;
  });
  const queued = await logs();
  recoveringPhone = (await db.query('SELECT phone FROM public.customers WHERE id = $1', [queued[2].customer_id])).rows[0].phone;
  failPhone = (await db.query('SELECT phone FROM public.customers WHERE id = $1', [queued[0].customer_id])).rows[0].phone;
});

after(async () => {
  if (skip) return;
  await db.end();
  migrate('down', '--all', '--allow-data-loss');        // disposable test database
});

test('global kill switch: without MESSAGING_ENABLED=true the worker sends nothing', { skip }, () => {
  const r = spawnSync(process.execPath, ['scripts/jobs/send-outbox.mjs'], {
    env: { ...process.env, DATABASE_URL: url, MESSAGING_ENABLED: '' }, encoding: 'utf8',
  });
  assert.equal(r.status, 0);
  assert.match(r.stdout, /global kill switch/);
});

test('per-seller kill switch and quiet hours: nothing is claimed', { skip }, async () => {
  await asA(() => db.query('UPDATE public.messaging_settings SET messaging_enabled = false'));
  assert.equal((await outbox(at(60))).claimed, 0);
  await asA(() => db.query('UPDATE public.messaging_settings SET messaging_enabled = true'));
  assert.equal((await outbox('2026-10-01T20:00:00Z')).claimed, 0, '23:30 Tehran is quiet time');
  assert.equal(sends.length, 0);
});

test('consent withdrawn after dispatch is suppressed at send time', { skip }, async () => {
  const target = (await logs())[1];
  await asA(() => db.query('UPDATE public.customers SET marketing_consent = false WHERE id = $1', [target.customer_id]));
  await outbox(at(60));
  const after = (await logs()).find((l) => l.id === target.id);
  assert.deepEqual([after.status, after.suppression_reason], ['suppressed', 'consent_withdrawn']);
  assert.ok(!sends.some((s) => s.idempotencyKey.includes(target.customer_id)), 'never handed to the provider');
});

test('each message is sent once with an authentic opt-out link; failures retry', { skip }, async () => {
  const all = await logs();
  const sent = all.filter((l) => l.status === 'sent');
  const retrying = all.filter((l) => l.status === 'queued');
  assert.ok(sent.length > 10, `sent ${sent.length}`);
  assert.equal(retrying.length, 2, 'both failed deliveries wait for a retry');
  assert.equal(retrying[0].attempts, 1);
  for (const s of sends) {
    const link = s.text.match(/\/u\/(\S+)$/);
    assert.ok(link, 'every message carries the opt-out link');
    const logId = verifyOptOutToken(link[1], SECRET);
    assert.ok(all.some((l) => l.id === logId), 'token resolves to the message it was sent with');
  }
  const before = sends.length;
  const again = await outbox(at(60));                  // same instant: retry not due yet
  assert.equal(again.claimed, 0);
  assert.equal(sends.length, before, 'no duplicate sends (GR-04)');
});

test('three failed attempts move a message to the dead letter state', { skip }, async () => {
  await outbox(at(62));                                // attempt 2 (due after 1 min)
  assert.equal(recoveringAttempts, 2);
  const recovered = sends.filter(s => s.to === recoveringPhone);
  assert.equal(recovered[0].idempotencyKey, recovered[1].idempotencyKey);
  assert.ok((await logs()).some(l => l.status === 'sent' && l.provider_message_id === 'fake-'+recovered[1].idempotencyKey));
  await outbox(at(70));                                // attempt 3 (due after 2 more min)
  const dead = (await logs()).find((l) => l.status === 'failed');
  assert.ok(dead, 'message is dead-lettered');
  assert.equal(dead.attempts, 3);
  assert.equal(recoveringAttempts, 2, 'recovered delivery is not sent again');
  assert.match(dead.last_error, /unreachable/);
  assert.equal((await outbox(at(200))).claimed, 0, 'dead letters are never retried automatically');
});

test('an expired lease is reclaimed after a worker crash', { skip }, async () => {
  const id = (await logs()).find((l) => l.status === 'sent').id;
  await db.query("UPDATE public.campaign_logs SET status = 'sending', next_attempt_at = $2 WHERE id = $1", [id, at(80)]);
  await outbox(at(70));                                // lease still valid
  assert.equal((await logs()).find((l) => l.id === id).status, 'sending');
  await outbox(at(81));                                // lease expired
  assert.equal((await logs()).find((l) => l.id === id).status, 'sent');
});

test('reporting twice is a no-op; end users cannot report at all (review C-01)', { skip }, async () => {
  const l = (await logs()).find((x) => x.status === 'sent');
  await asA(() => expectSqlError(db,
    "SELECT public.report_send_result($1, true, 'kavenegar', '900000001')", [l.id], '42501'));
  const r = await asA(() => asRole(db, 'app_worker', async () => (await db.query(
    "SELECT public.report_send_result($1, false, 'fake', null, 'late error') AS s", [l.id])).rows[0].s));
  assert.equal(r, 'sent');
});

test('delivery receipts: applied once, only through app_public_actions', { skip }, async () => {
  const l = (await logs()).find((x) => x.status === 'sent');
  const first = await asPublic(async () => (await db.query(
    "SELECT public.record_delivery_status('fake', $1, true) AS s", [l.provider_message_id])).rows[0].s);
  const second = await asPublic(async () => (await db.query(
    "SELECT public.record_delivery_status('fake', $1, false) AS s", [l.provider_message_id])).rows[0].s);
  const unknown = await asPublic(async () => (await db.query(
    "SELECT public.record_delivery_status('fake', 'nope', true) AS s")).rows[0].s);
  assert.deepEqual([first, second, unknown], ['delivered', 'delivered', 'unknown']);
  await db.query('BEGIN');
  try {
    await db.query('SET LOCAL ROLE authenticated');
    await expectSqlError(db, "SELECT public.record_delivery_status('fake', 'x', true)", [], '42501');
    await expectSqlError(db, 'SELECT public.opt_out_by_log(gen_random_uuid())', [], '42501');
  } finally {
    await db.query('ROLLBACK');
  }
});

test('opt-out: SMS consent off immediately and every pending SMS of that customer suppressed; email consent untouched', { skip }, async () => {
  const target = (await logs()).find((x) => x.status === 'sent');
  // a second, still-queued message to the same customer
  const other = await asA(async () => {
    const id = (await db.query(
      `INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct)
       VALUES ('دوم', 'winback', '{"segments":["At Risk","Churned"]}', 'پیام دوم', 'sms', 5) RETURNING id`)).rows[0].id;
    await asRole(db, 'app_worker', async () => {
      await db.query("SELECT app.submit_campaign_at($1, '2026-10-01')", [id]);
      await db.query('SELECT app.dispatch_campaign_at($1, $2::timestamptz)', [id, at(24 * 60)]);
    });
    return id;
  });
  const emailBefore = (await db.query('SELECT consent_email FROM public.customers WHERE id = $1', [target.customer_id])).rows[0].consent_email;
  const token = createOptOutToken(target.id, SECRET);
  const logId = verifyOptOutToken(token, SECRET);
  const r = await asPublic(async () => (await db.query('SELECT public.opt_out_by_log($1) AS r', [logId])).rows[0].r);
  assert.equal(r.seller, 'پوشاک نگارین');
  assert.equal(r.channel, 'sms');
  const c = (await db.query('SELECT consent_sms, consent_email, marketing_consent FROM public.customers WHERE id = $1', [target.customer_id])).rows[0];
  assert.equal(c.consent_sms, false);
  // the link withdraws the channel the message came on; email consent stays as it was
  assert.equal(c.consent_email, emailBefore);
  assert.equal(c.marketing_consent, emailBefore);
  const pending = (await db.query(
    "SELECT status, suppression_reason FROM public.campaign_logs WHERE campaign_id = $1 AND customer_id = $2",
    [other, target.customer_id])).rows;
  for (const p of pending) assert.deepEqual([p.status, p.suppression_reason], ['suppressed', 'opted_out']);
});

test('opt-out tokens cannot be forged or altered', () => {
  const id = '9897694b-1a9e-5c2c-a208-c7aa072f79e2';
  const token = createOptOutToken(id, SECRET);
  assert.equal(verifyOptOutToken(token, SECRET), id);
  assert.equal(verifyOptOutToken(token, `${SECRET}-other`), null);
  const [p, s] = token.split('.');
  assert.equal(verifyOptOutToken(`${p}.${s.slice(0, -1)}${s.at(-1) === 'A' ? 'B' : 'A'}`, SECRET), null);
  assert.equal(verifyOptOutToken('garbage', SECRET), null);
});

test('kavenegar adapter: parses success and failure without throwing', async () => {
  const ok = kavenegarProvider({ apiKey: 'k', fetchImpl: async (url, init) => {
    assert.match(String(url), /\/k\/sms\/send\.json$/);
    assert.equal(init.body.get('receptor'), '09120000000');
    return new Response(JSON.stringify({ return: { status: 200 }, entries: [{ messageid: 8792343 }] }));
  } });
  assert.deepEqual(await ok.send({ to: '09120000000', text: 'سلام', idempotencyKey: 'k1' }), { ok: true, providerMessageId: '8792343' });
  const bad = kavenegarProvider({ apiKey: 'k', fetchImpl: async () =>
    new Response(JSON.stringify({ return: { status: 418, message: 'credit' } }), { status: 418 }) });
  const r = await bad.send({ to: '0912', text: 'x', idempotencyKey: 'k2' });
  assert.equal(r.ok, false);
  assert.match(r.error, /418/);
  const down = kavenegarProvider({ apiKey: 'k', fetchImpl: async () => { throw new Error('ECONNRESET'); } });
  assert.match((await down.send({ to: '0912', text: 'x', idempotencyKey: 'k3' })).error, /ECONNRESET/);
});

test('rollbacks that would destroy the audit trail or send state are refused (F2, audit)', { skip }, async () => {
  const run = (...args) => spawnSync(process.execPath, ['scripts/migrate.mjs', ...args], {
    env: { ...process.env, MIGRATE_DATABASE_URL: url }, encoding: 'utf8',
  });
  // Revert (unguarded) migrations until `version` is the newest one applied.
  const downTo = (version) => {
    const applied = run('status').stdout.split('\n').filter((l) => l.startsWith('[x]')).map((l) => l.slice(4, 18));
    const steps = applied.filter((v) => v > version).length;
    if (steps > 0) assert.equal(run('down', `--steps=${steps}`).status, 0);
  };
  // 0085: the seed records return reasons; rolling back would delete them
  downTo('20261005000085');
  const reasons = run('down', '--steps=1');
  assert.notEqual(reasons.status, 0);
  assert.match(reasons.stderr, /refusing to roll back 0085/);
  assert.equal(run('down', '--steps=1', '--allow-data-loss').status, 0);
  // 0022: a customer with SMS on and email off; rolling back would lose that
  await db.query(`UPDATE public.customers SET consent_email = false
                   WHERE id = (SELECT id FROM public.customers WHERE consent_sms AND consent_email LIMIT 1)`);
  downTo('20261005000022');
  const consent = run('down', '--steps=1');
  assert.notEqual(consent.status, 0);
  assert.match(consent.stderr, /refusing to roll back 0022/);
  assert.equal(run('down', '--steps=1', '--allow-data-loss').status, 0);
  downTo('20261005000010');
  const audit = run('down', '--steps=1');               // 0010 holds audit rows from this suite
  assert.notEqual(audit.status, 0);
  assert.match(audit.stderr, /refusing to roll back 0010/);
  assert.equal(run('down', '--steps=1', '--allow-data-loss').status, 0);   // explicitly accepted
  downTo('20261005000007');
  const outbox = run('down', '--steps=1');
  assert.notEqual(outbox.status, 0);
  assert.match(outbox.stderr, /refusing to roll back 0007/);
});
