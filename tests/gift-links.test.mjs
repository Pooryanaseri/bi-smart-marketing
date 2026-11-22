// Migration 0130: story gift links and the friend gift on the digital receipt. The visitor proves the number with a
// code, the gift only exists below the average first order's net profit (GR-06), one gift per person per store, and
// a buyer gets none. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-0000000005e0', role: 'authenticated', seller_id: seller });
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);
const asWorker = async (fn) => { await claims(JOB(A)); const r = await asRole(db, 'app_worker', fn); await claims(ownerOf(A)); return r; };
// the public pages run with no seller claim at all
const pub = async (sql, params) => { await claims({}); try { return await asRole(db, 'app_public_actions', () => q1(sql, params)); } finally { await claims(ownerOf(A)); } };
const hex = (s) => createHash('sha256').update(s).digest('hex');
const phoneKey = (p) => hex(`phone:${p}`);
const codeHmac = (link, p, code) => hex(`code:${link}:${p}:${code}`);

async function storyLink(amount = 50000) {
  const r = (await q1("SELECT public.create_story_link('استوری پاییز', $1, 14) AS r", [amount])).r;
  assert.equal(r.created, true, JSON.stringify(r));
  return r.code;
}
const request = (link, phone, code = '123456', ip = null) =>
  pub('SELECT public.gift_request_code($1, $2, $3, $4) AS s', [link, phoneKey(phone), codeHmac(link, phone, code), ip]).then((r) => r.s);
const claimGift = (link, phone, code = '123456', consent = false, name = 'سارا') =>
  pub('SELECT public.claim_gift($1, $2, $3, $4, $5, $6) AS r', [link, phone, phoneKey(phone), codeHmac(link, phone, code), name, consent]).then((r) => r.r);

test('the gate: a gift only below the average first order\'s net profit, with the numbers as evidence', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const g = (await q1('SELECT app.gift_gate($1, 50000) AS g', [A])).g;
    assert.equal(g.basis, 'first_orders');
    assert.ok(g.orders >= 10 && g.avg_profit > 50000);
    assert.equal(g.ok, true);
    const big = (await q1('SELECT app.gift_gate($1, $2) AS g', [A, g.avg_profit])).g;
    assert.deepEqual([big.ok, big.reason], [false, 'gift_above_profit']);
    const refused = (await q1("SELECT public.create_story_link('خیلی بزرگ', $1, 14) AS r", [g.avg_profit * 2])).r;
    assert.equal(refused.created, false);
    assert.equal(refused.gate.reason, 'gift_above_profit');
  });
  await asClaims(db, tenant(A), () => expectSqlError(db, "SELECT public.create_story_link('کارمند', 50000, 14)", [], '42501'));
});

test('story link: code by SMS, a new customer with the gift in the wallet, consent only when ticked, once per person', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const link = await storyLink();
    const page = (await pub('SELECT public.gift_page($1) AS p', [link])).p;
    assert.deepEqual([page.open, page.kind, Number(page.amount), page.days, page.store], [true, 'story', 50000, 14, 'پوشاک نگارین']);
    assert.equal(page.gate, undefined, 'the gate\'s numbers stay with the owner');

    const phone = '09351110001';
    assert.equal(await request(link, phone), 'send');
    assert.equal((await claimGift(link, phone, '000000')).status, 'wrong_code');
    const r = await claimGift(link, phone, '123456', true);
    assert.equal(r.status, 'gifted');
    assert.deepEqual([Number(r.amount), r.days, r.consent], [50000, 14, true]);
    const cu = await asRole(db, 'none', () => q1(`SELECT c.id, c.consent_sms, c.acquisition_channel, c.acquisition_campaign, w.balance
      FROM public.customers c JOIN public.wallet_accounts w ON w.seller_id = c.seller_id AND w.customer_id = c.id
      WHERE c.seller_id = $1 AND c.phone_norm = '+989351110001'`, [A]));
    assert.deepEqual([cu.consent_sms, cu.acquisition_channel, cu.acquisition_campaign, Number(cu.balance)], [true, 'instagram', link, 50000]);

    assert.equal((await claimGift(link, phone)).status, 'wrong_code', 'the code is used up');
    assert.equal(await request(link, phone), 'send');
    assert.equal((await claimGift(link, phone)).status, 'already_claimed');

    const other = '09351110002';
    await request(link, other);
    const r2 = await claimGift(link, other);
    assert.equal(r2.consent, false, 'not ticked: no consent');
    const c2 = await asRole(db, 'none', () => q1("SELECT consent_sms, marketing_consent FROM public.customers WHERE seller_id = $1 AND phone_norm = '+989351110002'", [A]));
    assert.deepEqual(c2, { consent_sms: false, marketing_consent: false });

    const rep = (await q1('SELECT public.gift_report(90) AS r')).r;
    const row = rep.links.find((l) => l.code === link);
    assert.deepEqual([row.claims, row.buyers], [2, 0]);
  });
});

