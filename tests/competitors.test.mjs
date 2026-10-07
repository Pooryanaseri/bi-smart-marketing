// Migration 0038: competitor tracking without external access (PDF §17, §20). Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0be', role: 'authenticated', seller_id: seller });
const ATTEST = 'API رسمی منبع بررسی شد؛ قوانین استفاده اجازه می‌دهد؛ بدون دور زدن احراز هویت؛ ۶ درخواست در دقیقه.';
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const r = async (sql, params) => (await q1(sql, params)).r;
const key = () => `test-${randomUUID()}`;
const product = async (where = 'true') => q1(`SELECT id, sku, sale_price, cost_price FROM public.products WHERE ${where} ORDER BY sku LIMIT 1`);
const track = (pid, name = 'رقیب آزمون', source = 'manual', url = null) =>
  r('SELECT public.track_competitor_product($1, $2, $3, $4) AS r', [pid, name, source, url]);
const price = (tid, p, availability = 'in_stock', at = null, origin = 'manual', k = key()) =>
  r('SELECT public.record_competitor_price($1, $2, $3, $4, $5, $6) AS r', [tid, p, availability, at, origin, k]);
const alert = (tid) => q1('SELECT * FROM public.competitor_alerts($1::date) WHERE tracking_id = $2', [SEED_ANCHOR, tid]);
const asWorker = async (seller, fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(seller))]);
  await db.query('SET LOCAL ROLE app_worker');
  try { return await fn(); } finally {
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(seller))]);
  }
};

test('privileges: the queue is the worker\'s; tables are written only through the functions', async () => {
  for (const role of ['authenticated', 'anon']) {
    for (const f of ['public.claim_competitor_checks(integer)', 'public.complete_competitor_check(uuid,boolean,numeric,text,text)']) {
      assert.equal((await q1("SELECT has_function_privilege($1, $2, 'EXECUTE') AS x", [role, f])).x, false, `${role} ${f}`);
    }
  }
  await asClaims(db, ownerOf(A), async () => {
    const p = await product();
    await expectSqlError(db, "INSERT INTO public.competitor_tracking (product_id, competitor_name, source) VALUES ($1, 'x', 'manual')", [p.id], '42501');
    await expectSqlError(db, "UPDATE public.competitor_connectors SET enabled = true", [], '42501');
  });
});

test('tracking: idempotent; https only, no credentials in the URL; only the seller\'s own products', async () => {
  await asClaims(db, tenant(A), async () => {
    const p = await product();
    const t1 = await track(p.id, 'فروشگاه نمونه', 'fixture', 'https://example.test/p/1');
    const t2 = await track(p.id, 'فروشگاه نمونه', 'fixture', 'https://example.test/p/1');
    assert.deepEqual([t1.duplicate, t2.duplicate, t2.tracking_id], [false, true, t1.tracking_id]);
    await expectSqlError(db, 'SELECT public.track_competitor_product($1, $2, $3, $4)', [p.id, 'x', 'fixture', 'http://example.test/p'], '23514');
    await expectSqlError(db, 'SELECT public.track_competitor_product($1, $2, $3, $4)', [p.id, 'x', 'fixture', 'https://user:pass@example.test/p'], '23514');
    await expectSqlError(db, 'SELECT public.track_competitor_product($1, $2, $3, $4)', [p.id, 'x', 'fixture', null], '23514');
    const theirs = (await asRole(db, 'none', () => q1('SELECT id FROM public.products WHERE seller_id = $1 LIMIT 1', [B]))).id;
    await expectSqlError(db, 'SELECT public.track_competitor_product($1, $2, $3, $4)', [theirs, 'x', 'manual', null], 'P0002');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);        // the audit log is the owner's
    assert.ok((await q1("SELECT count(*)::int n FROM public.audit_log WHERE entity = 'competitor_tracking' AND entity_id = $1", [t1.tracking_id])).n >= 1);
  });
});

