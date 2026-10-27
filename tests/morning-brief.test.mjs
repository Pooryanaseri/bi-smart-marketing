// Migration 0136: the owner's morning brief (yesterday's valid sales, today's calls) and the owner's own Bale chat.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';
import { digestText } from '../scripts/jobs/notify-owner.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0c7', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('brief text: yesterday in words, today\'s calls, the decisions, one link; no customer data', () => {
  const t = digestText({ campaigns: 1, brief: { orders: 4, revenue: 3250000, net_profit: 1200000, calls: 5 } }, 'https://shop.example.ir');
  assert.equal(t, 'صبح بخیر!\nدیروز ۴ فاکتور، ۳٫۳ میلیون تومان فروش و ۱٫۲ میلیون تومان سود خالص.\nامروز ۵ مشتری همیشگی برای تماس منتظرند.\n۱ مورد منتظر تصمیم شماست: ۱ کمپین.\nبررسی: https://shop.example.ir/');
  assert.match(digestText({ brief: { orders: 0, revenue: 0, net_profit: 0, calls: 0 } }, 'https://x.ir'), /دیروز فروشی ثبت نشد/);
});

test('with the brief on, a digest goes out daily even with nothing to decide; Bale-only owners are allowed', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const worker = async (sql, p) => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
      try { return (await asRole(db, 'app_worker', () => db.query(sql, p))).rows; }
      finally { await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]); }
    };
    const code = (await q1('SELECT owner_bale_code FROM public.messaging_settings')).owner_bale_code;
    // the owner's code links the owner's chat, not a customer
    await db.query("SELECT set_config('request.jwt.claims', '{}', true)");
    const r = await asRole(db, 'app_public_actions', () => q1("SELECT public.bale_link($1, '123456789') AS r", [code]));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    assert.equal(r.r.status, 'owner_linked');
    await q1("UPDATE public.messaging_settings SET owner_notify_enabled = true, owner_notify_phone = NULL, owner_brief_enabled = true");
    const [claim] = await worker('SELECT * FROM public.claim_owner_digest($1::date)', [SEED_ANCHOR]);
    assert.equal(claim.bale_chat_id, '123456789');
    assert.equal(claim.phone, null);
    assert.ok(claim.summary.brief && 'revenue' in claim.summary.brief && 'calls' in claim.summary.brief);
    // «لغو» unlinks the owner's chat too
    await db.query("SELECT set_config('request.jwt.claims', '{}', true)");
    await asRole(db, 'app_public_actions', () => q1("SELECT public.bale_unlink('123456789') AS n"));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const after = await asRole(db, 'none', () => q1('SELECT owner_bale_chat_id, owner_notify_enabled FROM public.messaging_settings WHERE seller_id = $1', [A]));
    assert.deepEqual(after, { owner_bale_chat_id: null, owner_notify_enabled: false }, 'no number to fall back on: notifications off');
  });
});
