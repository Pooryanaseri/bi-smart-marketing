// Migration 0087: inquiries (asked about a product, did not buy): recording, consent through the owner,
// conversion, back-in-stock and follow-up messages, report. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
const DISPATCH_AT = `${SEED_ANCHOR}T07:00:00Z`;
const NEW_PRODUCT = seedUuid('test:inquiries:product');
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const admin = (fn) => asRole(db, 'none', fn);
const rec = async (p) => (await q1('SELECT public.record_inquiry($1::jsonb) AS r', [JSON.stringify(p)])).r;
const inquiry = (id) => admin(() => q1('SELECT * FROM public.inquiries WHERE id = $1', [id]));
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);
/** the nightly job, then back to the given member */
async function nightly(back, asOf = SEED_ANCHOR) {
  await claims(JOB(A));
  const r = await asRole(db, 'app_worker', async () => (await q1('SELECT public.generate_suggestions($1::date) AS r', [asOf])).r);
  await claims(back);
  return r;
}
const suggestions = (type) => admin(async () => (await db.query(
  'SELECT * FROM public.smart_suggestions WHERE seller_id = $1 AND suggestion_type = $2', [A, type])).rows);
/** an inquiry dated a number of days before the anchor */
const backdate = (id, days) => admin(() => db.query(
  "UPDATE public.inquiries SET created_at = app.day_start($2::date) - make_interval(days => $3) + interval '12 hours' WHERE id = $1", [id, SEED_ANCHOR, days]));

/** an active product with a margin and stock, and a new one never received (out of stock) */
async function products() {
  return admin(async () => {
    await clearSuggestions(db);
    await db.query(`INSERT INTO public.products (id, seller_id, sku, name, cost_price, sale_price, is_active)
      VALUES ($1, $2, 'INQ-NEW', 'کیف چرم دست‌دوز', 400000, 900000, true)`, [NEW_PRODUCT, A]);
    const inStock = await q1(`SELECT p.id, p.name, p.sale_price, p.cost_price FROM public.products p WHERE p.seller_id = $1 AND p.is_active
      AND p.sale_price > p.cost_price AND (SELECT sum(quantity) FROM public.inventory_events e WHERE e.product_id = p.id) >= 5 ORDER BY p.sku LIMIT 1`, [A]);
    return { inStock, outOfStock: NEW_PRODUCT };
  });
}

test('recording: staff link a mobile to a prospect (consent only as a request), a DM keeps only the username; checks', async () => {
  await asClaims(db, tenant(A), async () => {
    const { inStock } = await products();
    const r = await rec({ channel: 'in_store', product_id: inStock.id, asked: 'price', quoted_price: '۹۰۰٬۰۰۰', outcome: 'thinking',
      phone: '0912 345 6789', name: 'مریم', sms_permission: true });
    assert.deepEqual([r.customer_created, r.consent, r.in_stock], [true, 'pending', true]);
    const c = await admin(() => q1('SELECT code, first_name, phone, consent_sms, acquisition_channel FROM public.customers WHERE id = $1', [r.customer_id]));
    assert.match(c.code,/^INQ-[a-f0-9]{32}$/);
    assert.deepEqual(c, { code: c.code, first_name: 'مریم', phone: '09123456789', consent_sms: false, acquisition_channel: 'offline' });
    const i = await inquiry(r.inquiry_id);
    assert.deepEqual([i.quoted_price, i.status, i.consent_request, i.asked], ['900000', 'open', 'pending', 'price']);
    // the same mobile again: the same person
    const r2 = await rec({ channel: 'instagram_dm', product_text: 'مانتو لینن سبز', phone: '+989123456789' });
    assert.deepEqual([r2.customer_id, r2.customer_created], [r.customer_id, false]);
    // a DM without a mobile: no customer, only the username
    const r3 = await rec({ channel: 'instagram_dm', product_text: 'شال حریر', handle: '@Shop.Lover_1', outcome: 'too_expensive' });
    assert.equal(r3.customer_id, null);
    assert.equal((await inquiry(r3.inquiry_id)).contact_handle, 'shop.lover_1');
    for (const [p, why] of [[{ channel: 'fax', product_text: 'x' }, 'channel'], [{ channel: 'in_store' }, 'no product'],
      [{ channel: 'in_store', product_text: 'x', phone: '021-1234' }, 'landline'], [{ channel: 'in_store', product_text: 'x', handle: 'bad handle!' }, 'handle'],
      [{ channel: 'in_store', product_id: seedUuid('test:none') }, 'unknown product'], [{ channel: 'in_store', product_text: 'x', outcome: 'maybe' }, 'outcome']]) {
      await expectSqlError(db, 'SELECT public.record_inquiry($1::jsonb)', [JSON.stringify(p)], why === 'outcome' ? '23514' : '22023');
    }
    await expectSqlError(db, "INSERT INTO public.inquiries (channel, product_text) VALUES ('in_store', 'x')", [], '42501');
    // the owner alone confirms the permission; staff cannot
    await expectSqlError(db, 'SELECT public.confirm_inquiry_consent($1, true)', [r.inquiry_id], '42501');
    await claims(ownerOf(A));
    assert.equal((await q1('SELECT public.confirm_inquiry_consent($1, true) AS s', [r.inquiry_id])).s, 'confirmed');
    assert.equal((await admin(() => q1('SELECT consent_sms FROM public.customers WHERE id = $1', [r.customer_id]))).consent_sms, true);
    await expectSqlError(db, 'SELECT public.confirm_inquiry_consent($1, true)', [r.inquiry_id], 'P0002');
    // the owner's own record grants at once
    const r4 = await rec({ channel: 'in_store', product_text: 'کمربند', phone: '09350001111', sms_permission: true });
    assert.equal(r4.consent, 'confirmed');
    // the audit trail has no names, usernames or notes
    const aud = await admin(() => q1("SELECT after FROM public.audit_log WHERE seller_id = $1 AND entity = 'inquiry' ORDER BY seq DESC LIMIT 1", [A]));
    assert.ok(!('contact_handle' in aud.after) && !('note' in aud.after));
  });
  await asClaims(db, tenant(B), async () => {
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.inquiries')).n, 0, 'another store sees nothing');
  });
});

