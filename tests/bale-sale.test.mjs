// Migration 0163 + lib/bale-sale.mjs: a member records sales on Bale. The member's own link, the chat behind it, the
// draft only its writer sees, «لغو» unlinking, and the evening reminder once a day only when nothing was sold.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf, tenant } from './helpers.mjs';
import { parseBaleUpdate } from '../src/lib/bale.mjs';
import { baleSaleIntent, draftText, noMatchText, reminderText, savedText, todayText } from '../src/lib/bale-sale.mjs';
import { parseVoiceSale } from '../src/lib/voice-sale.mjs';

const A = seedUuid('seller:negarin'), B = seedUuid('seller:arian');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0c8', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, p) => (await db.query(sql, p)).rows[0];
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);

test('a message: link, stop, a sentence (with its id), or nothing; and what the sentence asks', () => {
  assert.deepEqual(parseBaleUpdate({ message: { message_id: 7, chat: { id: 42 }, text: '۲ شال نقد' } }), { kind: 'text', chatId: '42', text: '۲ شال نقد', messageId: '7' });
  assert.equal(parseBaleUpdate({ message: { message_id: 7, chat: { id: 42 }, text: 'لغو' } }).kind, 'stop');
  assert.equal(parseBaleUpdate({ message: { message_id: 7, chat: { id: 42 }, text: '/start AbCdEf1234' } }).kind, 'start');
  assert.equal(parseBaleUpdate({ message: { chat: { id: 42 }, text: 'سلام' } }).kind, 'ignore', 'no message id: nothing to key a sale on');
  assert.equal(parseBaleUpdate({ message: { message_id: 1, chat: { id: 42 }, text: 'x'.repeat(501) } }).kind, 'ignore');
  for (const [t, i] of [['ثبت', 'confirm'], ['✅', 'confirm'], ['آره', 'confirm'], ['نه', 'cancel'], ['حذف', 'cancel'], ['راهنما', 'help'], ['/start', 'help'],
    ['امروز', 'today'], ['۲ شال نخی نقد', 'sale'], ['نه تا جوراب', 'sale']]) assert.equal(baleSaleIntent(t), i, t);
});

test('the draft says each line, the total, the payment and the customer; what no product matched is named, not guessed', () => {
  const products = [{ id: 'p1', name: 'شال نخی', sale_price: 300000 }, { id: 'p2', name: 'جوراب نخی', sale_price: 80000 }];
  const d = parseVoiceSale('۲ شال و یه جوراب و کلاه، کارت‌خوان ۰۹۱۲۱۲۳۴۵۶۷', products);
  const t = draftText(d);
  assert.match(t, /۲ × شال نخی: ۶۰۰ هزار تومان/);
  assert.match(t, /جمع: ۶۸۰ هزار تومان · کارت‌خوان/);
  assert.match(t, /مشتری: ۰۹۱۲۱۲۳۴۵۶۷/);
  assert.match(t, /پیدا نشد \(ثبت نمی‌شود\): کلاه/);
  assert.match(draftText(parseVoiceSale('شال', products)), /نقد \(پیش‌فرض\)/);
  assert.match(noMatchText(parseVoiceSale('کلاه پشمی', products)), /کلاه پشمی/);
  assert.match(savedText({ order_number: 'S-000123', total: 680000, due: 0, new_customer: true }), /S-000123 · ۶۸۰ هزار تومان[\s\S]*مشتری تازه/);
  assert.match(todayText({ orders: 0, revenue: 0, net_profit: 0 }), /هنوز فروشی/);
  assert.doesNotMatch(reminderText('پوشاک'), /فرصت|عجله|فقط تا|زود/, 'no urgency (GR-05)');
});

