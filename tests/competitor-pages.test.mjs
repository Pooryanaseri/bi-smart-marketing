// Migration 0104 + the web_page adapter: competitor prices read from the structured data of public product pages on a
// site the owner named. Pure extraction, the fetch rules, and the SQL side. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { extractPagePrice, toToman } from '../src/lib/page-price.mjs';
import { ADAPTERS, fetchPage } from '../scripts/jobs/competitor-checks.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

const LD = (o) => `<html><head><script type="application/ld+json">${JSON.stringify(o)}</script></head><body>قیمت: ۹۹ تومان</body></html>`;

test('price from JSON-LD (Product, @graph, AggregateOffer) or product meta tags; nothing guessed from text', () => {
  assert.deepEqual(extractPagePrice(LD({ '@context': 'https://schema.org', '@type': 'Product', name: 'x',
    offers: { '@type': 'Offer', price: '1250000', priceCurrency: 'IRR', availability: 'https://schema.org/InStock' } })),
  { price: 1250000, currency: 'IRR', availability: 'in_stock', via: 'json-ld' });
  assert.equal(extractPagePrice(LD({ '@graph': [{ '@type': 'WebPage' }, { '@type': 'Product', offers: [{ '@type': 'Offer', price: 450000, priceCurrency: 'IRT', availability: 'OutOfStock' }] }] })).availability, 'out_of_stock');
  assert.equal(extractPagePrice(LD({ '@type': 'Product', offers: { '@type': 'AggregateOffer', lowPrice: '۳۲۰٬۰۰۰' } })).price, 320000);
  const meta = '<meta property="product:price:amount" content="89000"><meta property="product:price:currency" content="IRT">';
  assert.deepEqual(extractPagePrice(meta), { price: 89000, currency: 'IRT', availability: 'unknown', via: 'meta' });
  assert.equal(extractPagePrice('<html><body>قیمت: ۱۲۰٬۰۰۰ تومان</body></html>'), null, 'plain text is not read');
  assert.equal(extractPagePrice('<script type="application/ld+json">{broken</script>'), null);
  assert.equal(toToman(1250000, 'IRR'), 125000);
  assert.equal(toToman(450000, 'IRT'), 450000);
  assert.equal(toToman(450000, null), 450000, 'no currency on the page: toman');
  assert.equal(toToman(4500000, 'IRT', 'IRR'), 450000, 'the connector setting wins');
});

test('only https pages on the named host; no redirects; HTML only; the adapter reports what is missing', async () => {
  const config = { host: 'shop.example.ir' };
  const ok = async () => ({ status: 200, ok: true, headers: { get: (k) => (k === 'content-type' ? 'text/html; charset=utf-8' : null) },
    text: async () => LD({ '@type': 'Product', offers: { '@type': 'Offer', price: 990000, priceCurrency: 'IRR' } }) });
  await assert.rejects(fetchPage('http://shop.example.ir/p/1', config, { fetchImpl: ok }), /https/);
  await assert.rejects(fetchPage('https://evil.example.com/p/1', config, { fetchImpl: ok }), /not on shop.example.ir/);
  await assert.rejects(fetchPage('https://10.0.0.1/p/1', config, { fetchImpl: ok }), /not allowed|not on/);
  const moved = async () => ({ status: 301, ok: false, headers: { get: () => null } });
  await assert.rejects(fetchPage('https://shop.example.ir/p/1', config, { fetchImpl: moved }), /moved/);
  const json = async () => ({ status: 200, ok: true, headers: { get: () => 'application/json' }, text: async () => '{}' });
  await assert.rejects(fetchPage('https://shop.example.ir/p/1', config, { fetchImpl: json }), /not an HTML page/);
  const r = await ADAPTERS.web_page({ source_url: 'https://www.shop.example.ir/p/1', config }, {}, { fetchImpl: ok });
  assert.deepEqual(r, { price: 99000, availability: 'unknown' });
  const bare = async () => ({ status: 200, ok: true, headers: { get: () => 'text/html' }, text: async () => '<p>۱۰۰ تومان</p>' });
  await assert.rejects(ADAPTERS.web_page({ source_url: 'https://shop.example.ir/p/2', config }, {}, { fetchImpl: bare }), /structured data/);
});

test('the owner names a site with a reason; it is on at once; bad addresses and staff are refused', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = (await q1("SELECT public.add_competitor_site('فروشگاه نمونه', 'https://www.Shop.Example.ir/products?x=1', 'صفحه‌های عمومی کالا؛ قوانین سایت را خواندم؛ روزی یک بار') AS r")).r;
    assert.deepEqual(r, { source: 'w_shop_example_ir', host: 'shop.example.ir' });
    const c = await q1("SELECT enabled, adapter, config FROM public.competitor_connectors WHERE source = 'w_shop_example_ir'");
    assert.deepEqual([c.enabled, c.adapter, c.config.host], [true, 'web_page', 'shop.example.ir']);
    await expectSqlError(db, "SELECT public.add_competitor_site('x رقیب', 'localhost', 'صفحه‌های عمومی کالا؛ قوانین سایت را خواندم')", [], '22023');
    await expectSqlError(db, "SELECT public.add_competitor_site('رقیب', 'shop.ir', 'کوتاه')", [], '23514');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, "SELECT public.add_competitor_site('رقیب', 'shop2.ir', 'صفحه‌های عمومی کالا؛ قوانین سایت را خواندم')", [], '42501');
  });
});

test('automated web checks refuse price ranges, competing offers, mixed metadata and unclear currency', async () => {
  const offer = { '@type': 'Offer', price: 110000, priceCurrency: 'IRT' };
  const check = { source_url: 'https://shop.example.ir/a', config: { host: 'shop.example.ir', currency: 'auto' } };
  for (const html of [
    LD([offer,{...offer,price:220000}]),
    LD({'@type':'AggregateOffer',lowPrice:1,highPrice:5,priceCurrency:'IRT'}),
    LD(offer)+'<meta property="product:price:amount" content="12000">',
    LD({...offer,priceCurrency:null}), LD({...offer,priceCurrency:'USD'})
  ]) {
    const fetchImpl = async () => ({status:200,ok:true,headers:{ get:()=> 'text/html' },text:async()=>html});
    await assert.rejects(ADAPTERS.web_page(check,{}, {fetchImpl}), /structured data|واحد قیمت/);
  }
});
