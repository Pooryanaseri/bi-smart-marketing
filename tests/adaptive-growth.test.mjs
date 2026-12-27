import { test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf, tenant, clearSuggestions } from './helpers.mjs';
import {
  advocates,
  model,
  pipeline,
  approach,
  acquisitionFirst,
} from '../src/modules/acquisition/adaptive.ts';
import { details } from '../src/modules/hub/data.ts';
import { complement } from '../src/modules/hub/partners.ts';
const a = seedUuid('seller:negarin'),
  b = seedUuid('seller:arian');
async function sandbox(f) {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(a), async () => {
      const one = async (s, p) => (await db.query(s, p)).rows[0];
      const login = (c) => one("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
      const day = (await one('select (now() at time zone app.business_tz())::date::text d')).d;
      await f({ db, one, login, day });
    });
  } finally {
    await db.end();
  }
}
test('An empty history cannot imply a once-only store. Explicit overrides are scoped and reversible', () =>
  sandbox(async ({ db, one, login, day }) => {
    const start = await model(db, '2001-01-01');
    assert.equal(start.mode, 'cold');
    assert.equal(start.thin, true);
    assert.match(approach(start), /اولین/);
    const current = await model(db, day);
    await one(
      "insert into public.hub_rules(growth_mode) values('once') on conflict(seller_id) do update set growth_mode='once'",
    );
    assert.equal((await model(db, day)).mode, 'once');
    await login(ownerOf(b));
    assert.equal((await model(db, day)).manual, null);
    await login(ownerOf(a));
    await one('update public.hub_rules set growth_mode=null');
    assert.deepEqual(await model(db, day), current);
    assert.ok(Array.isArray(await advocates(db, day)));
  }));
test('Business and partner priorities respond to the buying model', () => {
  assert.ok(acquisitionFirst({ mode: 'project' }));
  assert.ok(!acquisitionFirst({ mode: 'frequent' }));
  assert.ok(complement('املاک', 'مبلمان'));
  assert.ok(complement('بیمه', 'فروش خودرو'));
  assert.ok(!complement('طلا', 'طلا'));
});
test('Several same-day invoices are one visit, and a short history stays unclassified', () =>
  sandbox(async ({ db, one }) => {
    const id = (await one('select id from public.customers where erased_at is null limit 1')).id;
    await asRole(db, 'none', () =>
      db.query(
        "insert into public.invoices(seller_id,customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) select $1,$2,gen_random_uuid()::text,'completed',500,500,40,app.day_start('2001-01-01') from generate_series(1,3)",
        [a, id],
      ),
    );
    const m = await model(db, '2001-07-01');
    assert.equal(m.orders, 3);
    assert.equal(m.buyers, 1);
    assert.equal(m.repeats, 0);
    assert.equal(m.gap, null);
    assert.equal(m.mode, 'cold');
  }));
test('Project opportunity survives 30 days, respects consent and date, exits on sale and is not double counted', () =>
  sandbox(async ({ db, one, login, day }) => {
    const rec = async () =>
      (
        await one('select public.record_inquiry($1::jsonb) r', [
          JSON.stringify({ channel: 'in_store', phone: '09122002941', product_text: 'کابینت' }),
        ])
      ).r;
    await rec();
    const lead = await rec();
    await asRole(db, 'none', async () => {
      await clearSuggestions(db);
      await db.query(
        "update public.inquiries set created_at=now()-interval '45 days'+case when id=$2 then interval '1 minute' else interval '0 minutes' end where customer_id=$1",
        [lead.customer_id, lead.inquiry_id],
      );
    });
    await one(
      "insert into public.hub_rules(growth_mode) values('project') on conflict(seller_id) do update set growth_mode='project'",
    );
    await one(
      "insert into public.hub_contacts(inquiry_id,stage,budget,deal,due,decision_on,proposal,occasion_kind) values($1,'ready',1000,900,$2::date+4,$2::date+7,'کابینت','home')",
      [lead.inquiry_id, day],
    );
    const later = (await one('select ($1::date+10)::text d', [day])).d;
    const p = await pipeline(db, day, later);
    assert.equal(p.inPeriod, 900);
    assert.equal((await pipeline(db, day)).inPeriod, null);
    const d = await details(db, day, 1, true);
    const x = d.leads.find((x) => x.id === lead.inquiry_id);
    assert.equal(x.deal, 900);
    assert.equal(x.active, false);
    assert.equal(x.prediction, null);
    assert.equal(x.consent, false);
    await login(ownerOf(b));
    assert.equal(
      (await one('select count(*)::int n from public.hub_contacts where inquiry_id=$1', [lead.inquiry_id])).n,
      0,
    );
    await login(tenant(a));
    assert.equal(
      (await one('select count(*)::int n from public.hub_contacts where inquiry_id=$1', [lead.inquiry_id])).n,
      0,
    );
    const run = async () => {
      await login({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: a });
      await asRole(db, 'app_worker', () => one('select public.generate_suggestions($1::date)', [day]));
      await login(ownerOf(a));
    };
    await run();
    assert.equal(
      (await one('select status from public.inquiries where id=$1', [lead.inquiry_id])).status,
      'open',
    );
    assert.equal(
      (
        await one(
          "select count(*)::int n from public.smart_suggestions where suggestion_type in ('winback','reactivation','second_purchase') and status<>'cancelled'",
        )
      ).n,
      0,
    );
    await asRole(db, 'none', () =>
      db.query(
        "insert into public.invoices(seller_id,customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) values($1,$2,'test-project-82','completed',900,900,100,now()-interval '1 day')",
        [a, lead.customer_id],
      ),
    );
    assert.equal((await pipeline(db, day, later)).inPeriod, null);
    await run();
    assert.equal(
      (await one('select status from public.inquiries where id=$1', [lead.inquiry_id])).status,
      'converted',
    );
  }));
test('Single-order advocacy requires active owner opt-in, a settled sale, consent and intact fraud checks', () =>
  sandbox(async ({ one, day }) => {
    const u = (
      await one(
        "insert into public.customers(code,phone,consent_sms) values('ADAPT-82','09120293814',true) returning id",
      )
    ).id;
    await one(
      'insert into public.referral_programs(seller_id,enabled) values(app.current_seller_id(),true) on conflict(seller_id) do update set enabled=true',
    );
    await one(
      "insert into public.hub_rules(growth_mode) values('once') on conflict(seller_id) do update set growth_mode='once'",
    );
    const sale = (
      await one(
        "insert into public.invoices(customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) values($1,'a82','completed',1000000,1000000,300000,now()-interval '31 days') returning id",
        [u],
      )
    ).id;
    const reasons = async () =>
      (await one('select app.referral_ineligibility(app.current_seller_id(),$1,$2::date) r', [u, day])).r;
    assert.ok((await reasons()).includes('too_few_orders'));
    await one('update public.hub_rules set allow_single=true,single_author=app.current_user_id()');
    assert.ok(!(await reasons()).includes('too_few_orders'));
    await one('update public.customers set consent_sms=false where id=$1', [u]);
    assert.ok((await reasons()).includes('opted_out_or_no_consent'));
    await one('update public.hub_rules set allow_single=false,single_author=null');
    assert.ok((await reasons()).includes('too_few_orders'));
    assert.ok(sale);
  }));