test('a member links their own chat; the bot sees who is behind it; «لغو» unlinks; a revoked member is nobody', async () => {
  await asClaims(db, tenant(A), async () => {
    const link = (await q1('SELECT public.my_bale_sale_link() AS r')).r;
    assert.match(link.code, /^[0-9A-Za-z]{10}$/);
    assert.equal(link.linked, false);
    assert.equal((await q1('SELECT public.my_bale_sale_link() AS r')).r.code, link.code, 'the same code on the next ask');
    const r = await asRole(db, 'app_public_actions', () => q1('SELECT public.bale_link($1, $2) AS r', [link.code, '5551'])).then((x) => x.r);
    assert.equal(r.status, 'member_linked');
    const m = await asRole(db, 'app_public_actions', () => q1('SELECT * FROM public.bale_member($1)', ['5551']));
    assert.deepEqual([m.seller_id, m.user_id, m.role], [A, tenant(A).sub, 'staff']);
    assert.equal((await q1('SELECT public.my_bale_sale_link() AS r')).r.linked, true);
    await expectDenied(() => q1('SELECT * FROM public.bale_member($1)', ['5551']), 'a member cannot look up chats');
    await asRole(db, 'app_public_actions', () => q1('SELECT public.bale_unlink($1) AS n', ['5551']));
    assert.equal(await asRole(db, 'app_public_actions', () => q1('SELECT * FROM public.bale_member($1)', ['5551'])), undefined);
    // linked again, then revoked: the chat no longer stands for anyone
    await asRole(db, 'app_public_actions', () => q1('SELECT public.bale_link($1, $2) AS r', [link.code, '5551']));
    await db.query('RESET ROLE');   // the test's own connection (the migration owner) revokes the member
    await db.query("UPDATE public.seller_members SET status = 'revoked' WHERE seller_id = $1 AND user_id = $2", [A, tenant(A).sub]);
    await db.query('SET LOCAL ROLE authenticated');
    assert.equal(await asRole(db, 'app_public_actions', () => q1('SELECT * FROM public.bale_member($1)', ['5551'])), undefined);
  });
});

async function expectDenied(fn, why) {
  await db.query('SAVEPOINT d');
  try { await fn(); assert.fail(why); } catch (e) { assert.equal(e.code, '42501', why); } finally { await db.query('ROLLBACK TO SAVEPOINT d'); }
}

test('a draft is its writer\'s alone: the owner and another store see nothing', async () => {
  await asClaims(db, tenant(A), async () => {
    await db.query("INSERT INTO public.bale_sale_drafts (chat_id, seller_id, user_id, message_id, payload) VALUES ('5552', $1, $2, '9', '{}')", [A, tenant(A).sub]);
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.bale_sale_drafts')).n, 1);
    await db.query('SAVEPOINT x');
    await assert.rejects(db.query("INSERT INTO public.bale_sale_drafts (chat_id, seller_id, user_id, message_id, payload) VALUES ('5553', $1, $2, '9', '{}')", [A, ownerOf(A).sub]), /row-level security/);
    await db.query('ROLLBACK TO SAVEPOINT x');
    await claims(ownerOf(A));
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.bale_sale_drafts')).n, 0, 'the owner does not see the staff member\'s draft');
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.member_bale_links')).n, 0);
    await claims(ownerOf(B));
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.bale_sale_drafts')).n, 0);
  });
});

test('the evening reminder: only on a day without a valid sale, once per member, never when the owner turned it off', async () => {
  await asClaims(db, tenant(A), async () => {
    const code = (await q1('SELECT public.my_bale_sale_link() AS r')).r.code;
    await asRole(db, 'app_public_actions', () => q1('SELECT public.bale_link($1, $2) AS r', [code, '5554']));
    const sold = (await q1('SELECT max(purchased_at AT TIME ZONE app.business_tz())::date::text AS d FROM public.v_valid_invoices')).d;
    assert.ok(sold, 'the sample store has sales');
    await claims(JOB);
    const remind = (day) => asRole(db, 'app_worker', async () => (await db.query('SELECT * FROM public.claim_sale_reminders($1::date)', [day])).rows);
    assert.deepEqual(await remind(sold), [], 'a day with sales: no reminder');
    const quiet = await remind('2031-01-07');
    assert.deepEqual(quiet.map((r) => r.chat_id), ['5554']);
    assert.deepEqual(await remind('2031-01-07'), [], 'once a day');
    await claims(tenant(A));
    await db.query('SAVEPOINT s');
    const staffTry = await db.query('UPDATE public.messaging_settings SET sale_reminder_enabled = false').then((r) => r.rowCount, (e) => e.code);
    await db.query('ROLLBACK TO SAVEPOINT s');
    assert.ok(staffTry === 0 || staffTry === '42501', `staff cannot turn it off (${staffTry})`);
    await claims(ownerOf(A));
    assert.equal((await db.query('UPDATE public.messaging_settings SET sale_reminder_enabled = false')).rowCount, 1);
    await claims(JOB);
    assert.deepEqual(await remind('2031-01-08'), [], 'off: nothing');
  });
});
