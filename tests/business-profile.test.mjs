// Migration 0093 + src/lib/business-profile.mjs: the owner's answers, the industry preset written into the settings with
// its evidence, the menu and the message wording for the kind of store. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';
import { foldedPages, parseProfileForm } from '../src/lib/business-profile.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const apply = async (profile, preset) => (await q1('SELECT public.apply_business_profile($1::jsonb, $2) AS r', [JSON.stringify(profile), preset])).r;
const GROCERY = { industry_key: 'grocery', sales_channels: ['in_store', 'phone'], purchase_cycle: 'weekly', has_inventory: true, customer_type: 'consumer', seasonal: false };

test('the preset is written into the settings, every change returned as evidence and audited', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = await apply(GROCERY, true);
    assert.equal(r.profile.industry_key, 'grocery');
    const s = await q1('SELECT r_recent_days, r_at_risk_days, r_churned_days, rfm_window_days, f_high, dead_stock_days, restock_cover_days, mb_window_days FROM public.analytics_settings');
    assert.deepEqual(s, { r_recent_days: 14, r_at_risk_days: 30, r_churned_days: 60, rfm_window_days: 180, f_high: 12, dead_stock_days: 21, restock_cover_days: 7, mb_window_days: 90 });
    const churned = r.changes.find((c) => c.param === 'r_churned_days');
    assert.deepEqual(churned, { param: 'r_churned_days', from: 180, to: 60 }, 'from the column default');
    const audited = await asRole(db, 'none', async () => (await q1(`SELECT count(*)::int n FROM public.audit_log
      WHERE seller_id = $1 AND entity IN ('analytics_settings', 'business_profiles') AND created_at >= now() - interval '1 minute'`, [A])).n);
    assert.ok(audited >= 2, 'profile and settings changes are in the audit log');
    // applied again: nothing left to change
    assert.deepEqual((await apply(GROCERY, true)).changes, []);
    // saved without the preset: the settings stay as the owner has them
    const again = await apply({ ...GROCERY, industry_key: 'electronics', purchase_cycle: 'yearly' }, false);
    assert.deepEqual(again.changes, []);
    assert.equal((await q1('SELECT r_churned_days FROM public.analytics_settings')).r_churned_days, 60);
  });
});

test('a store without stock keeps its stock thresholds; the cycle defaults from the industry', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = await apply({ industry_key: 'electronics', has_inventory: false }, true);
    assert.equal(r.profile.purchase_cycle, 'yearly');
    assert.ok(!r.changes.some((c) => ['dead_stock_days', 'velocity_window_days', 'restock_cover_days'].includes(c.param)));
    const s = await q1('SELECT r_churned_days, dead_stock_days, rfm_window_days FROM public.analytics_settings');
    assert.deepEqual(s, { r_churned_days: 730, dead_stock_days: 90, rfm_window_days: 1095 });
  });
});

test('every preset satisfies the settings constraints', async () => {
  await asClaims(db, ownerOf(A), async () => {
    for (const industry of ['fashion', 'grocery', 'beauty', 'electronics', 'cafe', 'wholesale', 'other']) {
      for (const cycle of ['weekly', 'monthly', 'quarterly', 'half_yearly', 'yearly']) {
        await apply({ industry_key: industry, purchase_cycle: cycle }, true);
      }
    }
  });
});

test('only the owner sets the profile; staff reads it; another store sees nothing; bad answers are refused', async () => {
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, 'SELECT public.apply_business_profile($1::jsonb, true)', [JSON.stringify(GROCERY)], '42501');
  });
  await asClaims(db, ownerOf(A), async () => {
    await apply(GROCERY, false);
    await expectSqlError(db, "UPDATE public.business_profiles SET industry_key = 'cafe'", [], '42501');
    await expectSqlError(db, 'SELECT public.apply_business_profile($1::jsonb, false)', [JSON.stringify({ ...GROCERY, industry_key: 'casino' })], '23514');
    await expectSqlError(db, 'SELECT public.apply_business_profile($1::jsonb, false)', [JSON.stringify({ ...GROCERY, sales_channels: ['tv'] })], '23514');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    assert.equal((await q1('SELECT industry_key FROM public.business_profiles')).industry_key, 'grocery');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal((await q1('SELECT count(*)::int n FROM public.business_profiles')).n, 0);
  });
});