test('prices: history kept, current becomes last, an older observation never overwrites; members cannot pose as an adapter', async () => {
  await asClaims(db, tenant(A), async () => {
    const p = await product();
    const t = (await track(p.id)).tracking_id;
    const k = key();
    await price(t, 1_000_000, 'in_stock', '2026-09-20T10:00:00Z', 'manual', k);
    assert.equal((await price(t, 1_000_000, 'in_stock', '2026-09-20T10:00:00Z', 'manual', k)).duplicate, true);
    await price(t, 900_000, 'in_stock', '2026-09-25T10:00:00Z', 'csv');
    await price(t, 1_500_000, 'in_stock', '2026-09-22T10:00:00Z');                     // late entry of an older price
    const row = await q1('SELECT last_price, current_price, checked_at FROM public.competitor_tracking WHERE id = $1', [t]);
    assert.deepEqual([Number(row.last_price), Number(row.current_price)], [1_000_000, 900_000]);
    assert.equal((await q1('SELECT count(*)::int n FROM public.competitor_price_observations WHERE tracking_id = $1', [t])).n, 3);
    await expectSqlError(db, 'SELECT public.record_competitor_price($1, 1, $2, NULL, $3, $4)', [t, 'in_stock', 'adapter:fixture', key()], '42501');
    await expectSqlError(db, "SELECT public.record_competitor_price($1, 1, 'in_stock', now() + interval '1 day', 'manual', $2)", [t, key()], '22023');
  });
});

test('alerts: cheaper competitor, margin-aware recommendation, out of stock, significant change, stale; our price never changes', async () => {
  await asClaims(db, tenant(A), async () => {
    const bundled = (await db.query('SELECT DISTINCT antecedent_product_id id FROM public.bundle_candidates($1::date)', [SEED_ANCHOR])).rows.map((x) => x.id);
    const p = await product(bundled.length ? `id <> ALL ('{${bundled.join(',')}}'::uuid[])` : 'true');
    const before = Number(p.sale_price);
    const now = new Date().toISOString();
    // 20% cheaper but still above our cost: the owner reviews the price
    const t1 = (await track(p.id, 'رقیب ارزان')).tracking_id;
    await price(t1, Math.round(before * 0.8), 'in_stock', now);
    let a = await alert(t1);
    assert.deepEqual([a.alert, a.recommendation], ['competitor_lower', 'price_review']);
    assert.equal(Number(a.gap_pct), Math.round(10000 * (before - Math.round(before * 0.8)) / before) / 100);
    // below our cost: matching would lose money on every unit -> a service perk, not a price cut
    const t2 = (await track(p.id, 'رقیب زیر قیمت تمام‌شده')).tracking_id;
    await price(t2, Math.max(1, Number(p.cost_price) - 1000), 'in_stock', now);
    a = await alert(t2);
    assert.deepEqual([a.alert, a.recommendation], ['competitor_lower', 'service_perk']);
    assert.ok(Number(a.margin_if_matched) <= 0);
    // out of stock at the competitor: no action
    const t3 = (await track(p.id, 'رقیب ناموجود')).tracking_id;
    await price(t3, Math.round(before * 0.5), 'out_of_stock', now);
    assert.equal((await alert(t3)).recommendation, 'no_action');
    // a significant change of a competitor above our price: alert, no action
    const t4 = (await track(p.id, 'رقیب گران')).tracking_id;
    await price(t4, Math.round(before * 1.5), 'in_stock', new Date(Date.now() - 3_600_000).toISOString());
    await price(t4, Math.round(before * 1.2), 'in_stock', now);
    a = await alert(t4);
    assert.deepEqual([a.alert, a.recommendation], ['significant_change', 'no_action']);
    // an old observation is stale: refresh it before acting
    const t5 = (await track(p.id, 'رقیب قدیمی')).tracking_id;
    await price(t5, Math.round(before * 0.7), 'in_stock', '2026-08-01T10:00:00Z');
    assert.deepEqual([(await alert(t5)).alert, (await alert(t5)).recommendation], ['stale', 'refresh_price']);
    assert.equal(Number((await q1('SELECT sale_price FROM public.products WHERE id = $1', [p.id])).sale_price), before, 'never an automatic price change');
    // a product with a recommendable bundle gets the bundle route instead of a price cut
    if (bundled.length) {
      const t6 = (await track(bundled[0], 'رقیب باندل')).tracking_id;
      const bp = await q1('SELECT sale_price FROM public.products WHERE id = $1', [bundled[0]]);
      await price(t6, Math.round(Number(bp.sale_price) * 0.85), 'in_stock', now);
      const b6 = await alert(t6);
      if (b6.recommendation !== 'service_perk') assert.equal(b6.recommendation, 'bundle');
    }
  });
});

