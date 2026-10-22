// Migration 0082: A/B test of a campaign's wording inside the treatment group. Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0e1', role: 'authenticated', seller_id: A };
const MSG_A = 'سلام، مجموعه پاییزه نگارین رسیده است؛ هر وقت فرصت داشتید خوشحال می‌شویم سری بزنید.';
const MSG_B = 'سلام، لباس‌های گرم پاییزی نگارین آماده است؛ هر وقت خواستید، از دیدنتان خوشحال می‌شویم.';
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asWorker = async (fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
  try { return await asRole(db, 'app_worker', fn); } finally {
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
  }
};
const campaign = async (b, a = MSG_A) => (await q1(`INSERT INTO public.campaigns (name, objective, audience, message, message_b, channel, control_group_pct, attribution_window_days)
  VALUES ($1, 'retention', '{"segments":[]}', $2, $3, 'sms', 20, 7) RETURNING id`, [`AB ${randomUUID().slice(0, 6)}`, a, b])).id;
const submit = (id) => asWorker(async () => (await q1("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id])).r);

test('the split: stable, about half and half, independent of the treatment / control draw', async () => {
  // fixed ids: random ones made this statistical check fail about once in 200 runs (a 2.8-sigma threshold)
  const camp = seedUuid('test:message-ab:split-campaign');
  const ids = Array.from({ length: 2000 }, (_, i) => seedUuid(`test:message-ab:split-customer:${i}`));
  const rows = (await db.query(`SELECT app.campaign_variant($1, c) AS v, app.campaign_bucket($1, c) < 20 AS ctl
    FROM unnest($2::uuid[]) c`, [camp, ids])).rows;
  const share = (xs) => xs.filter((r) => r.v === 'b').length / xs.length;
  assert.ok(Math.abs(share(rows) - 0.5) < 0.05, `share b ${share(rows)}`);
  assert.ok(Math.abs(share(rows.filter((r) => r.ctl)) - share(rows.filter((r) => !r.ctl))) < 0.08, 'same split in control and treatment buckets');
  assert.equal((await q1('SELECT app.campaign_variant($1, $2) AS v', [camp, ids[0]])).v, rows[0].v, 'stable');
});

test('the second text: the same checks (GR-05), the same SMS parts, frozen after submission', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const urgent = await campaign('فقط ۲ ساعت مونده!');
    const r1 = await submit(urgent);
    assert.equal(r1.accepted, false);
    assert.ok(r1.reason, 'the fake deadline in text B is refused');
    const long = await campaign(`${MSG_B} ${'متن بلند '.repeat(40)}`);
    assert.deepEqual([(await submit(long)).accepted, (await submit(long)).reason], [false, 'message_b_parts_differ']);
    const ok = await campaign(MSG_B);
    assert.equal((await submit(ok)).accepted, true);
    await asRole(db, 'none', () => db.query("UPDATE public.campaigns SET status = 'approved' WHERE id = $1 AND status = 'pending_approval'", [ok]));
    await expectSqlError(db, 'UPDATE public.campaigns SET message_b = $2 WHERE id = $1', [ok, 'متن دیگر'], '42501');
  });
});

test('end to end: each treated customer gets one text, the outbox sends it; the measurement names a winner only with 95% on both', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]));
    const id = await campaign(MSG_B);
    assert.equal((await submit(id)).accepted, true);
    const asg = (await db.query('SELECT customer_id, group_name, variant FROM public.campaign_assignments WHERE campaign_id = $1', [id])).rows;
    for (const a of asg) {
      if (a.group_name === 'treatment') assert.equal(a.variant, (await q1('SELECT app.campaign_variant($1, $2) AS v', [id, a.customer_id])).v);
      else assert.equal(a.variant, null, `${a.group_name}: no text`);
    }
    const tB = asg.filter((a) => a.variant === 'b'), tA = asg.filter((a) => a.variant === 'a');
    assert.ok(tA.length >= 10 && tB.length >= 10, `${tA.length} / ${tB.length}`);
    await asRole(db, 'none', () => db.query("UPDATE public.campaigns SET status = 'approved' WHERE id = $1 AND status = 'pending_approval'", [id]));
    await asWorker(() => db.query("SELECT app.dispatch_campaign_at($1, '2026-10-04T07:00:00Z')", [id]));
    const logs = (await db.query('SELECT customer_id, variant FROM public.campaign_logs WHERE campaign_id = $1', [id])).rows;
    const byCust = new Map(asg.map((a) => [a.customer_id, a.variant]));
    for (const l of logs) assert.equal(l.variant, byCust.get(l.customer_id));
    const sent = (await asWorker(() => db.query("SELECT * FROM public.claim_outbox_batch(500, '2026-10-04T07:05:00Z', 300)"))).rows.filter((x) => x.campaign_id === id);
    assert.ok(sent.length > 0);
    for (const m of sent) assert.equal(m.message, byCust.get(m.customer_id) === 'b' ? MSG_B : MSG_A);
    // every B customer buys in the window, no A customer does: B wins on conversion and on mean net profit
    for (const c of tB) {
      await db.query(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
        VALUES ($1, $2, 'completed', 900000, 900000, 300000, '2026-10-05T10:00:00Z')`, [c.customer_id, `AB-${randomUUID().slice(0, 8)}`]);
    }
    const m = await asWorker(async () => (await q1("SELECT app.measure_campaign_at($1, '2026-10-12') AS r", [id])).r);
    const v = m.variants;
    assert.deepEqual([v.a.customers, v.b.customers], [tA.length, tB.length]);
    assert.equal(Number(v.b.conversion_rate), 1);
    assert.equal(Number(v.a.conversion_rate), 0);
    assert.equal(Number(v.mean_net_profit_b_minus_a), 300000);
    assert.equal(v.winner, 'b');
    assert.equal(v.b.text, MSG_B);
  });
});
