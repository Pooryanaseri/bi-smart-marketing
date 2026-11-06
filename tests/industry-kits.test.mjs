// Migration 0157 + src/lib/industry-kits.mjs: every kind of store the signup offers is one the database accepts, with
// the same default cycle on both sides, tools that exist, nothing it features folded away, and honest wording.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, ownerOf } from './helpers.mjs';
import { INDUSTRY_GROUPS, KITS, industryOptions, starterProfile, suggestedCategories, vocabOf } from '../src/lib/industry-kits.mjs';
import { foldedPages } from '../src/lib/business-profile.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const page = (href) => existsSync(new URL(`../app${href === '/' ? '' : href}/page.tsx`, import.meta.url));

test('every kind: a known group, three first steps and tools that are real pages, honest wording', () => {
  assert.ok(Object.keys(KITS).length >= 20, 'more kinds than the first seven');
  for (const [key, k] of Object.entries(KITS)) {
    assert.ok(INDUSTRY_GROUPS.includes(k.group), `${key}: group`);
    assert.ok(k.icon && k.hint && k.label.length <= 22, `${key}: a short title, an icon and a one-line description`);
    assert.equal(k.tips.length, 3, `${key}: three first steps`);
    for (const href of [...k.featured, ...(k.fold ?? []), ...k.tips.map((t) => t.href)]) assert.ok(page(href), `${key}: ${href} is a page`);
    assert.ok(!k.featured.some((h) => (k.fold ?? []).includes(h)), `${key}: never features and folds one tool`);
    for (const t of k.tips) assert.doesNotMatch(t.text, /فقط|تا پایان|فرصت محدود|عجله|[0-9۰-۹]/, `${key}: no urgency, no invented number (GR-05)`);
  }
  assert.equal(industryOptions().flatMap((g) => g.options).length, Object.keys(KITS).length, 'the signup lists every kind once');
});

test('the menu: a tool the kind features is never folded; its own words for products and customers', () => {
  for (const [key, k] of Object.entries(KITS)) {
    for (const cycle of ['weekly', 'yearly']) {
      for (const channels of [[], ['website']]) {
        const folded = foldedPages({ industry_key: key, sales_channels: channels, purchase_cycle: cycle, customer_type: 'business', seasonal: false }).map((f) => f.href);
        assert.ok(!k.featured.some((h) => folded.includes(h)), `${key}/${cycle}: featured stays in view`);
      }
    }
  }
  assert.deepEqual(vocabOf('cafe'), { items: 'منو', customers: 'مهمانان' });
  assert.deepEqual(vocabOf('salon').items, 'خدمات');
  assert.deepEqual(vocabOf(null), { items: 'کالاها', customers: 'مشتریان' });
  assert.deepEqual(suggestedCategories('fresh', ['میوه', ' مرغ ']), ['سبزی و صیفی', 'گوشت قرمز', 'ماهی', 'تخم‌مرغ']);
  assert.deepEqual(suggestedCategories('nope', []), []);
});

test('every kind is accepted by the database, with the same default cycle and a valid preset', async () => {
  await asClaims(db, ownerOf(A), async () => {
    for (const key of Object.keys(KITS)) {
      assert.equal((await q1('SELECT app.industry_default_cycle($1) AS c', [key])).c, KITS[key].cycle, `${key}: same default cycle`);
      // the signup's starting profile, as verifyCodeAction applies it (preset included; the settings constraints hold)
      const r = (await q1('SELECT public.apply_business_profile($1::jsonb, true) AS r', [JSON.stringify(starterProfile(key))])).r;
      assert.equal(r.profile.industry_key, key);
      // without a cycle, the database picks the kind's own
      const d = (await q1('SELECT public.apply_business_profile($1::jsonb, false) AS r', [JSON.stringify({ industry_key: key })])).r;
      assert.equal(d.profile.purchase_cycle, KITS[key].cycle);
    }
    await assert.rejects(q1('SELECT public.apply_business_profile($1::jsonb, false) AS r', [JSON.stringify({ industry_key: 'casino' })]), /business_profiles_industry_check/);
  });
  assert.equal(starterProfile('casino'), null);
});

test('a pharmacy reminder never names the item; the new wordings carry no number and no deadline (GR-05)', async () => {
  const msg = (type, product) => q1("SELECT app.suggestion_message($1, 0, 'فروشگاه نمونه', $2) AS m", [type, product]).then((r) => r.m);
  await asClaims(db, ownerOf(A), async () => {
    await q1('SELECT public.apply_business_profile($1::jsonb, false)', [JSON.stringify(starterProfile('pharmacy'))]);
    const p = await msg('replenishment', 'قرص فشار');
    assert.doesNotMatch(p, /قرص فشار/, 'a medicine in a text message is health data');
    assert.match(p, /اقلام همیشگی/);
    for (const key of ['pet', 'salon', 'auto', 'fresh', 'jewelry', 'mobile']) {
      await q1('SELECT public.apply_business_profile($1::jsonb, false)', [JSON.stringify(starterProfile(key))]);
      for (const type of ['replenishment', 'welcome', 'vip_care', 'winback']) {
        const m = await msg(type, 'کالای نمونه');
        if (m) assert.doesNotMatch(m, /[0-9۰-۹]|فقط|تا پایان|فرصت محدود/, `${key}/${type}`);
      }
    }
    await q1('SELECT public.apply_business_profile($1::jsonb, false)', [JSON.stringify(starterProfile('salon'))]);
    assert.match(await msg('replenishment', 'رنگ مو'), /نوبت بعدی رنگ مو/);
  });
});
