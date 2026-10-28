// Migration 0026: wallet money spent on an invoice is a cost of that invoice (PDF §8 net_profit formula).
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ignorePriceSensitivity, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
const NOW = '2026-10-01T07:00:00Z';
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const r = async (sql, params) => (await q1(sql, params)).r;
const key = () => `test-${randomUUID()}`;
const asWorker = async (fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
  await db.query('SET LOCAL ROLE app_worker');
  const out = await fn();
  await db.query('SET LOCAL ROLE authenticated');
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
  return out;
};
const customer = async () => (await q1('SELECT id FROM public.customers WHERE erased_at IS NULL ORDER BY code LIMIT 1')).id;
const newInvoice = async (cust, at, total = 1_000_000, profit = 300_000) => (await q1(
  `INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
   VALUES ($1, $2, 'completed', $3, $3, $4, $5::timestamptz) RETURNING id`, [cust, `W-${randomUUID().slice(0, 8)}`, total, profit, at])).id;
const credit = (c, amount) => r('SELECT public.wallet_credit($1, $2, $3, NULL, $4) AS r', [c, amount, 'هدیه آزمون', key()]);
/**
 * A spend at a fixed time inside the campaign credit's validity (the real clock expires it after 2026-10-15).
 * The dated ledger function runs as its owner role, as the public wallet_debit does (the invoice sync needs it).
 */
const debitAt = (c, amount, invoice = null) => asRole(db, 'app_definer', () => db.query(
  "SELECT app.wallet_debit_at($1, $2, $3, 'خرید', $4, $5, $6, '2026-10-03T12:00:00Z'::timestamptz)",
  [A, c, amount, invoice ? 'invoice' : 'manual', invoice, key()]));
const debit = (c, amount, invoice = null) => r('SELECT public.wallet_debit($1, $2, $3, $4, $5) AS r', [c, amount, 'خرید', invoice, key()]);

test('wallet money on an invoice lowers its net profit everywhere; a refund restores it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await customer();
    const inv = await newInvoice(c, '2026-09-25T10:00:00Z');
    const before = (await q1('SELECT public.sales_summary($1::date, 30) AS s', [SEED_ANCHOR])).s.current;
    await credit(c, 50_000);
    const d = await debit(c, 40_000, inv);
    const row = await q1('SELECT wallet_amount, net_profit FROM public.invoices WHERE id = $1', [inv]);
    assert.deepEqual([Number(row.wallet_amount), Number(row.net_profit)], [40_000, 300_000], 'the stored invoice is unchanged; wallet kept apart');
    const v = await q1('SELECT net_profit, net_profit_before_wallet, wallet_amount FROM public.v_valid_invoices WHERE id = $1', [inv]);
    assert.deepEqual([Number(v.net_profit), Number(v.net_profit_before_wallet), Number(v.wallet_amount)], [260_000, 300_000, 40_000]);
    const after = (await q1('SELECT public.sales_summary($1::date, 30) AS s', [SEED_ANCHOR])).s.current;
    assert.equal(Number(after.net_profit), Number(before.net_profit) - 40_000, 'the report (taken after the invoice existed) loses the wallet cost');
    assert.equal(Number(after.revenue), Number(before.revenue), 'revenue is what the invoice totals; wallet money is a cost, not less revenue');
    await r('SELECT public.wallet_reverse($1, $2, $3) AS r', [d.transaction_id, 'مرجوعی', key()]);
    assert.equal(Number((await q1('SELECT wallet_amount FROM public.invoices WHERE id = $1', [inv])).wallet_amount), 0);
  });
});

test('wallet money cannot exceed what is left to pay on the invoice', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await customer();
    const inv = await newInvoice(c, '2026-09-25T10:00:00Z', 30_000, 9_000);
    await credit(c, 100_000);
    await debit(c, 20_000, inv);
    await expectSqlError(db, 'SELECT public.wallet_debit($1, 20000, $2, $3, $4)', [c, 'بیش از مبلغ', inv, key()], '23514');
    await debit(c, 10_000, inv);
  });
});

