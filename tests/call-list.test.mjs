import { getCalls, getCallList } from '../src/modules/calls/index.ts';
// Migration 0131: «۵ تماس امروز» — late regulars who agreed to marketing, with evidence; one tap records the call,
// and the customer leaves the list for 14 days. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const AS_OF = '2026-10-01';
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const list = async () => (await db.query('SELECT * FROM public.call_list($1::date, 5)', [AS_OF])).rows;

test('five late regulars, ranked, each with its evidence, only with marketing consent', async () => {
  await asClaims(db, tenant(A), async () => {
    const rows = await list();
    assert.ok(rows.length > 0 && rows.length <= 5);
    for (const r of rows) {
      assert.ok(r.orders >= 2 && r.days_since > 1.5 * r.usual_days, `${r.name}: late regular`);
      assert.ok(r.phone && Number(r.year_spend) > 0);
    }
    assert.ok(Number(rows[0].score) >= Number(rows.at(-1).score), 'ranked');
    const ids = rows.map((r) => r.customer_id);
    const c = await asRole(db, 'none', async () => (await db.query(
      'SELECT bool_and(marketing_consent AND NOT archived_for_marketing) AS ok FROM public.customers WHERE id = ANY($1)', [ids])).rows[0].ok);
    assert.equal(c, true);
  });
});

test('a recorded call takes the customer off the list; a second tap the same day adds nothing; staff may record', async () => {
  await asClaims(db, tenant(A), async () => {
    const [first] = await list();
    const key = `call:${first.customer_id}:${AS_OF}`;
    await db.query("SELECT public.record_call($1, 'will_buy', NULL, $2)", [first.customer_id, key]);
    await db.query("SELECT public.record_call($1, 'no_answer', NULL, $2)", [first.customer_id, key]);
    assert.equal((await db.query('SELECT count(*)::int n FROM public.call_logs WHERE customer_id = $1', [first.customer_id])).rows[0].n, 1);
    assert.ok(!(await list()).some((r) => r.customer_id === first.customer_id), 'off the list for 14 days');
    const r = (await db.query('SELECT public.call_results(30) AS r')).rows[0].r;
    assert.equal(r.calls, 1);
    assert.equal(r.reached, 1);
    await expectSqlError(db, "SELECT public.record_call($1, 'bribe', NULL, 'call:x:yyyyyyyy')", [first.customer_id], '22023');
  });
});

test('another store\'s customer cannot be recorded', async () => {
  const b = (await db.query("SELECT id FROM public.customers WHERE seller_id = $1 LIMIT 1", [seedUuid('seller:arian')])).rows[0];
  await asClaims(db, ownerOf(A), () => expectSqlError(db, "SELECT public.record_call($1, 'reached', NULL, 'call:cross:tenant')", [b.id], 'P0002'));
});

test('personal follow-up keeps its ranking and shows sent and queued campaign history independently', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const before = await list();
    const customer = before[0].customer_id;
    const sentAt = await asRole(db, 'none', async () => {
      const campaign = (await db.query(`INSERT INTO public.campaigns
        (seller_id, name, objective, audience, message, channel, control_group_pct, attribution_window_days)
        VALUES ($1, 'آزمون پیگیری', 'winback', '{"segments":["At Risk"]}', 'سلام، مجموعه جدید رسیده است.', 'sms', 20, 7)
        RETURNING id`, [A])).rows[0].id;
      await db.query(`INSERT INTO public.call_logs (seller_id, customer_id, outcome, called_at, idempotency_key)
        VALUES ($1, $2, 'messaged', '2026-09-01T08:00Z', 'followup-personal')`, [A, customer]);
      await db.query(`INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, queued_at, idempotency_key)
        VALUES ($1, $2, $3, 'queued', now(), 'followup-queued')`, [A, campaign, customer]);
      return (await db.query(`INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, queued_at, sent_at, idempotency_key)
        VALUES ($1, $2, $3, 'sent', now(), now(), 'followup-sent') RETURNING sent_at`, [A, campaign, customer])).rows[0].sent_at;
    });
    const current = await getCalls(db, AS_OF);
    assert.deepEqual(current.list.map(c => c.customer_id), before.map(c => c.customer_id));
    const history = current.list[0].history;
    assert.equal(history.pending_campaign, true);
    assert.ok(!current.ready.some(c => c.customer_id === customer));
    const eligible = await getCallList(db, AS_OF, { limits: {} }, []);
    assert.ok(!eligible.some(c => c.customer_id === customer));
    assert.equal(history.last_sent_at.toISOString(), sentAt.toISOString());
    assert.equal(history.last_personal_at.toISOString(), '2026-09-01T08:00:00.000Z');
    assert.deepEqual(current.results, (await db.query('SELECT public.call_results(30) AS r')).rows[0].r);
  });
});

test('email alone never authorizes an SMS, even from a stale list', async () => {
  await asClaims(db,ownerOf(A),async()=>{
    const id=(await list())[0].customer_id;
    await db.query("SELECT public.set_channel_consent($1,'email',true,'ثبت آزمایشی رضایت ایمیل')",[id]);
    await db.query("SELECT public.set_channel_consent($1,'sms',false,'لغو پیامک')",[id]);
    assert.ok(!(await list()).some(x=>x.customer_id===id));
    const { recordCall }=await import('../src/modules/calls/index.ts');
    await assert.rejects(recordCall(db,id,'messaged',AS_OF),/اجازه پیامک/);
  });
});
