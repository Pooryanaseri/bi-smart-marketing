// Migration 0153: «ویترین آنلاین» — a public product page whose «می‌خواهم» becomes an inquiry. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);
const pub = async (sql, params, back = ownerOf(A)) => { await claims({}); try { return await asRole(db, 'app_public_actions', () => q1(sql, params)); } finally { await claims(back); } };
const ip = (s) => createHash('sha256').update(s).digest('hex');

test('off until the owner turns it on; owner only; the page shows price and in-stock, never counts', async () => {
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, "SELECT public.set_storefront(true, NULL)", [], '42501');
  });
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, "SELECT public.set_storefront(true, 'x')", [], '22023');
    const code = (await q1("SELECT public.set_storefront(false, '@negarin_shop') AS c")).c;
    assert.match(code, /^[0-9A-Za-z]{10}$/);
    assert.equal((await pub('SELECT public.storefront_page($1) AS p', [code])).p, null, 'off: no page');
    await q1("SELECT public.set_storefront(true, 'negarin_shop')");
    const p = (await pub('SELECT public.storefront_page($1) AS p', [code])).p;
    assert.equal(p.bale, 'negarin_shop');
    assert.ok(p.products.length > 0);
    assert.ok(p.ref === null || /^[0-9A-Za-z]{10}$/.test(p.ref));
    for (const x of p.products) assert.deepEqual(Object.keys(x).sort(), ['category', 'id', 'in_stock', 'name', 'price']);
    assert.equal((await pub('SELECT public.storefront_page($1) AS p', ['AAAAAAAAAA'])).p, null);
    // the code from the page reaches nothing else
    await claims({});
    await asRole(db, 'app_public_actions', () => expectSqlError(db, 'SELECT count(*) FROM public.storefront_settings', [], '42501'));
    await claims(ownerOf(A));
  });
});

test('«می‌خواهم» becomes an inquiry; a tick is a consent request, not consent; once a day; rate limited; per store', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const code = (await q1('SELECT public.set_storefront(true, NULL) AS c')).c;
    const prod = (await pub('SELECT public.storefront_page($1) AS p', [code])).p.products[0].id;
    const req = (phone, opts = {}) => pub('SELECT public.storefront_request($1, $2, $3, $4, $5, $6) AS s',
      [code, opts.product ?? prod, phone, 'مهمان', opts.consent ?? false, opts.ip ?? null]).then((r) => r.s);
    assert.equal(await req('0912 000 7788', { consent: true, ip: ip('a') }), 'sent');
    const inq = await q1(`SELECT i.channel, i.consent_request, i.product_id, c.consent_sms, c.acquisition_source FROM public.inquiries i
      JOIN public.customers c ON c.id = i.customer_id JOIN public.storefront_requests r ON r.inquiry_id = i.id WHERE c.phone_norm = app.normalize_phone('09120007788')`);
    assert.deepEqual([inq.channel, inq.consent_request, inq.product_id, inq.consent_sms, inq.acquisition_source], ['website', 'pending', prod, false, 'ویترین آنلاین']);
    assert.equal(await req('09120007788', { ip: ip('a') }), 'sent');
    assert.equal(Number((await q1("SELECT count(*) AS n FROM public.storefront_requests")).n), 1, 'same number, same product, same day: one');
    assert.equal(await req('not a phone'), 'invalid');
    const other = await asRole(db, 'none', async () => (await q1('SELECT id FROM public.products WHERE seller_id = $1 LIMIT 1', [B])).id);
    assert.equal(await req('09120007799', { product: other }), 'invalid', 'another store\'s product');
    for (let k = 0; k < 9; k++) assert.equal(await req(`091200080${String(k).padStart(2, '0')}`, { ip: ip('b') }), 'sent');
    assert.equal(await req('09120008099', { ip: ip('b') }), 'sent');
    assert.equal(await req('09120008098', { ip: ip('b') }), 'rate');
    await q1('SELECT public.set_storefront(false, NULL)');
    assert.equal(await req('09120008097'), 'closed');
  });
  await asClaims(db, ownerOf(B), async () => {
    assert.equal(Number((await q1('SELECT count(*) AS n FROM public.storefront_requests WHERE seller_id = $1', [A])).n), 0, 'B sees none of A\'s requests');
  });
});
