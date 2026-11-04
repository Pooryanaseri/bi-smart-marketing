// Migration 0100: one question after a purchase, queued for stores that turned it on, sent under the store's rules,
// answered once on a public page by its code; opt-out withdraws SMS consent. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0d4', role: 'authenticated', seller_id: seller });
const NOW = '2026-10-04T07:00:00Z';                       // 10:30 in Tehran: outside quiet hours
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);
const asWorker = async (fn) => { await claims(JOB(A)); const r = await asRole(db, 'app_worker', fn); await claims(ownerOf(A)); return r; };
const pub = (sql, params) => asRole(db, 'app_public_actions', () => q1(sql, params));

/** the store turns the question on; a consenting customer's purchase 3 days before as_of (Tehran date) */
async function setup({ enabled = true } = {}) {
  return asRole(db, 'none', async () => {
    await db.query('UPDATE public.messaging_settings SET feedback_enabled = $2, feedback_after_days = 3, messaging_enabled = true WHERE seller_id = $1', [A, enabled]);
    await db.query('DELETE FROM public.feedback_requests WHERE seller_id = $1', [A]);
    const cu = await q1(`SELECT id FROM public.customers WHERE seller_id = $1 AND consent_sms AND NOT archived_for_marketing
      AND coalesce(phone, '') <> '' AND erased_at IS NULL AND NOT app.in_global_holdout($1, id) ORDER BY id LIMIT 1`, [A]);
    const no = await q1('SELECT id FROM public.customers WHERE seller_id = $1 AND NOT consent_sms ORDER BY id LIMIT 1', [A]);
    for (const [c, n] of [[cu.id, 'FB-1'], [no?.id, 'FB-2']]) {
      if (!c) continue;
      await db.query(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, total_amount, purchased_at)
        VALUES ($1, $2, $3, 'completed', 100000, '2026-09-28T08:00:00Z')`, [A, c, n]);
    }
    return { customer: cu.id, noConsent: no?.id };
  });
}
const queue = (asOf = '2026-10-01') => asWorker(async () => (await q1('SELECT public.queue_feedback_requests($1::date) AS n', [asOf])).n);
const claim = () => asWorker(async () => (await db.query('SELECT * FROM public.claim_feedback_batch(50, $1::timestamptz)', [NOW])).rows);
const report = (id, ok = true, at = NOW) => asWorker(async () => (await q1("SELECT public.report_feedback_send($1, $2, 'test', 'p-1', NULL, $3::timestamptz) AS s", [id, ok, at])).s);

test('queued only when the store turned it on, once per purchase, only for a consenting customer', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const s = await setup({ enabled: false });
    assert.equal(await queue(), 0, 'off: nothing');
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET feedback_enabled = true WHERE seller_id = $1', [A]));
    assert.ok(await queue() >= 1);
    assert.equal(await queue(), 0, 'a rerun adds nothing');
    const mine = await asRole(db, 'none', () => q1('SELECT count(*)::int n FROM public.feedback_requests WHERE customer_id = $1', [s.customer]));
    assert.equal(mine.n, 1);
    if (s.noConsent) {
      assert.equal((await asRole(db, 'none', () => q1('SELECT count(*)::int n FROM public.feedback_requests WHERE customer_id = $1', [s.noConsent]))).n, 0);
    }
  });
});

test('sent with the store\'s name, answered once on the page by its code; the page records nothing by itself', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const s = await setup();
    await queue();
    const batch = await claim();
    const mine = batch.find((b) => b.phone) ?? batch[0];
    assert.match(mine.message, /پوشاک نگارین/);
    assert.match(mine.message, /چقدر راضی/);
    assert.doesNotMatch(mine.message, /[0-9۰-۹]|فقط|مهلت/, 'no number, no deadline (GR-05)');
    // sent just now: the page is open for 30 days from the send, judged by the real clock
    assert.equal(await report(mine.request_id, true, new Date().toISOString()), 'sent');
    const page = (await pub('SELECT public.feedback_page($1) AS p', [mine.code])).p;
    assert.deepEqual([page.answered, page.open], [false, true]);
    assert.equal((await pub("SELECT public.submit_feedback($1, 2, '  دیر رسید  ') AS s", [mine.code])).s, 'saved');
    assert.equal((await pub('SELECT public.submit_feedback($1, 5) AS s', [mine.code])).s, 'answered', 'once');
    for (const [code, score] of [[mine.code, 9], ['short', 3], ['ZZZZZZZZZZ', 3]]) {
      assert.notEqual((await pub('SELECT public.submit_feedback($1, $2) AS s', [code, score])).s, 'saved');
    }
    const r = await asRole(db, 'none', () => q1('SELECT score, comment FROM public.feedback_requests WHERE id = $1', [mine.request_id]));
    assert.deepEqual(r, { score: 2, comment: 'دیر رسید' });
    const sum = (await q1('SELECT public.feedback_summary(3650) AS r')).r;
    assert.equal(sum.answered, 1);
    assert.equal(sum.low[0].score, 2);
    void s;
  });
});

test('late answers are refused; an unsent request has no page', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await setup();
    await queue();
    const [f] = await claim();
    assert.equal((await pub('SELECT public.feedback_page($1) AS p', [f.code])).p, null, 'not sent yet');
    await report(f.request_id);
    assert.equal((await pub("SELECT public.submit_feedback($1, 4, NULL, $2::timestamptz + interval '31 days') AS s", [f.code, NOW])).s, 'expired');
  });
});

test('the opt-out button withdraws SMS consent and drops what is queued for that customer', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const s = await setup();
    await queue();
    const batch = await claim();
    const f = batch[0];
    await report(f.request_id);
    await pub('SELECT public.opt_out_by_feedback($1)', [f.code]);
    const cu = await asRole(db, 'none', () => q1('SELECT c.consent_sms FROM public.customers c JOIN public.feedback_requests r ON r.customer_id = c.id AND r.seller_id = c.seller_id WHERE r.id = $1', [f.request_id]));
    assert.equal(cu.consent_sms, false);
    const ev = await asRole(db, 'none', () => q1(`SELECT source FROM public.consent_events WHERE seller_id = $1 ORDER BY created_at DESC LIMIT 1`, [A]).catch(() => null));
    if (ev) assert.equal(ev.source, 'opt_out_link');
    void s;
  });
});

test('kill switch and quiet hours hold questions; only the worker queues and sends; another store sees none', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await setup();
    await queue();
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET messaging_enabled = false WHERE seller_id = $1', [A]));
    assert.equal((await claim()).length, 0, 'store kill switch');
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]));
    const night = await asWorker(async () => (await db.query("SELECT * FROM public.claim_feedback_batch(50, '2026-10-04T20:00:00Z')")).rows);
    assert.equal(night.length, 0, '23:30 in Tehran: quiet hours');
    await expectSqlError(db, 'SELECT public.queue_feedback_requests($1::date)', ['2026-10-01'], '42501');
    await claims(tenant(A));
    assert.ok((await q1('SELECT count(*)::int n FROM public.feedback_requests')).n >= 1, 'staff reads');
    await expectSqlError(db, "UPDATE public.feedback_requests SET score = 5", [], '42501');
    await claims(ownerOf(B));
    assert.equal((await q1('SELECT count(*)::int n FROM public.feedback_requests')).n, 0);
  });
  for (const fn of ['public.submit_feedback(text,integer,text,timestamptz)', 'public.opt_out_by_feedback(text)', 'public.claim_feedback_batch(integer,timestamptz,integer)']) {
    assert.equal((await q1("SELECT has_function_privilege('authenticated', $1, 'EXECUTE') AS x", [fn])).x, false, fn);
  }
});