test('connectors: only the owner turns one on, only with a legal attestation; any member pulls the kill switch', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, "SELECT public.set_competitor_connector('fixture', true, 'ok')", [], '23514');
    await db.query("SELECT public.set_competitor_connector_config('fixture', 'fixture', '{}')");
    await db.query("SELECT public.set_competitor_connector('fixture', true, $1)", [ATTEST]);
    const c = await q1("SELECT enabled, legal_attestation, legal_attested_by FROM public.competitor_connectors WHERE source = 'fixture'");
    assert.deepEqual([c.enabled, c.legal_attestation, c.legal_attested_by], [true, ATTEST, seedUuid('user:negarin:owner')]);
    await expectSqlError(db, "SELECT public.set_competitor_connector('manual', true, $1)", [ATTEST], '23514');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, "SELECT public.set_competitor_connector('fixture', true, $1)", [ATTEST], '42501');
    const p = await product();
    const t = (await track(p.id, 'فروشگاه نمونه', 'fixture', 'https://example.test/p/9')).tracking_id;
    const chk = await r('SELECT public.request_competitor_check($1, $2) AS r', [t, key()]);
    assert.equal(chk.status, 'queued');
    assert.equal((await r('SELECT public.disable_competitor_crawler() AS r')).disabled_connectors, 1);
    assert.equal((await q1('SELECT status FROM public.competitor_checks WHERE id = $1', [chk.check_id])).status, 'skipped');
    await expectSqlError(db, 'SELECT public.request_competitor_check($1, $2)', [t, key()], '55000');
    const m = (await track(p.id)).tracking_id;
    await expectSqlError(db, 'SELECT public.request_competitor_check($1, $2)', [m, key()], '55000');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);        // the audit log is the owner's
    assert.ok((await q1("SELECT count(*)::int n FROM public.audit_log WHERE entity = 'competitor_connector'")).n >= 2, 'on and off are audited');
  });
});

test('queue: rate limit per connector, success records the price, failures back off and open the circuit', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query("SELECT public.set_competitor_connector_config('fixture', 'fixture', '{}')");
    await db.query("SELECT public.set_competitor_connector('fixture', true, $1, 1)", [ATTEST]);
    const [p1, p2] = (await db.query('SELECT id FROM public.products ORDER BY sku LIMIT 2')).rows;
    const t1 = (await track(p1.id, 'فروشگاه نمونه', 'fixture', 'https://example.test/a')).tracking_id;
    const t2 = (await track(p2.id, 'فروشگاه نمونه', 'fixture', 'https://example.test/b')).tracking_id;
    const k = key();
    const c1 = await r('SELECT public.request_competitor_check($1, $2) AS r', [t1, k]);
    assert.equal((await r('SELECT public.request_competitor_check($1, $2) AS r', [t1, k])).duplicate, true);
    assert.equal((await r('SELECT public.request_competitor_check($1, $2) AS r', [t1, key()])).duplicate, true, 'one open check per product');
    await r('SELECT public.request_competitor_check($1, $2) AS r', [t2, key()]);
    await asWorker(A, async () => {
      const claimed = (await db.query('SELECT * FROM public.claim_competitor_checks(10)')).rows;
      assert.equal(claimed.length, 1, 'rate limit 1 per minute');
      assert.equal((await db.query('SELECT * FROM public.claim_competitor_checks(10)')).rows.length, 0);
      const done = await r("SELECT public.complete_competitor_check($1, true, 777000, 'in_stock') AS r", [claimed[0].check_id]);
      assert.equal(done.status, 'done');
      const obs = await asRole(db, 'none', () => q1('SELECT origin, price FROM public.competitor_price_observations WHERE tracking_id = $1', [claimed[0].tracking_id]), 'app_worker');
      assert.deepEqual([obs.origin, Number(obs.price)], ['adapter:fixture', 777000]);
      // failures: backoff, then the circuit opens after 5 consecutive failures
      await asRole(db, 'none', () => db.query("UPDATE public.competitor_connectors SET rate_limit_per_minute = 60 WHERE source = 'fixture'"), 'app_worker');
      const other = (await db.query('SELECT * FROM public.claim_competitor_checks(10)')).rows[0];
      const f1 = await r("SELECT public.complete_competitor_check($1, false, NULL, NULL, 'timeout') AS r", [other.check_id]);
      assert.deepEqual([f1.status, f1.retry_in_minutes], ['queued', 2]);
      assert.equal((await db.query('SELECT * FROM public.claim_competitor_checks(10)')).rows.length, 0, 'not due before the backoff');
      for (let i = 0; i < 4; i++) {
        await asRole(db, 'none', () => db.query("UPDATE public.competitor_checks SET next_attempt_at = now() WHERE id = $1", [other.check_id]), 'app_worker');
        const c = (await db.query('SELECT * FROM public.claim_competitor_checks(10)')).rows[0];
        if (!c) break;
        await r("SELECT public.complete_competitor_check($1, false, NULL, NULL, 'timeout') AS r", [c.check_id]);
      }
      const conn = await asRole(db, 'none', () => q1("SELECT consecutive_failures, circuit_open_until > now() AS open FROM public.competitor_connectors WHERE seller_id = $1 AND source = 'fixture'", [A]), 'app_worker');
      assert.deepEqual([conn.consecutive_failures, conn.open], [5, true]);
      assert.equal((await db.query('SELECT * FROM public.claim_competitor_checks(10)')).rows.length, 0, 'circuit open: nothing is claimed');
    });
    assert.ok(c1.check_id);
  });
});