test('nobody writes invoices.wallet_amount directly, not even by setting the sync GUC', async () => {
  await asClaims(db, tenant(A), async () => {
    const inv = (await q1('SELECT id FROM public.invoices LIMIT 1')).id;
    await db.query("SELECT set_config('app.wallet_sync', 'on', true)");
    await expectSqlError(db, 'UPDATE public.invoices SET wallet_amount = 1 WHERE id = $1', [inv], '42501');
    await expectSqlError(db, `INSERT INTO public.invoices (order_number, status, subtotal, total_amount, net_profit, purchased_at, wallet_amount)
      VALUES ('W-X', 'completed', 1, 1, 0, now(), 1)`, [], '42501');
  });
});

test('campaign measurement charges spent credit once: inside the window\'s invoices or separately, never both', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]));
    // credit accounting itself: price-insensitive customers would be left out of a credit campaign (0143)
    await asRole(db, 'none', () => ignorePriceSensitivity(db, A));
    // a fixed id: the stable treatment/control split hashes it, and with ~29 customers at 20% a random id leaves the control
    // group empty about once in 700 runs (delta_net_profit is then null and the comparison below meaningless)
    // (clients cannot choose a campaign id: inserted by the test's admin connection)
    const id = (await asRole(db, 'none', () => q1(`INSERT INTO public.campaigns (id, seller_id, name, objective, audience, message, channel, control_group_pct, attribution_window_days,
        incentive_type, incentive_wallet_amount, incentive_valid_days, expected_uplift_pct)
      VALUES ($1, $2, 'کیف پول و سود', 'winback', '{"segments":["At Risk","Churned"]}',
              'سلام، نگارین اعتبار ۱۰٬۰۰۰ تومانی در کیف پول شما شارژ کرد که ۱۴ روز برای خرید بعدی قابل استفاده است.',
              'sms', 20, 7, 'wallet_credit', 10000, 14, 5) RETURNING id`, [seedUuid('test:wallet-net-profit:campaign'), A]))).id;
    assert.equal((await asWorker(() => r("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id]))).accepted, true);
    await db.query("SELECT public.decide_campaign($1, true, 'بررسی شد')", [id]);
    await asWorker(() => r('SELECT app.dispatch_campaign_at($1, $2::timestamptz) AS r', [id, NOW]));
    const spender = (await q1(`SELECT a.customer_id FROM public.wallet_transactions t JOIN public.wallet_accounts a ON a.id = t.wallet_account_id
      WHERE t.source_entity_type = 'campaign' AND t.source_entity_id = $1 LIMIT 1`, [id])).customer_id;
    const inv = await newInvoice(spender, '2026-10-03T10:00:00Z', 800_000, 200_000);   // inside the 7-day window
    const measure = () => asWorker(() => r("SELECT app.measure_campaign_at($1, '2026-10-09') AS r", [id]));

    const m0 = await measure();
    await debitAt(spender, 8_000, inv);                  // spent on the window's invoice
    const m1 = await measure();
    assert.ok(m1.control.customers > 0 && m1.treatment.customers > 0, 'both groups have customers');
    assert.equal(Number(m1.wallet_cost), 0, 'already inside the invoice\'s net profit');
    assert.equal(Number(m1.wallet_spent_total), 8_000);
    assert.equal(Number(m1.treatment.net_profit), Number(m0.treatment.net_profit) - 8_000);
    await debitAt(spender, 2_000);                       // spent without an invoice
    const m2 = await measure();
    assert.equal(Number(m2.wallet_cost), 2_000);
    assert.equal(Number(m2.wallet_spent_total), 10_000);
    assert.equal(Number(m2.delta_net_profit), Number(m1.delta_net_profit) - 2_000);
  });
});