test('someone who already bought gets no gift; rate limits; a stopped link is closed', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const link = await storyLink();
    const buyer = await asRole(db, 'none', () => q1(`SELECT c.phone FROM public.customers c WHERE c.seller_id = $1 AND c.phone_norm IS NOT NULL
      AND EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = c.seller_id AND i.customer_id = c.id AND i.status = 'completed') LIMIT 1`, [A]));
    if (buyer) {
      await request(link, buyer.phone);
      assert.equal((await claimGift(link, buyer.phone)).status, 'already_customer');
    }
    const p = '09351110003';
    for (let i = 0; i < 3; i++) assert.equal(await request(link, p), 'send');
    assert.equal(await request(link, p), 'rate', '3 codes an hour per number');
    const ip = hex('ip:1.2.3.4');
    for (let i = 0; i < 10; i++) assert.equal(await request(link, `0935222${String(i).padStart(4, '0')}`, '123456', ip), 'send');
    assert.equal(await request(link, '09352229999', '123456', ip), 'rate', '10 an hour per address');

    const id = (await q1('SELECT id FROM public.gift_links WHERE code = $1', [link])).id;
    await q1('SELECT public.set_gift_link_active($1, false)', [id]);
    assert.equal((await pub('SELECT public.gift_page($1) AS p', [link])).p.open, false);
    assert.equal(await request(link, '09351110004'), 'closed');
    assert.equal((await pub('SELECT public.gift_page($1) AS p', ['ZZZZZZZZZZ'])).p, null);
  });
});