const API = {
  url_template: 'https://api.example.ir/v1/products/{identifier}/price',
  auth: { type: 'header', name: 'X-Api-Key', secret_env: 'COMPETITOR_EXAMPLE_KEY' },
  price_path: 'data.offers[0].price', availability_path: 'data.offers[0].stock', currency: 'IRR',
};

test('API connector config (0039): validated in SQL, no secret can be stored, owner only, audited', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const err = async (cfg) => (await q1("SELECT app.connector_config_error('http_json', $1::jsonb) AS e", [JSON.stringify(cfg)])).e;
    assert.equal(await err(API), null);
    assert.match(await err({ ...API, url_template: 'http://api.example.ir/{identifier}' }), /https/);
    assert.match(await err({ ...API, url_template: 'https://user:pw@api.example.ir/{identifier}' }), /https/);
    assert.match(await err({ ...API, url_template: 'https://api.example.ir/v1/all' }), /\{identifier\}/);
    assert.match(await err({ ...API, api_key: 'abc' }), /unknown config key "api_key"/);
    assert.match(await err({ ...API, auth: { ...API.auth, value: 'abc' } }), /never the key itself/);
    assert.match(await err({ ...API, auth: { ...API.auth, secret_env: 'DATABASE_URL' } }), /COMPETITOR_/);
    assert.match(await err({ ...API, price_path: 'data;drop' }), /price_path/);
    assert.match(await err({ ...API, timeout_ms: 60000 }), /timeout_ms/);
    await expectSqlError(db, "SELECT public.set_competitor_connector_config('example', 'http_json', $1::jsonb)", [JSON.stringify({ ...API, api_key: 'x' })], '22023');
    // SSRF (0041): the host is a public DNS name, never an address or an internal name
    for (const host of ['127.0.0.1', '169.254.169.254', 'localhost', 'db.internal', 'printer.local', 'metadata', '10.0.0.1:8443']) {
      await expectSqlError(db, "SELECT public.set_competitor_connector_config('example', 'http_json', $1::jsonb)",
        [JSON.stringify({ ...API, url_template: `https://${host}/p/{identifier}` })], '22023');
    }
    // unconfigured, an API connector cannot be turned on
    await expectSqlError(db, "SELECT public.set_competitor_connector('example', true, $1)", [ATTEST], '23514');
    await db.query("SELECT public.set_competitor_connector_config('example', 'http_json', $1::jsonb, 12)", [JSON.stringify(API)]);
    await db.query("SELECT public.set_competitor_connector('example', true, $1)", [ATTEST]);
    let c = await q1("SELECT enabled, adapter, refresh_hours, config FROM public.competitor_connectors WHERE source = 'example'");
    assert.deepEqual([c.enabled, c.adapter, c.refresh_hours, c.config.auth.secret_env], [true, 'http_json', 12, 'COMPETITOR_EXAMPLE_KEY']);
    // a new endpoint is a new legal question: the connector goes off until the owner attests again
    await db.query("SELECT public.set_competitor_connector_config('example', 'http_json', $1::jsonb, 12)", [JSON.stringify({ ...API, url_template: 'https://other.example.ir/p/{identifier}' })]);
    c = await q1("SELECT enabled FROM public.competitor_connectors WHERE source = 'example'");
    assert.equal(c.enabled, false);
    // the same config again keeps it on
    await db.query("SELECT public.set_competitor_connector('example', true, $1)", [ATTEST]);
    await db.query("SELECT public.set_competitor_connector_config('example', 'http_json', $1::jsonb, 12)", [JSON.stringify({ ...API, url_template: 'https://other.example.ir/p/{identifier}' })]);
    assert.equal((await q1("SELECT enabled FROM public.competitor_connectors WHERE source = 'example'")).enabled, true);
    assert.ok((await q1("SELECT count(*)::int n FROM public.audit_log WHERE entity = 'competitor_connector' AND after ? 'config'")).n >= 1, 'config changes are audited');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, "SELECT public.set_competitor_connector_config('example', 'http_json', $1::jsonb)", [JSON.stringify(API)], '42501');
  });
});