test('messages follow the kind of store: industry wording, a formal greeting for businesses; no profile, no change', async () => {
  const msg = (type, product = null) => q1("SELECT app.suggestion_message($1, 0, 'فروشگاه نمونه', $2) AS m", [type, product]).then((r) => r.m);
  await asClaims(db, ownerOf(A), async () => {
    const base = await msg('replenishment', 'برنج');
    assert.equal(base, (await q1("SELECT app.suggestion_message_base('replenishment', 0, 'فروشگاه نمونه', 'برنج') AS m")).m);
    await apply(GROCERY, false);
    assert.match(await msg('replenishment', 'برنج'), /وقت تهیه دوباره برنج/);
    await apply({ ...GROCERY, industry_key: 'wholesale', customer_type: 'business' }, false);
    const w = await msg('welcome');
    assert.ok(w.startsWith('همکار گرامی، به جمع مشتریان'), w);
    for (const type of ['winback', 'vip_care', 'welcome', 'replenishment', 'cross_sell']) {
      assert.doesNotMatch(await msg(type, 'برنج') ?? '', /[0-9۰-۹]|فقط|تا پایان|فرصت محدود/, `${type}: no number, no deadline (GR-05)`);
    }
  });
});

test('menu: pages a store rarely needs fold away, each with its reason; nothing disappears', () => {
  assert.deepEqual(foldedPages(null).map((f) => f.href), ['/carts', '/models']);
  const shop = { industry_key: 'fashion', sales_channels: ['website', 'social'], purchase_cycle: 'quarterly', customer_type: 'consumer', seasonal: true };
  assert.deepEqual(foldedPages(shop).map((f) => f.href), ['/models'], 'a web shop sees its unfinished carts');
  const tv = { ...shop, industry_key: 'electronics', sales_channels: ['in_store'], purchase_cycle: 'yearly' };
  assert.deepEqual(foldedPages(tv).map((f) => f.href), ['/carts', '/models', '/replenishment']);
  const wholesale = { industry_key: 'wholesale', sales_channels: ['wholesale'], purchase_cycle: 'monthly', customer_type: 'business', seasonal: false };
  assert.deepEqual(foldedPages(wholesale).map((f) => f.href), ['/carts', '/models', '/calendar', '/competitors']);
  assert.ok(foldedPages(wholesale).every((f) => f.why.length > 0));
});

test('the onboarding form: Persian digits and separators, a default cycle, bad answers named', () => {
  const form = (o) => parseProfileForm((k) => (Array.isArray(o[k]) ? o[k][0] : o[k]) ?? null, (k) => [].concat(o[k] ?? []));
  const r = form({ industry: 'cafe', channels: ['in_store', 'in_store', 'social'], avgTicket: '۲۵۰٬۰۰۰', hasInventory: 'on' });
  assert.deepEqual(r.profile, { industry_key: 'cafe', purchase_cycle: 'weekly', sales_channels: ['in_store', 'social'], customer_type: 'consumer', avg_ticket: 250000, has_inventory: true, seasonal: false });
  assert.equal(form({ industry: 'casino' }).error, 'industry');
  assert.equal(form({ industry: 'cafe', channels: ['tv'] }).error, 'channels');
  assert.equal(form({ industry: 'cafe', avgTicket: '-5' }).error, 'avgTicket');
  assert.equal(form({ industry: 'cafe', avgTicket: '1'.repeat(15) }).error, 'avgTicket');
  assert.equal(form({ industry: 'cafe', cycle: 'daily' }).error, 'cycle');
});