test('digital receipt: queued once for a consenting buyer, sent under the store\'s rules, its page carries the friend gift', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const cu = await asRole(db, 'none', async () => {
      await db.query('UPDATE public.messaging_settings SET receipt_enabled = true, messaging_enabled = true WHERE seller_id = $1', [A]);
      // an eligible sharer: an earlier order plus this one (the program's minimum is 2); no satisfaction floor for this test
      await db.query('UPDATE public.referral_programs SET enabled = true, min_referrer_orders = 2, min_satisfaction = 0 WHERE seller_id = $1', [A]);
      const c = await q1(`SELECT id FROM public.customers WHERE seller_id = $1 AND consent_sms AND NOT archived_for_marketing
        AND coalesce(phone, '') <> '' AND erased_at IS NULL AND sms_undeliverable_at IS NULL AND NOT app.in_global_holdout($1, id)
        AND NOT EXISTS (SELECT 1 FROM public.referral_logs r WHERE r.seller_id = $1 AND r.referrer_id = customers.id AND r.fraud_score >= 80)
        AND NOT EXISTS (SELECT 1 FROM public.customer_events e WHERE e.seller_id = $1 AND e.customer_id = customers.id AND e.event_type = 'complained')
        AND EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = $1 AND i.customer_id = customers.id AND i.status = 'completed')
        ORDER BY id LIMIT 1`, [A]);
      const p = await q1('SELECT id, sale_price FROM public.products WHERE seller_id = $1 AND is_active ORDER BY id LIMIT 1', [A]);
      const inv = await q1(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, purchased_at)
        VALUES ($1, $2, 'RC-1', 'completed', $3, $3, now() - interval '1 hour') RETURNING id`, [A, c.id, p.sale_price]);
      await db.query(`INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
        VALUES ($1, $2, $3, 1, $4, 0, 0, $4)`, [A, inv.id, p.id, p.sale_price]);
      return { ...c, invoice: inv.id };
    });
    const queued = await asWorker(async () => (await q1('SELECT public.queue_receipts(now()) AS n')).n);
    assert.ok(queued >= 1);
    assert.equal(await asWorker(async () => (await q1('SELECT public.queue_receipts(now()) AS n')).n), 0, 'a rerun adds nothing');
    const at = (await q1("SELECT date_trunc('day', now()) + interval '7 hours' AS t")).t;   // 10:30 Tehran
    const batch = await asWorker(async () => (await db.query('SELECT * FROM public.claim_receipt_batch(50, $1)', [at])).rows);
    const mine = batch.find((b) => b.idempotency_key === `receipt:${cu.invoice}`);
    assert.ok(mine, 'claimed');
    assert.match(mine.message, /پوشاک نگارین: فاکتور خرید شما آماده است/);
    assert.match(mine.message, /هدیه/);
    const [receiptText, pointsText, walletText] = mine.message.split('\n');
    assert.doesNotMatch(receiptText, /فقط|مهلت|[0-9۰-۹]/, 'no invented scarcity or number in gift copy');
    const balances = await asRole(db, 'none', () => q1(`SELECT
      coalesce((SELECT points_balance FROM public.loyalty_accounts WHERE seller_id = $1 AND customer_id = $2), 0) AS points,
      coalesce((SELECT balance FROM public.wallet_accounts WHERE seller_id = $1 AND customer_id = $2), 0) AS wallet`, [A, cu.id]));
    const fa = new Intl.NumberFormat('fa-IR', { useGrouping: false });
    assert.equal(pointsText, 'مانده امتیاز قطعی: ' + fa.format(balances.points));
    assert.equal(walletText, 'مانده کیف پول: ' + fa.format(balances.wallet) + ' تومان');
    assert.equal(await asWorker(async () => (await q1("SELECT public.report_receipt_send($1, true, 'test', 'p-1', NULL, $2) AS s", [mine.request_id, at])).s), 'sent');

    const page = (await pub('SELECT public.receipt_page($1) AS p', [mine.code])).p;
    assert.equal(page.store, 'پوشاک نگارین');
    assert.equal(page.items.length, 1);
    assert.equal(page.valid, true);
    assert.ok(page.gift?.link, 'the friend link');
    assert.equal(Number(page.gift.amount), 50000);

    // the friend claims through the sharer's link: a referral (existing rules), the referee reward in the wallet
    const friend = '09351110009';
    assert.equal(await request(page.gift.link, friend), 'send');
    const r = await claimGift(page.gift.link, friend);
    assert.equal(r.status, 'gifted', JSON.stringify(r));
    const ref = await asRole(db, 'none', () => q1(`SELECT r.status, r.referrer_id FROM public.referral_logs r JOIN public.customers c ON c.seller_id = r.seller_id AND c.id = r.referee_id
      WHERE r.seller_id = $1 AND c.phone_norm = '+989351110009'`, [A]));
    assert.deepEqual(ref, { status: 'registered', referrer_id: cu.id });
    const own = (await pub('SELECT public.gift_page($1) AS p', [page.gift.link])).p;
    assert.equal(own.kind, 'friend');
    const rep = (await q1('SELECT public.gift_report(90) AS r')).r;
    assert.ok(rep.friends.claims >= 1 && rep.friends.receipts_sent >= 1);

    // opt-out on the page withdraws SMS consent
    await pub('SELECT public.opt_out_by_receipt($1)', [mine.code]);
    assert.equal((await asRole(db, 'none', () => q1('SELECT consent_sms FROM public.customers WHERE id = $1', [cu.id]))).consent_sms, false);
    assert.equal((await pub('SELECT public.receipt_page($1) AS p', ['short'])).p, null);
  });
});