test('scheduled checks (0039): offers older than the refresh interval are queued once; the worker gets the adapter config', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query("SELECT public.set_competitor_connector_config('example', 'http_json', $1::jsonb, 6)", [JSON.stringify(API)]);
    await db.query("SELECT public.set_competitor_connector('example', true, $1)", [ATTEST]);
    const [p1, p2] = (await db.query('SELECT id FROM public.products ORDER BY sku LIMIT 2')).rows;
    const old = (await r("SELECT public.track_competitor_product($1, 'فروشگاه API', 'example', NULL, 'ID-1') AS r", [p1.id])).tracking_id;
    const fresh = (await r("SELECT public.track_competitor_product($1, 'فروشگاه API', 'example', NULL, 'ID-2') AS r", [p2.id])).tracking_id;
    await asRole(db, 'none', () => db.query("UPDATE public.competitor_tracking SET checked_at = now() - interval '7 hours' WHERE id = $1; ", [old]));
    await asRole(db, 'none', () => db.query("UPDATE public.competitor_tracking SET checked_at = now() - interval '1 hour' WHERE id = $1", [fresh]));
    await asWorker(A, async () => {
      assert.equal((await r('SELECT public.enqueue_due_competitor_checks() AS r')).queued, 1);
      assert.equal((await r('SELECT public.enqueue_due_competitor_checks() AS r')).queued, 0, 'one open check per offer');
      const c = (await db.query('SELECT * FROM public.claim_competitor_checks(10)')).rows;
      assert.equal(c.length, 1);
      assert.deepEqual([c[0].tracking_id, c[0].adapter, c[0].competitor_product_identifier, c[0].config.price_path], [old, 'http_json', 'ID-1', API.price_path]);
      assert.ok(!JSON.stringify(c[0]).includes('k-'), 'no secret travels through the database');
    });
    for (const role of ['authenticated', 'anon']) {
      assert.equal((await q1("SELECT has_function_privilege($1, 'public.enqueue_due_competitor_checks()', 'EXECUTE') AS x", [role])).x, false);
    }
  });
});

test('isolation: another seller sees none of A\'s tracking, prices or connectors', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const p = await product();
    const t = (await track(p.id)).tracking_id;
    await price(t, 123_000);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    for (const tb of ['competitor_tracking', 'competitor_price_observations', 'competitor_connectors', 'competitor_checks']) {
      assert.equal((await q1(`SELECT count(*)::int n FROM public.${tb} WHERE seller_id = $1`, [A])).n, 0, tb);
    }
    await expectSqlError(db, 'SELECT public.record_competitor_price($1, 1, $2, NULL, $3, $4)', [t, 'in_stock', 'manual', key()], 'P0002');
    assert.equal(await alert(t), undefined);
  });
});
