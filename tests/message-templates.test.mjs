// Migration 0159: the owner writes each message in the store's own words; every sender follows; honesty still checked.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';
import { messageScript, PERSONAL_DEFAULT } from '../src/modules/calls/index.ts';

const A = seedUuid('seller:negarin'), B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, p) => (await db.query(sql, p)).rows[0];
const set = async (t, step, body) => (await q1('SELECT public.set_message_template($1, $2, $3) AS r', [t, step, body])).r;
const msg = (t, step, product = null) => q1("SELECT app.suggestion_message($1, $2, 'پوشاک نمونه', $3) AS m", [t, step, product]).then((r) => r.m);

test('the owner\'s text replaces the app\'s for that kind and step, placeholders filled; empty = back to the app\'s', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const before = await msg('winback', 0);
    await set('winback', 0, 'سلام، دلمان برایتان در {فروشگاه} تنگ شده. هر وقت خواستید سر بزنید.');
    assert.equal(await msg('winback', 0), 'سلام، دلمان برایتان در پوشاک نمونه تنگ شده. هر وقت خواستید سر بزنید.');
    assert.equal(await msg('winback', 1), (await q1("SELECT app.suggestion_message_kind('winback', 1, 'پوشاک نمونه') AS m")).m, 'the other step keeps the app\'s');
    await set('replenishment', 0, 'سلام، {کالا} شما در {فروشگاه} آماده است، اگر خواستید.');
    assert.equal(await msg('replenishment', 0, 'شامپو'), 'سلام، شامپو شما در پوشاک نمونه آماده است، اگر خواستید.');
    assert.equal(await msg('replenishment', 0), null, 'a text about a product, without a product: nothing, as before');
    assert.equal(await set('winback', 0, '  '), null);
    assert.equal(await msg('winback', 0), before, 'reset: the app\'s wording again');
    const list = (await db.query('SELECT msg_type, step, own_text FROM public.message_templates_list()')).rows;
    assert.ok(list.find((r) => r.msg_type === 'replenishment').own_text);
    assert.ok(list.length >= 17);
  });
});

test('honesty, placeholders and the referral code are checked; only the owner writes; another store sees nothing', async () => {
  await asClaims(db, ownerOf(A), async () => {
    for (const bad of ['سلام، فقط تا امروز فرصت دارید از {فروشگاه} خرید کنید!', 'سلام، فقط ۲ عدد از این کالا مانده؛ زود بیایید.']) {
      await expectSqlError(db, 'SELECT public.set_message_template($1, 0, $2)', ['welcome', bad], '22023');
    }
    await expectSqlError(db, 'SELECT public.set_message_template($1, 0, $2)', ['welcome', 'سلام {مشتری} عزیز، خوش آمدید.'], '22023');
    await expectSqlError(db, 'SELECT public.set_message_template($1, 0, $2)', ['referral_invite', 'دوستانتان را به {فروشگاه} معرفی کنید.'], '22023');
    await expectSqlError(db, 'SELECT public.set_message_template($1, 0, $2)', ['casino', 'سلام سلام سلام'], '22023');
    await set('birthday', 0, 'تولدتان مبارک از طرف همه ما در {فروشگاه}!');
  });
  await asClaims(db, tenant(A), () => expectSqlError(db, 'SELECT public.set_message_template($1, 0, $2)', ['birthday', 'تولدتان مبارک از ما!'], '42501'));
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await q1('SELECT count(*)::int n FROM public.message_templates')).n, 0);
    await expectSqlError(db, "INSERT INTO public.message_templates (seller_id, msg_type, step, body) VALUES ($1, 'birthday', 0, 'xxxxxxxxxxxx')", [A], '42501');
  });
});

test('the personal message: the owner\'s text filled per customer; the app\'s without a favourite drops its last sentence', () => {
  assert.equal(messageScript('مریم احمدی', 'نگارین', 'شال'), PERSONAL_DEFAULT.replaceAll('{نام}', 'مریم').replaceAll('{فروشگاه}', 'نگارین').replaceAll('{کالا}', 'شال'));
  assert.doesNotMatch(messageScript('مریم', 'نگارین', null), /\{|اگر از/);
  assert.equal(messageScript('مریم احمدی', 'نگارین', null, 'سلام {نام}، {فروشگاه} منتظر شماست؛ {کالا} را یادتان هست؟'), 'سلام مریم، نگارین منتظر شماست؛ خرید قبلی‌تان را یادتان هست؟');
});