test('nightly: converted by a purchase within 14 days, closed after 30, usernames and notes cleared after 90', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { inStock } = await products();
    const bought = await rec({ channel: 'in_store', product_id: inStock.id, phone: '09121110000' });
    const stale = await rec({ channel: 'instagram_dm', product_text: 'کت', handle: 'old.lead', note: 'گفت هفته بعد' });
    const old = await rec({ channel: 'instagram_dm', product_text: 'کت', handle: 'older.lead', note: 'یادداشت' });
    await backdate(bought.inquiry_id, 5);
    await backdate(stale.inquiry_id, 40);
    await backdate(old.inquiry_id, 100);
    const inv = (await admin(() => q1(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'INQ-BUY-1', 'completed', $3, $3, 1, app.day_start($4::date) - interval '2 days') RETURNING id`, [A, bought.customer_id, inStock.sale_price, SEED_ANCHOR]))).id;
    await admin(() => db.query(`INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, cost_price, net_profit)
      VALUES ($1, $2, $3, 1, $4, $5, 1)`, [A, inv, inStock.id, inStock.sale_price, inStock.cost_price]));
    await nightly(ownerOf(A));
    const b = await inquiry(bought.inquiry_id);
    assert.deepEqual([b.status, b.converted_invoice_id, b.bought_asked_product], ['converted', inv, true]);
    assert.deepEqual([(await inquiry(stale.inquiry_id)).status, (await inquiry(stale.inquiry_id)).contact_handle], ['closed', 'old.lead']);
    const o = await inquiry(old.inquiry_id);
    assert.deepEqual([o.status, o.contact_handle, o.note], ['closed', null, null]);
  });
});

test('back in stock: a message once the product asked about is in stock again; follow-up 2-7 days later; never for too expensive or without consent', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { inStock, outOfStock } = await products();
    const wait = await rec({ channel: 'in_store', product_id: outOfStock, outcome: 'out_of_stock', phone: '09122220000', sms_permission: true });
    assert.equal(wait.in_stock, false);
    const think = await rec({ channel: 'instagram_dm', product_id: inStock.id, outcome: 'thinking', phone: '09123330000', sms_permission: true });
    const pricey = await rec({ channel: 'in_store', product_id: inStock.id, outcome: 'too_expensive', phone: '09124440000', sms_permission: true });
    const noConsent = await rec({ channel: 'in_store', product_id: inStock.id, outcome: 'thinking', phone: '09125550000' });
    for (const r of [wait, think, pricey, noConsent]) await backdate(r.inquiry_id, 3);
    // still out of stock: nothing yet for it
    await nightly(ownerOf(A));
    assert.equal((await suggestions('back_in_stock')).length, 0);
    const f = await suggestions('inquiry_followup');
    assert.deepEqual(f.map((s) => s.customer_id), [think.customer_id], 'only the consenting customer still thinking');
    assert.deepEqual([f[0].reason_code, f[0].recommended_incentive, f[0].reason_metadata_json.inquiry.id], ['inquiry_open', 'none', think.inquiry_id]);
    const m = f[0].reason_metadata_json;
    assert.equal(Number(f[0].expected_net_profit),
      Math.round((Number(m.uplift.used_uplift_pp) / 100) * (Number(inStock.sale_price) - Number(inStock.cost_price))) - Number(m.message_cost));
    assert.equal(m.uplift.objective, 'inquiry_conversion');
    // the product arrives: back in stock, once
    await admin(() => db.query(`INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, source)
      VALUES ($1, $2, 'receipt', 6, app.day_start($3::date) - interval '1 day', 'manual')`, [A, outOfStock, SEED_ANCHOR]));
    await nightly(ownerOf(A), '2026-10-02');
    const b = await suggestions('back_in_stock');
    assert.deepEqual(b.map((s) => [s.customer_id, s.product_id, s.reason_code]), [[wait.customer_id, outOfStock, 'inquiry_back_in_stock']]);
    assert.equal(b[0].reason_metadata_json.inquiry.on_hand_now, 6);
    await admin(() => db.query("UPDATE public.smart_suggestions SET status = 'executed', executed_at = now() WHERE seller_id = $1 AND suggestion_type IN ('back_in_stock', 'inquiry_followup')", [A]));
    await nightly(ownerOf(A), '2026-10-03');
    assert.equal((await suggestions('back_in_stock')).length, 1, 'once per inquiry');
    assert.equal((await suggestions('inquiry_followup')).length, 1);
  });
});

test('execution: an inquiry_conversion campaign per product, a factual message without number or deadline', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { inStock } = await products();
    const r = await rec({ channel: 'instagram_dm', product_id: inStock.id, outcome: 'thinking', phone: '09126660000', sms_permission: true });
    await backdate(r.inquiry_id, 3);
    await nightly(ownerOf(A));
    await claims(JOB(A));
    const ex = await asRole(db, 'app_worker', async () => (await q1('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT])).r);
    assert.ok(ex.campaigns_created > 0);
    const c = await admin(() => q1(`SELECT DISTINCT c.objective, c.message, c.incentive_type, c.control_group_pct FROM public.campaigns c
      JOIN public.smart_suggestions s ON s.seller_id = c.seller_id AND s.campaign_id = c.id WHERE s.seller_id = $1 AND s.suggestion_type = 'inquiry_followup'`, [A]));
    assert.deepEqual([c.objective, c.incentive_type, c.control_group_pct], ['inquiry_conversion', 'none', 20]);
    assert.ok(c.message.includes(inStock.name));
    assert.doesNotMatch(c.message.replace(inStock.name, ''), /[0-9۰-۹]/, 'GR-05: no number, no deadline');
    assert.deepEqual(await admin(async () => (await q1('SELECT app.message_claims($1) AS r', [c.message])).r), []);
  });
});

test('report: conversion per channel and outcome, lost demand and price objections per product', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { inStock, outOfStock } = await products();
    const ids = [];
    ids.push((await rec({ channel: 'in_store', product_id: outOfStock, outcome: 'out_of_stock' })).inquiry_id);
    ids.push((await rec({ channel: 'instagram_dm', product_id: outOfStock, outcome: 'out_of_stock' })).inquiry_id);
    ids.push((await rec({ channel: 'instagram_dm', product_id: inStock.id, outcome: 'too_expensive', quoted_price: 950000 })).inquiry_id);
    ids.push((await rec({ channel: 'in_store', product_id: inStock.id, outcome: 'bought' })).inquiry_id);
    for (const id of ids) await backdate(id, 16);
    const r = (await q1('SELECT public.inquiry_report($1::date, 30) AS r', [SEED_ANCHOR])).r;
    assert.deepEqual([r.inquiries, r.converted,r.declared,r.eligible,r.mature], [4, 0,1,0,4]);
    const by = (d, k) => r.by.find((x) => x.dimension === d && x.key === k);
    assert.deepEqual([by('channel', 'in_store').inquiries, by('channel', 'in_store').converted], [0, 0]);
    assert.equal(by('outcome', 'out_of_stock').rate, null);
    const lost = r.products.find((p) => p.product_id === outOfStock);
    assert.deepEqual([lost.asked, lost.out_of_stock], [2, 2]);
    const priced = r.products.find((p) => p.product_id === inStock.id);
    assert.deepEqual([priced.too_expensive, Number(priced.avg_quoted)], [1, 950000]);
  });
});

test('audit: retry, identity, acquisition source and one buyer across two mature inquiries', async () => {
  await asClaims(db,ownerOf(A),async()=>{
    const entry={entry_key:seedUuid('audit-entry'),channel:'in_store',product_text:'پلاک',name:'آزمایشی',handle:'shop.test',source:'اینستاگرام',need:'هدیه'};
    const a=await rec(entry);
    assert.equal((await rec(entry)).inquiry_id,a.inquiry_id);
    const saved=await inquiry(a.inquiry_id);
    assert.equal(saved.contact_label,entry.name);
    assert.equal(saved.intake.need,entry.need);
    await backdate(a.inquiry_id,2);
    const contact={...entry,entry_key:null,phone:'09121112123'};
    const b=await rec(contact), c=await rec(contact);
    assert.equal(b.customer_id,c.customer_id);
    assert.equal((await q1('select acquisition_channel from customers where id=$1',[b.customer_id])).acquisition_channel,'instagram');
    for(const i of [b,c])await backdate(i.inquiry_id,20);
    const invoice=offset=>admin(()=>db.query(`insert into public.invoices(seller_id,customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at)
      select seller_id,customer_id,$2,'completed',50000,50000,100,created_at+$3::interval from public.inquiries where id=$1`,[b.inquiry_id,'AUD'+offset,offset]));
    const report=async()=>(await q1('select public.inquiry_report($1::date,30) r',[SEED_ANCHOR])).r;
    await invoice('-30 minutes');
    await nightly(ownerOf(A));
    assert.equal((await inquiry(c.inquiry_id)).status,'open');
    assert.equal((await report()).converted,0);
    await invoice('15 days');
    assert.equal((await report()).converted,0);
    await invoice('1 day');
    const r=await report();
    assert.deepEqual([r.inquiries,r.eligible,r.converted,r.buyers,r.orders],[3,2,1,1,1]);
    // Four identified requests and six anonymous ones. Only one valid receipt within the window.
    for (let k=0;k<8;k++){
      const request=await rec({...contact,phone:k<2?contact.phone:null});
      await backdate(request.inquiry_id,20);
    }
    await nightly(ownerOf(A));
    assert.equal(+(await q1("select count(*) n from inquiries where status='converted' and customer_id=$1",[b.customer_id])).n,1);
    const coverage=await report();
    assert.deepEqual([coverage.mature,coverage.eligible,coverage.converted],[10,4,1]);
    const attributed=await q1(`select count(*) filter(where x.conv) conversions,count(*) filter(where x.mature and i.customer_id is not null) linked
      from app.inquiry_matches(app.day_start($1::date-30),app.day_start($1::date)) x join public.inquiries i on i.id=x.request_id`,[SEED_ANCHOR]);
    assert.deepEqual([+attributed.linked,+attributed.conversions],[4,1]);
  });
});

test('assigned follow-up stays visible beyond 200 anonymous entries, preserves offline time and excludes anonymous opportunities',async()=>{
  const {inquiryPage,followUpTeam}=await import('../src/modules/inquiries/index.ts');
  const owner=ownerOf(A);
  await asClaims(db,owner,async()=>{
    assert.ok((await followUpTeam(db)).some(x=>x.person===owner.sub));
    const at=new Date(Date.now()-86400000);
    const first=await rec({channel:'instagram_dm',handle:'example_shop',product_text:'کیف',responsible:owner.sub,captured_at:at.toISOString()});
    const saved=await inquiry(first.inquiry_id);
    assert.equal(+saved.created_at,+at);
    assert.equal(saved.responsible_id,owner.sub);
    await admin(()=>db.query(`insert into public.inquiries(seller_id,created_by,channel,product_text,asked,outcome,status)
      select $1,$2,'in_store','کفش','price','too_expensive','open' from generate_series(1,205)`,[A,owner.sub]));
    const personal=await inquiryPage(db,'manual',1,true);
    assert.equal(personal.rows[0].id,first.inquiry_id);
    assert.equal((await inquiryPage(db,'manual')).total,1);
    assert.equal((await inquiryPage(db,'history',5)).rows.length,6);
    const r=await q1("select public.inquiry_report((now() at time zone app.business_tz())::date+1,90) r");
    assert.equal(r.r.recoverable,1);
    await db.query('select public.update_inquiry($1,null,true)',[first.inquiry_id]);
    assert.equal((await inquiryPage(db,'manual',1,true)).total,0);
    await expectSqlError(db,"select public.record_inquiry($1)",[{channel:'in_store',product_text:'مورد',responsible:ownerOf(B).sub}],'22023');
  });
});
