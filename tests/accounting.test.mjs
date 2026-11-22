// Migrations 0060-0061: accounting for a micro business. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const r = async (sql, params) => (await q1(sql, params)).r;
const key = () => `t-${randomUUID()}`;
const acc = async (kind) => (await q1('SELECT id FROM public.acc_accounts WHERE kind = $1 AND is_system ORDER BY code LIMIT 1', [kind])).id;
const onHand = async (product) => (await q1('SELECT coalesce(sum(quantity), 0)::int AS n FROM public.inventory_events WHERE product_id = $1', [product])).n;
/** the trial balance always balances: total debits = total credits; and the commit-time checks really pass
 *  (tests roll back, so deferred constraint triggers would never fire without this) */
async function balanced() {
  await db.query('SET CONSTRAINTS ALL IMMEDIATE');
  await db.query('SET CONSTRAINTS ALL DEFERRED');
  const t = await q1('SELECT sum(debit)::float8 AS d, sum(credit)::float8 AS c FROM public.acc_trial_balance(current_date + 1)');
  assert.equal(t.d, t.c, 'trial balance');
}
const product = async () => q1(`SELECT id, sku, cost_price::float8 AS cost, sale_price::float8 AS price, name FROM public.products
  WHERE is_active ORDER BY sku LIMIT 1`);
const customer = async () => (await q1('SELECT id FROM public.customers WHERE erased_at IS NULL ORDER BY code LIMIT 1')).id;

test('chart and access: system accounts on first use; staff record but never see the journal', async () => {
  await asClaims(db, tenant(A), async () => {
    await db.query('SELECT public.acc_init()');
    const kinds = (await db.query('SELECT kind FROM public.acc_accounts WHERE is_system')).rows.map((x) => x.kind);
    for (const k of ['cash', 'bank', 'pos', 'receivable', 'payable', 'inventory', 'sales', 'cogs', 'capital', 'tax_payable']) assert.ok(kinds.includes(k), k);
    const pr = await product();
    await db.query('SELECT public.acc_sale($1)', [{ idempotency_key: key(), items: [{ product_id: pr.id, quantity: 1, unit_price: 100000 }],
      payments: [{ account_id: await acc('cash'), amount: 100000 }] }]);
    assert.equal((await db.query('SELECT 1 FROM public.acc_entries')).rowCount, 0, 'staff do not read the journal');
    assert.equal((await db.query('SELECT 1 FROM public.acc_lines')).rowCount, 0);
    // what this staff member recorded: the sale (and the opening stock valuation booked when the books started, 0063)
    assert.ok((await db.query("SELECT 1 FROM public.acc_recent(10) WHERE kind = 'sale'")).rowCount === 1, 'staff see what they recorded');
    // 0063: the commit-time balance check passes for staff too (it ran as the caller and saw no lines)
    await db.query('SET CONSTRAINTS ALL IMMEDIATE');
    await db.query('SET CONSTRAINTS ALL DEFERRED');
    await expectSqlError(db, 'SELECT * FROM public.acc_trial_balance(current_date)', [], '42501');
    await expectSqlError(db, "SELECT public.acc_set_lock(current_date - 30)", [], '42501');
    await expectSqlError(db, "SELECT public.acc_create_account('bank', 'بانک دوم')", [], '42501');
  });
});

test('cash sale: a valid invoice for the analytics, items at the average cost, stock out, balanced entry; same key = same invoice', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const pr = await product();
    const cash = await acc('cash');
    const before = await onHand(pr.id);
    const k = key();
    const body = { idempotency_key: k, customer_id: await customer(), items: [{ product_id: pr.id, quantity: 2, unit_price: 150000, discount_amount: 10000 }],
      discount_amount: 5000, shipping: 30000, tax: 0, payments: [{ account_id: cash, amount: 315000 }] };
    const s = await r('SELECT public.acc_sale($1) AS r', [body]);
    assert.equal(Number(s.total), 2 * 150000 - 10000 - 5000 + 30000);
    assert.equal(Number(s.due), 0);
    assert.match(s.order_number, /^S-\d{6}$/);
    const inv = await q1('SELECT status, total_amount::float8 AS t, net_profit::float8 AS np FROM public.v_valid_invoices WHERE id = $1', [s.invoice_id]);
    assert.equal(inv.status, 'completed', 'a valid invoice: every analysis sees it');
    assert.equal(inv.t, 315000);
    assert.equal(inv.np, 2 * 150000 - 10000 - 2 * pr.cost - 5000);
    assert.equal(await onHand(pr.id), before - 2);
    const lines = (await db.query(`SELECT a.kind, l.debit::float8 AS d, l.credit::float8 AS c FROM public.acc_lines l
      JOIN public.acc_accounts a ON a.id = l.account_id WHERE l.entry_id = $1 ORDER BY l.line_no`, [s.entry_id])).rows;
    const by = (kind, side) => lines.filter((x) => x.kind === kind).reduce((t, x) => t + x[side], 0);
    assert.equal(by('cash', 'd'), 315000);
    assert.equal(by('sales', 'c'), 285000);
    assert.equal(by('shipping_income', 'c'), 30000);
    assert.equal(by('cogs', 'd'), Math.round(2 * pr.cost));
    assert.equal(by('inventory', 'c'), Math.round(2 * pr.cost));
    const again = await r('SELECT public.acc_sale($1) AS r', [body]);
    assert.deepEqual([again.invoice_id, again.reused], [s.invoice_id, true]);
    assert.equal(await onHand(pr.id), before - 2, 'not twice');
    await balanced();
  });
});

test('credit sale needs a customer; a receipt settles it; overpaying is refused', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const pr = await product();
    const cash = await acc('cash');
    await expectSqlError(db, 'SELECT public.acc_sale($1)', [{ idempotency_key: key(), items: [{ product_id: pr.id, quantity: 1, unit_price: 50000 }] }], '22023');
    await expectSqlError(db, 'SELECT public.acc_sale($1)', [{ idempotency_key: key(), items: [{ product_id: pr.id, quantity: 1, unit_price: 50000 }],
      payments: [{ account_id: cash, amount: 60000 }] }], '22023');
    const c = await customer();
    const b0 = Number((await q1('SELECT public.acc_customer_balance($1) AS b', [c])).b);
    const s = await r('SELECT public.acc_sale($1) AS r', [{ idempotency_key: key(), customer_id: c, items: [{ product_id: pr.id, quantity: 1, unit_price: 50000 }],
      payments: [{ account_id: cash, amount: 20000 }] }]);
    assert.equal(Number(s.due), 30000);
    assert.equal(Number((await q1('SELECT public.acc_customer_balance($1) AS b', [c])).b), b0 + 30000);
    await db.query('SELECT public.acc_money($1)', [{ kind: 'receipt', idempotency_key: key(), amount: 30000, account_id: await acc('pos'), customer_id: c }]);
    assert.equal(Number((await q1('SELECT public.acc_customer_balance($1) AS b', [c])).b), b0);
    const v = await r('SELECT public.acc_invoice_view($1) AS r', [s.invoice_id]);
    assert.equal(Number(v.due), 30000, 'the invoice shows what was left on account at the sale');
    assert.equal(v.items.length, 1);
    await balanced();
  });
});

test('books are protected: posted invoices, their items and stock moves change only through accounting; imports are refused', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const pr = await product();
    const s = await r('SELECT public.acc_sale($1) AS r', [{ idempotency_key: key(), items: [{ product_id: pr.id, quantity: 1, unit_price: 70000 }],
      payments: [{ account_id: await acc('cash'), amount: 70000 }] }]);
    await db.query("SELECT set_config('app.acc_posting', 'on', true)");   // a user setting the flag gains nothing
    await expectSqlError(db, 'UPDATE public.invoices SET total_amount = 1 WHERE id = $1', [s.invoice_id], '42501');
    await expectSqlError(db, "UPDATE public.invoices SET status = 'cancelled' WHERE id = $1", [s.invoice_id], '42501');
    await expectSqlError(db, 'DELETE FROM public.invoices WHERE id = $1', [s.invoice_id], '42501');
    await expectSqlError(db, 'UPDATE public.invoice_items SET unit_price = 1 WHERE invoice_id = $1', [s.invoice_id], '42501');
    await expectSqlError(db, 'DELETE FROM public.inventory_events WHERE invoice_id = $1', [s.invoice_id], '42501');
    await expectSqlError(db, "INSERT INTO public.inventory_events (product_id, event_type, quantity, occurred_at, source) VALUES ($1, 'receipt', 5, now(), 'accounting')", [pr.id], '42501');
    await expectSqlError(db, "INSERT INTO public.invoices (order_number, status, purchased_at, posted_entry_id) VALUES ('X-1', 'completed', now(), $1)", [s.entry_id], '42501');
    await db.query("SELECT set_config('app.acc_posting', 'off', true)");
    // the CSV import of the same number is rejected row by row
    const imp = await r('SELECT public.import_batch($1, $2, $3::jsonb) AS r', ['invoices', key(),
      JSON.stringify([{ order_number: s.order_number, status: 'cancelled', purchased_at: '2026-10-01T10:00:00Z', total_amount: 1, items: [{ sku: pr.sku, quantity: 1, unit_price: 1 }] }])]);
    assert.equal(imp.rejected, 1);
    assert.equal((await q1("SELECT code FROM public.import_errors WHERE batch_id = $1 AND code = 'invoice_in_accounting'", [imp.batch_id])).code, 'invoice_in_accounting');
    assert.equal((await q1('SELECT status FROM public.invoices WHERE id = $1', [s.invoice_id])).status, 'completed');
    // the journal itself is append-only, even for the database owner
    await asRole(db, 'none', async () => {
      await expectSqlError(db, 'UPDATE public.acc_lines SET debit = debit + 1 WHERE entry_id = $1', [s.entry_id], '42501');
      await expectSqlError(db, 'DELETE FROM public.acc_entries WHERE id = $1', [s.entry_id], '42501');
    });
  });
});

test('an unbalanced entry cannot be posted; dates after the lock only', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const cash = await acc('cash'), sales = await acc('sales');
    await asRole(db, 'app_definer', () => expectSqlError(db,
      "SELECT app.acc_post($1, 'expense', current_date, 'نامتوازن', NULL, NULL, $2, $3)",
      [A, JSON.stringify([{ account_id: cash, debit: 100 }, { account_id: sales, credit: 90 }]), key()], '23514'));
    await db.query('SELECT public.acc_set_lock(current_date - 10)');
    const exp = (await q1("SELECT id FROM public.acc_accounts WHERE kind = 'expense' ORDER BY code LIMIT 1")).id;
    await expectSqlError(db, 'SELECT public.acc_expense($1)', [{ idempotency_key: key(), date: new Date(Date.now() - 20 * 864e5).toISOString().slice(0, 10),
      account_id: exp, amount: 1000, paid_from: cash }], '55000');
    await db.query('SELECT public.acc_expense($1)', [{ idempotency_key: key(), account_id: exp, amount: 1000, paid_from: cash }]);
    await expectSqlError(db, 'SELECT public.acc_expense($1)', [{ idempotency_key: key(), date: '2099-01-01', account_id: exp, amount: 1000, paid_from: cash }], '22023');
  });
});

test('purchase: landed cost and moving-average cost, stock in, owed to the supplier; payment; void undoes it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const pr = await product();
    const sup = (await q1("SELECT public.acc_create_supplier('پخش نمونه', '09120000000') AS id")).id;
    const stock0 = Math.max(await onHand(pr.id), 0), cost0 = Number((await q1('SELECT cost_price FROM public.products WHERE id = $1', [pr.id])).cost_price);
    const p = await r('SELECT public.acc_purchase($1) AS r', [{ idempotency_key: key(), supplier_id: sup, reference: 'F-77',
      items: [{ product_id: pr.id, quantity: 10, unit_cost: 50000 }], shipping: 20000, tax: 45000, payments: [{ account_id: await acc('bank'), amount: 100000 }] }]);
    assert.equal(Number(p.total), 500000 + 20000 + 45000);
    assert.equal(Number(p.due), 465000);
    const landed = 50000 * (520000 / 500000);
    const cost1 = Number((await q1('SELECT cost_price FROM public.products WHERE id = $1', [pr.id])).cost_price);
    assert.ok(Math.abs(cost1 - (stock0 * cost0 + 10 * landed) / (stock0 + 10)) < 0.01, `${cost1}`);
    assert.equal(await onHand(pr.id), stock0 + 10 + Math.min(0, await onHand(pr.id) - stock0 - 10));
    const owed = async () => (await db.query("SELECT balance::float8 AS b FROM public.acc_party_balances() WHERE party = 'supplier' AND party_id = $1", [sup])).rows[0]?.b ?? 0;
    assert.equal(await owed(), 465000);
    await db.query('SELECT public.acc_money($1)', [{ kind: 'payment', idempotency_key: key(), amount: 65000, account_id: await acc('cash'), supplier_id: sup }]);
    assert.equal(await owed(), 400000);
    // staff cannot void; the owner can, and the stock and the average go back
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, "SELECT public.acc_void_purchase($1, 'اشتباه')", [p.purchase_id], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const v = await r("SELECT public.acc_void_purchase($1, 'ثبت اشتباه') AS r", [p.purchase_id]);
    assert.equal(v.status, 'void');
    assert.equal(await owed(), -65000, 'what was paid is now owed back by the supplier');
    const cost2 = Number((await q1('SELECT cost_price FROM public.products WHERE id = $1', [pr.id])).cost_price);
    if (stock0 > 0) assert.ok(Math.abs(cost2 - cost0) < 0.05, `${cost2} vs ${cost0}`);
    await balanced();
  });
});

test('return and cancel (owner only): goods back or no move at all, money back, the invoice leaves the analyses', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const pr = await product();
    const cash = await acc('cash');
    const sale = async () => r('SELECT public.acc_sale($1) AS r', [{ idempotency_key: key(), items: [{ product_id: pr.id, quantity: 3, unit_price: 40000 }],
      payments: [{ account_id: cash, amount: 120000 }] }]);
    const cashBal = async () => Number((await q1('SELECT balance FROM public.acc_money_balances() WHERE account_id = $1', [cash])).balance);
    const s1 = await sale();
    const stock = await onHand(pr.id), money = await cashBal();
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, "SELECT public.acc_void_sale($1, 'returned', 'مشتری پس آورد')", [s1.invoice_id], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    await db.query("SELECT public.acc_void_sale($1, 'returned', 'مشتری پس آورد')", [s1.invoice_id]);
    assert.equal(await onHand(pr.id), stock + 3);
    assert.equal(await cashBal(), money - 120000);
    assert.equal((await q1("SELECT count(*)::int AS n FROM public.v_valid_invoices WHERE id = $1 AND status = 'completed'", [s1.invoice_id])).n, 0);
    await expectSqlError(db, "SELECT public.acc_void_sale($1, 'cancelled', 'دوباره')", [s1.invoice_id], '22023');
    const s2 = await sale();
    const stock2 = await onHand(pr.id);
    await db.query("SELECT public.acc_void_sale($1, 'cancelled', 'ثبت اشتباه')", [s2.invoice_id]);
    assert.equal(await onHand(pr.id), stock2 + 3, 'a cancelled invoice moved no stock');
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.inventory_events WHERE invoice_id = $1', [s2.invoice_id])).n, 0);
    await balanced();
  });
});

test('profit and loss: sales - cost of goods - expenses; cheques; opening; stock count; cash close', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const pr = await product();
    const cash = await acc('cash'), bank = await acc('bank');
    const c = await customer();
    const pl0 = await r("SELECT public.acc_profit_loss((now() AT TIME ZONE 'Asia/Tehran')::date, (now() AT TIME ZONE 'Asia/Tehran')::date) AS r");
    await db.query('SELECT public.acc_sale($1)', [{ idempotency_key: key(), customer_id: c, items: [{ product_id: pr.id, quantity: 1, unit_price: 200000 }] }]);
    const rent = (await q1("SELECT id FROM public.acc_accounts WHERE code = '6101'")).id;
    await db.query('SELECT public.acc_expense($1)', [{ idempotency_key: key(), account_id: rent, amount: 50000, paid_from: cash, note: 'اجاره' }]);
    const pl = await r("SELECT public.acc_profit_loss((now() AT TIME ZONE 'Asia/Tehran')::date, (now() AT TIME ZONE 'Asia/Tehran')::date) AS r");
    assert.equal(Number(pl.total_income) - Number(pl0.total_income), 200000);
    assert.equal(Number(pl.cost_of_sales) - Number(pl0.cost_of_sales), Math.round(pr.cost));
    assert.equal(Number(pl.total_expenses) - Number(pl0.total_expenses), 50000);
    assert.equal(Number(pl.net_profit) - Number(pl0.net_profit), 200000 - Math.round(pr.cost) - 50000);
    // a cheque for the debt: in hand, then cleared into the bank
    const due = Number((await q1('SELECT public.acc_customer_balance($1) AS b', [c])).b);
    const ch = (await q1('SELECT public.acc_cheque($1) AS id', [{ direction: 'received', idempotency_key: key(), cheque_number: '123456', bank_name: 'ملی',
      amount: 200000, due_date: '2026-11-30', customer_id: c }])).id;
    assert.equal(Number((await q1('SELECT public.acc_customer_balance($1) AS b', [c])).b), due - 200000);
    await db.query("SELECT public.acc_settle_cheque($1, 'bounce')", [ch]);
    assert.equal(Number((await q1('SELECT public.acc_customer_balance($1) AS b', [c])).b), due, 'a bounced cheque puts the debt back');
    await expectSqlError(db, "SELECT public.acc_settle_cheque($1, 'clear', $2)", [ch, bank], '22023');
    // opening: whatever does not balance is capital
    const sup = (await q1("SELECT public.acc_create_supplier('تأمین افتتاحیه') AS id")).id;
    const op = (await q1('SELECT public.acc_opening($1) AS id', [{ idempotency_key: key(), money: [{ account_id: bank, amount: 1000000 }],
      suppliers: [{ supplier_id: sup, amount: 300000 }] }])).id;
    const cap = (await q1("SELECT l.credit::float8 AS c FROM public.acc_lines l JOIN public.acc_accounts a ON a.id = l.account_id WHERE l.entry_id = $1 AND a.kind = 'capital'", [op])).c;
    assert.equal(cap, 700000);
    // stock count: two missing -> expense at the average cost
    const n = await onHand(pr.id);
    const sc = await r('SELECT public.acc_stock_count($1) AS r', [{ idempotency_key: key(), product_id: pr.id, counted: Math.max(n - 2, 0) }]);
    assert.equal(await onHand(pr.id), Math.max(n - 2, 0));
    if (n >= 2) assert.equal(Number(sc.difference), -2);
    // cash close: 5000 short (capital first, so the till has money in it)
    await db.query('SELECT public.acc_money($1)', [{ kind: 'capital', idempotency_key: key(), amount: 5000000, account_id: cash }]);
    const book = Number((await q1('SELECT balance FROM public.acc_money_balances() WHERE account_id = $1', [cash])).balance);
    const close = await r('SELECT public.acc_cash_close($1, $2) AS r', [cash, book - 5000]);
    assert.equal(Number(close.difference), -5000);
    assert.equal(Number((await q1('SELECT balance FROM public.acc_money_balances() WHERE account_id = $1', [cash])).balance), book - 5000);
    await balanced();
  });
});

test('tenants: another seller sees none of it and cannot use these accounts or products', async () => {
  let saleProduct, cash;
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    saleProduct = (await product()).id; cash = await acc('cash');
    await db.query('SELECT public.acc_sale($1)', [{ idempotency_key: key(), items: [{ product_id: saleProduct, quantity: 1, unit_price: 1000 }],
      payments: [{ account_id: cash, amount: 1000 }] }]);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    await db.query('SELECT public.acc_init()');
    for (const t of ['acc_entries', 'acc_lines', 'acc_purchases', 'acc_cheques']) {
      assert.equal((await q1(`SELECT count(*)::int AS n FROM public.${t} WHERE seller_id = $1`, [A])).n, 0, t);
    }
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.acc_accounts WHERE seller_id = $1', [A])).n, 0);
    await expectSqlError(db, 'SELECT public.acc_sale($1)', [{ idempotency_key: key(), items: [{ product_id: saleProduct, quantity: 1, unit_price: 1000 }] }], 'P0002');
    const bProduct = (await q1('SELECT id FROM public.products ORDER BY sku LIMIT 1')).id;
    await expectSqlError(db, 'SELECT public.acc_sale($1)', [{ idempotency_key: key(), items: [{ product_id: bProduct, quantity: 1, unit_price: 1000 }],
      payments: [{ account_id: cash, amount: 1000 }] }], '22023');
  });
});

test('0063: keys are required; void after sale refused; locks before stock moves; staff limits; inventory account = stock value', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const cash = await acc('cash');
    const pr = await product();
    const exp = (await q1("SELECT id FROM public.acc_accounts WHERE code = '6101'")).id;
    // the stock already on hand was valued into the books before the first entry
    const sv = async () => r('SELECT public.acc_stock_value() AS r');
    assert.equal(Number((await sv()).difference), 0, 'inventory account = stock at average cost when the books start');
    // keys
    await expectSqlError(db, 'SELECT public.acc_expense($1)', [{ account_id: exp, amount: 1000, paid_from: cash }], '22023');
    await expectSqlError(db, 'SELECT public.acc_money($1)', [{ kind: 'capital', amount: 1000, account_id: cash }], '22023');
    await expectSqlError(db, 'SELECT public.acc_stock_count($1)', [{ product_id: pr.id, counted: 1 }], '22023');
    // sales and purchases keep the inventory account equal to the stock value
    const sup = (await q1("SELECT public.acc_create_supplier('تأمین ۶۳') AS id")).id;
    const pu = await r('SELECT public.acc_purchase($1) AS r', [{ idempotency_key: key(), supplier_id: sup, items: [{ product_id: pr.id, quantity: 3, unit_cost: 33333 }], shipping: 1000 }]);
    await db.query('SELECT public.acc_sale($1)', [{ idempotency_key: key(), items: [{ product_id: pr.id, quantity: (await onHand(pr.id)), unit_price: 1000 }],
      payments: [{ account_id: cash, amount: (await onHand(pr.id)) * 1000 }] }]);
    assert.ok(Math.abs(Number((await sv()).difference)) <= 5, `rounding only: ${JSON.stringify(await sv())}`);
    // the goods of that purchase are sold: it cannot be voided any more
    await expectSqlError(db, "SELECT public.acc_void_purchase($1, 'دیرتر')", [pu.purchase_id], '22023');
    // stock moved outside the books (a CSV import or the shop) shows up and is booked by the owner
    await db.query("INSERT INTO public.inventory_events (product_id, event_type, quantity, occurred_at, unit_cost, source) VALUES ($1, 'receipt', 4, now(), 100, 'import')", [pr.id]);
    assert.ok(Number((await sv()).difference) > 0);
    await db.query('SELECT public.acc_reconcile_stock($1)', [key()]);
    assert.equal(Number((await sv()).difference), 0);
    // a stock count inside the locked period moves nothing
    await db.query('SELECT public.acc_set_lock(current_date - 20)');
    const before = await onHand(pr.id);
    await expectSqlError(db, 'SELECT public.acc_stock_count($1)', [{ idempotency_key: key(), product_id: pr.id, counted: before + 5,
      date: new Date(Date.now() - 25 * 864e5).toISOString().slice(0, 10) }], '55000');
    assert.equal(await onHand(pr.id), before);
    // a mistyped open cheque is voided by the owner; staff cannot bounce one
    const c = await customer();
    const ch = (await q1('SELECT public.acc_cheque($1) AS id', [{ direction: 'received', idempotency_key: key(), cheque_number: '6301', amount: 5000, due_date: '2026-12-01', customer_id: c }])).id;
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, "SELECT public.acc_settle_cheque($1, 'bounce')", [ch], '42501');
    // staff: no old dates, no direct change of the average cost
    await expectSqlError(db, 'SELECT public.acc_expense($1)', [{ idempotency_key: key(), account_id: exp, amount: 1000, paid_from: cash,
      date: new Date(Date.now() - 9 * 864e5).toISOString().slice(0, 10) }], '42501');
    await expectSqlError(db, 'UPDATE public.products SET cost_price = 1 WHERE id = $1', [pr.id], '42501');
    assert.equal((await db.query('SELECT 1 FROM public.acc_purchases')).rowCount, 0, 'purchase prices are the owner\'s');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    await db.query("SELECT public.acc_void_cheque($1, 'شماره اشتباه')", [ch]);
    assert.equal((await q1('SELECT status FROM public.acc_cheques WHERE id = $1', [ch])).status, 'void');
    await balanced();
  });
});

test('0064: sales imported from the shop or a CSV are booked at commit, follow refunds, skip history, respect the lock', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const pr = await product();
    const stamp = (d) => new Date(Date.now() - d * 864e5).toISOString();
    const order = (no, status, daysAgo, qty = 2) => ({ order_number: no, status, purchased_at: stamp(daysAgo), shipping_cost: 10000, tax_amount: 0,
      items: [{ sku: pr.sku, quantity: qty, unit_price: 100000 }] });
    const imp = (rows) => r('SELECT public.import_batch($1, $2, $3::jsonb) AS r', ['invoices', key(), JSON.stringify(rows)]);
    const commit = async () => { await db.query('SET CONSTRAINTS ALL IMMEDIATE'); await db.query('SET CONSTRAINTS ALL DEFERRED'); };
    const posting = async (no) => q1(`SELECT p.state, p.entry_id, p.error FROM public.acc_invoice_postings p JOIN public.invoices i ON i.id = p.invoice_id
      WHERE i.order_number = $1`, [no]);
    const gateway = async () => Number((await q1("SELECT coalesce(sum(l.debit - l.credit), 0) AS b FROM public.acc_lines l JOIN public.acc_accounts a ON a.id = l.account_id WHERE a.code = '1107'")).b);
    // a CSV batch is the very first thing in the books: the opening stock is valued before its sales
    await db.query('SELECT public.acc_init()');
    await imp([order('IMP-1', 'completed', 0), order('IMP-2', 'completed', 0, 1)]);
    await commit();
    assert.equal((await posting('IMP-1')).state, 'posted', JSON.stringify(await posting('IMP-1')));
    assert.equal(await gateway(), 2 * 100000 + 10000 + 100000 + 10000, 'money of imported sales waits in the clearing account');
    const sv = await r('SELECT public.acc_stock_value() AS r');
    assert.ok(Math.abs(Number(sv.difference)) <= 5, `inventory account = stock: ${JSON.stringify(sv)}`);
    // the shop refunds IMP-1: the books follow
    await imp([order('IMP-1', 'refunded', 0)]);
    await commit();
    assert.equal((await posting('IMP-1')).state, 'not_in_books');
    assert.equal(await gateway(), 100000 + 10000);
    assert.equal((await q1("SELECT count(*)::int AS n FROM public.acc_entries WHERE kind = 'reversal' AND description LIKE '%IMP-1%'")).n, 1);
    // dated before the books started: history, not booked
    await imp([order('IMP-OLD', 'completed', 40)]);
    await commit();
    assert.equal(await posting('IMP-OLD'), undefined);
    // the shop worker (not a person): an order of 10 days ago, after an earlier start of the books, is booked; a lock moves it
    await asRole(db, 'none', () => db.query("UPDATE public.acc_settings SET books_started_on = current_date - 30, locked_until = current_date - 5 WHERE seller_id = $1", [A]));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: '00000000-0000-0000-0000-00000000a0c8', role: 'authenticated', seller_id: A })]);
    await asRole(db, 'app_worker', () => db.query('SELECT public.import_batch($1, $2, $3::jsonb)', ['invoices', key(), JSON.stringify([order('IMP-W', 'completed', 10)])]));
    await asRole(db, 'app_worker', () => commit());
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const w = await posting('IMP-W');
    assert.equal(w.state, 'posted', JSON.stringify(w));
    const d = await q1("SELECT entry_date::text AS d, (SELECT locked_until + 1 FROM public.acc_settings)::text AS l FROM public.acc_entries WHERE id = $1", [w.entry_id]);
    assert.equal(d.d, d.l, 'inside the locked period: dated the day after the lock');
    const s = await r('SELECT public.acc_imported_summary() AS r');
    assert.ok(Number(s.posted) >= 2);
    assert.deepEqual(s.errors, []);
    assert.equal(Number((await q1('SELECT public.acc_retry_imported() AS n')).n), 0);
    await balanced();
  });
});

test('0065: wallet credit spent on an imported order is a cost, not money the gateway owes; its refund rebooks the order', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const pr = await product();
    const cust = await q1('SELECT id, code FROM public.customers WHERE erased_at IS NULL ORDER BY code LIMIT 1');
    const commit = async () => { await db.query('SET CONSTRAINTS ALL IMMEDIATE'); await db.query('SET CONSTRAINTS ALL DEFERRED'); };
    const bal = async (code) => Number((await q1(`SELECT coalesce(sum(l.debit - l.credit), 0) AS b FROM public.acc_lines l
      JOIN public.acc_accounts a ON a.id = l.account_id WHERE a.code = $1`, [code])).b);
    await db.query('SELECT public.acc_init()');
    await r('SELECT public.import_batch($1, $2, $3::jsonb) AS r', ['invoices', key(), JSON.stringify([{ order_number: 'IMP-WAL', status: 'completed',
      customer_code: cust.code, purchased_at: new Date().toISOString(), shipping_cost: 10000, tax_amount: 0,
      items: [{ sku: pr.sku, quantity: 1, unit_price: 100000 }] }])]);
    await commit();
    const inv = (await q1("SELECT id FROM public.invoices WHERE order_number = 'IMP-WAL'")).id;
    const g0 = await bal('1107');
    assert.equal(g0, 110000);
    // the customer pays 30,000 of it with campaign credit
    await db.query('SELECT public.wallet_credit($1, 30000, $2, NULL, $3)', [cust.id, 'هدیه کمپین', key()]);
    const tx = await q1('SELECT public.wallet_debit($1, 30000, $2, $3, $4) AS id', [cust.id, 'خرید', inv, key()]);
    await commit();
    assert.equal(await bal('1107'), 80000, 'the gateway pays only what the customer paid');
    assert.equal(await bal('6108'), 30000, 'wallet credit spent is a cost');
    assert.equal((await q1("SELECT kind FROM public.acc_accounts WHERE code = '6108'")).kind, 'wallet_credit');
    const p = await q1('SELECT state, error FROM public.acc_invoice_postings WHERE invoice_id = $1', [inv]);
    assert.equal(p.state, 'posted', JSON.stringify(p));
    // the expense form does not offer it and the owner cannot turn it off
    const wa = (await q1("SELECT id FROM public.acc_accounts WHERE code = '6108'")).id;
    await expectSqlError(db, 'SELECT public.acc_set_account_active($1, false)', [wa], '22023');
    // the wallet payment is refunded: the order is rebooked fully on the gateway
    await db.query('SELECT public.wallet_reverse($1, $2, $3)', [tx.id.transaction_id, 'برگشت', key()]);
    await commit();
    assert.equal(await bal('1107'), 110000);
    assert.equal(await bal('6108'), 0);
    await balanced();
  });
});

test('0066: cash on delivery is owed by the courier, not the gateway; a changed payment method rebooks; unknown values only warn', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const pr = await product();
    const commit = async () => { await db.query('SET CONSTRAINTS ALL IMMEDIATE'); await db.query('SET CONSTRAINTS ALL DEFERRED'); };
    const bal = async (code) => Number((await q1(`SELECT coalesce(sum(l.debit - l.credit), 0) AS b FROM public.acc_lines l
      JOIN public.acc_accounts a ON a.id = l.account_id WHERE a.code = $1`, [code])).b);
    const order = (no, pm) => ({ order_number: no, status: 'completed', purchased_at: new Date().toISOString(), shipping_cost: 10000, tax_amount: 0,
      ...(pm === undefined ? {} : { payment_method: pm }), items: [{ sku: pr.sku, quantity: 1, unit_price: 100000 }] });
    const imp = (rows) => r('SELECT public.import_batch($1, $2, $3::jsonb) AS r', ['invoices', key(), JSON.stringify(rows)]);
    const pmOf = async (no) => (await q1('SELECT payment_method FROM public.invoices WHERE order_number = $1', [no])).payment_method;
    await db.query('SELECT public.acc_init()');
    const res = await imp([order('COD-1', 'پرداخت‌در محل'), order('ONL-1', 'online'), order('UNK-1', 'کارت به کارت')]);
    await commit();
    assert.equal(await pmOf('COD-1'), 'cod');
    assert.equal(await pmOf('ONL-1'), 'online');
    assert.equal(await pmOf('UNK-1'), null);
    const w = await q1("SELECT severity, value_preview FROM public.import_errors WHERE batch_id = $1 AND code = 'unknown_payment_method'", [res.batch_id]);
    assert.deepEqual(w, { severity: 'warning', value_preview: 'کارت به کارت' });
    assert.equal(await bal('1108'), 110000, 'the courier owes the cash on delivery');
    assert.equal(await bal('1107'), 220000, 'online and unknown wait on the gateway as before');
    assert.equal((await q1("SELECT kind FROM public.acc_accounts WHERE code = '1108'")).kind, 'bank');
    // a later delivery without a method keeps it; the shop corrects COD-1 to online: rebooked on the gateway
    await imp([order('COD-1')]);
    await commit();
    assert.equal(await pmOf('COD-1'), 'cod');
    assert.equal(await bal('1108'), 110000);
    await imp([order('COD-1', 'online')]);
    await commit();
    assert.equal(await bal('1108'), 0);
    assert.equal(await bal('1107'), 330000);
    assert.equal((await q1("SELECT state FROM public.acc_invoice_postings p JOIN public.invoices i ON i.id = p.invoice_id WHERE i.order_number = 'COD-1'")).state, 'posted');
    // and back to COD: booked on the courier again (0065 key)
    await imp([order('COD-1', 'cod')]);
    await commit();
    assert.equal(await bal('1108'), 110000);
    assert.equal(await bal('1107'), 220000);
    await balanced();
  });
});

test('0067: a transfer with a fee empties the gateway in one entry; fee rules; reversal undoes it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const pr = await product();
    const commit = async () => { await db.query('SET CONSTRAINTS ALL IMMEDIATE'); await db.query('SET CONSTRAINTS ALL DEFERRED'); };
    const bal = async (code) => Number((await q1(`SELECT coalesce(sum(l.debit - l.credit), 0) AS b FROM public.acc_lines l
      JOIN public.acc_accounts a ON a.id = l.account_id WHERE a.code = $1`, [code])).b);
    const id = async (code) => (await q1('SELECT id FROM public.acc_accounts WHERE code = $1', [code])).id;
    await db.query('SELECT public.acc_init()');
    await r('SELECT public.import_batch($1, $2, $3::jsonb) AS r', ['invoices', key(), JSON.stringify([{ order_number: 'FEE-1', status: 'completed',
      purchased_at: new Date().toISOString(), shipping_cost: 0, tax_amount: 0, items: [{ sku: pr.sku, quantity: 1, unit_price: 200000 }] }])]);
    await commit();
    assert.equal(await bal('1107'), 200000);
    const bank = await id('1102');
    const fee0 = await bal('6105'); const bank0 = await bal('1102');
    const money = (p) => q1('SELECT public.acc_money($1::jsonb) AS id', [JSON.stringify({ kind: 'transfer', idempotency_key: key(), ...p })]);
    // the gateway pays out 198,000 of the 200,000 it holds
    const tr = await money({ account_id: await id('1107'), to_account_id: bank, amount: 200000, fee: 2000 });
    assert.equal(await bal('1107'), 0, 'the clearing account is exactly zero');
    assert.equal(await bal('1102') - bank0, 198000);
    assert.equal(await bal('6105') - fee0, 2000, 'the fee is an expense');
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.acc_lines WHERE entry_id = $1', [tr.id])).n, 3, 'one document');
    // refusals
    await expectSqlError(db, 'SELECT public.acc_money($1::jsonb)', [JSON.stringify({ kind: 'transfer', idempotency_key: key(), account_id: bank, to_account_id: await id('1101'), amount: 1000, fee: 1000 })], '22023');
    await expectSqlError(db, 'SELECT public.acc_money($1::jsonb)', [JSON.stringify({ kind: 'transfer', idempotency_key: key(), account_id: bank, to_account_id: await id('1101'), amount: 1000, fee: -5 })], '22023');
    await expectSqlError(db, 'SELECT public.acc_money($1::jsonb)', [JSON.stringify({ kind: 'capital', idempotency_key: key(), account_id: bank, amount: 1000, fee: 10 })], '22023');
    // the generic reversal undoes all three lines
    await db.query('SELECT public.acc_reverse_entry($1, $2)', [tr.id, 'اشتباه']);
    assert.equal(await bal('1107'), 200000);
    assert.equal(await bal('6105'), fee0);
    await balanced();
  });
});

test('0069: a recurring expense is booked by the worker on its day, once per month; a reversed one is not rebooked; digest counts', async () => {
  const { duePeriods } = await import('../scripts/jobs/accounting-autopilot.mjs');
  assert.deepEqual(duePeriods('2026-10-21', 31), [{ period: '1405-06', date: '2026-09-22' }], 'day 31 in a 30-day Mehr = 30 Mehr, not yet');
  assert.deepEqual(duePeriods('2026-10-21', 1).map((p) => p.period), ['1405-06', '1405-07']);
  assert.deepEqual(duePeriods('2026-03-25', 30), [{ period: '1404-12', date: '2026-03-20' }], '29-day Esfand');
  const WORKER = { sub: '00000000-0000-0000-0000-00000000a0c9', role: 'authenticated', seller_id: A };
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const rent = (await q1("SELECT id FROM public.acc_accounts WHERE code = '6101'")).id;
    const cash = (await q1("SELECT id FROM public.acc_accounts WHERE code = '1101'")).id;
    const bal = async (id) => Number((await q1('SELECT coalesce(sum(debit - credit), 0) AS b FROM public.acc_lines WHERE account_id = $1', [id])).b);
    const rule = (await q1('SELECT public.acc_create_recurring($1::jsonb) AS id', [JSON.stringify({ title: 'اجاره مغازه', account_id: rent,
      amount: '۱۵٬۰۰۰٬۰۰۰', day: '1', paid_from: cash, starts_on: '2026-08-01' })])).id;
    await expectSqlError(db, 'SELECT public.acc_create_recurring($1::jsonb)', [JSON.stringify({ title: 'x', account_id: rent, amount: 1, day: '1', paid_from: cash })], '22023');
    await expectSqlError(db, 'SELECT public.acc_autopilot_rules()', [], '42501');
    const asWorker = async (fn) => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(WORKER)]);
      try { return await asRole(db, 'app_worker', fn); }
      finally { await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]); }
    };
    const post = (period, date) => asWorker(() => q1('SELECT public.acc_autopilot_post_recurring($1, $2, $3::date) AS s', [rule, period, date])).then((r) => r.s);
    const rent0 = await bal(rent);
    assert.equal(await post('1405-06', '2026-08-23'), 'posted');
    assert.equal(await post('1405-06', '2026-08-23'), 'already', 'a month once');
    assert.equal(await post('1405-07', '2026-09-23'), 'posted');
    assert.equal(await post('1405-05', '2026-07-23'), 'not_yet', 'before the rule started');
    assert.equal(await post('1405-09', '2099-01-01'), 'not_yet', 'never in the future');
    assert.equal(await bal(rent) - rent0, 30000000);
    const r = await q1('SELECT last_period, last_entry_id, last_error FROM public.acc_recurring WHERE id = $1', [rule]);
    assert.equal(r.last_period, '1405-07');
    // the owner reverses Mehr's rent (paid another way): the worker does not book it again
    await db.query('SELECT public.acc_reverse_entry($1, $2)', [r.last_entry_id, 'پرداخت دستی']);
    assert.equal(await post('1405-07', '2026-09-23'), 'already');
    assert.equal(await bal(rent) - rent0, 15000000);
    // a locked month: booked on the first open day, as a system posting (not the staff 7-day window)
    await asRole(db, 'none', () => db.query("UPDATE public.acc_settings SET locked_until = '2026-10-10' WHERE seller_id = $1", [A]));
    const util = (await q1("SELECT id FROM public.acc_accounts WHERE code = '6106'")).id;
    const rule2 = (await q1('SELECT public.acc_create_recurring($1::jsonb) AS id', [JSON.stringify({ title: 'قبض‌ها', account_id: util,
      amount: 400000, day: '1', paid_from: cash, starts_on: '2026-08-01' })])).id;
    const post2 = (period, date) => asWorker(() => q1('SELECT public.acc_autopilot_post_recurring($1, $2, $3::date) AS s', [rule2, period, date])).then((x) => x.s);
    assert.equal(await post2('1405-07', '2026-09-23'), 'posted');
    const e2 = await q1('SELECT e.entry_date::text AS d FROM public.acc_recurring r JOIN public.acc_entries e ON e.id = r.last_entry_id WHERE r.id = $1', [rule2]);
    assert.equal(e2.d, '2026-10-11', 'inside the locked period: the day after the lock');
    // a failure is kept on the rule (its expense account was turned off), never raised
    await db.query('SELECT public.acc_set_account_active($1, false)', [util]);
    // a date after today by the real clock (a fixed "tomorrow" broke the test once that day came)
    assert.equal(await post2('1405-08', new Date(Date.now() + 2 * 864e5).toISOString().slice(0, 10)), 'not_yet', 'not due yet');
    await asRole(db, 'none', () => db.query("UPDATE public.acc_recurring SET last_period = NULL WHERE id = $1", [rule2]));
    await db.query("SELECT public.acc_set_recurring_active($1, true)", [rule2]);
    const rule3 = (await q1('SELECT public.acc_create_recurring($1::jsonb) AS id', [JSON.stringify({ title: 'شارژ ساختمان', account_id: rent,
      amount: 100000, day: '2', paid_from: cash, starts_on: '2026-08-01' })])).id;
    await db.query('SELECT public.acc_set_account_active($1, false)', [rent]);
    assert.equal(await asWorker(() => q1('SELECT public.acc_autopilot_post_recurring($1, $2, $3::date) AS s', [rule3, '1405-07', '2026-09-24'])).then((x) => x.s), 'error');
    assert.match((await q1('SELECT last_error FROM public.acc_recurring WHERE id = $1', [rule3])).last_error, /^1405-07: account .* is inactive/);
    // the morning SMS counts an open cheque due tomorrow and the failed booking
    await db.query('SELECT public.acc_cheque($1::jsonb)', [JSON.stringify({ direction: 'received', idempotency_key: key(), cheque_number: '123', amount: 1000,
      due_date: new Date(Date.now() + 864e5).toISOString().slice(0, 10), customer_id: await customer() })]);
    await asRole(db, 'none', () => db.query("UPDATE public.messaging_settings SET owner_notify_enabled = true, owner_notify_phone = '09120000000' WHERE seller_id = $1", [A]));
    const sum = await asWorker(async () => (await q1('SELECT summary FROM public.claim_owner_digest(current_date)')).summary);
    assert.equal(Number(sum.cheques_due), 1, JSON.stringify(sum));
    assert.ok(Number(sum.acc_problems) >= 1, JSON.stringify(sum));
    const { digestText } = await import('../scripts/jobs/notify-owner.mjs');
    assert.match(digestText(sum, 'https://shop.example.ir'), /چک با سررسید نزدیک[\s\S]*\nحسابداری: https:\/\/shop\.example\.ir\/accounting\?tab=cheques$/);
    await db.query('SELECT public.acc_set_account_active($1, true)', [rent]);
    await balanced();
  });
});

test('seller reference order reconciles sales analytics, the journal, wallet and RFM after a return', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const pr = await product();
    const buyer = await q1('SELECT id, code FROM public.customers WHERE erased_at IS NULL ORDER BY code LIMIT 1');
    const { day, cutoff, purchased_at } = await q1(`SELECT d::text AS day, (d + 1)::text AS cutoff, now() AS purchased_at
      FROM (SELECT (now() AT TIME ZONE 'Asia/Tehran')::date AS d) t`);
    const order = { order_number: key(), customer_code: buyer.code, purchased_at, discount_amount: 5000,
      items: [{ sku: pr.sku, quantity: 1, unit_price: 100000, unit_cost: 60000, discount_amount: 5000 }] };
    const importOrder = async (status) => {
      const result = await r('SELECT public.import_batch($1, $2, $3::jsonb) AS r',
        ['invoices', key(), JSON.stringify([{ ...order, status }])]);
      assert.equal(result.rejected, 0);
      await balanced();
    };
    const read = async () => {
      const sale = await r('SELECT public.sales_summary($1, 1) AS r', [cutoff]);
      const books = await r('SELECT public.acc_profit_loss($1, $1) AS r', [day]);
      const args = [cutoff, buyer.id];
      const detail = await q1('SELECT lifetime_orders FROM public.customer_rfm_one($1, $2)', args);
      const list = await q1('SELECT lifetime_orders FROM public.customer_rfm_fast($1) WHERE customer_id = $2', args);
      assert.equal(detail?.lifetime_orders, list?.lifetime_orders);
      return [Number(sale.current.net_profit), Number(books.net_profit), Number(detail?.lifetime_orders ?? 0)];
    };
    const stockBefore = await onHand(pr.id);
    const before = await read();
    const check = async (sales, books, orders) => {
      const current = await read();
      assert.deepEqual(current.map((v, i) => v - before[i]), [sales, books, orders]);
    };
    await importOrder('completed');
    await check(30000, 30000, 1);
    assert.equal(await onHand(pr.id), stockBefore - 1);
    const inv = await q1('SELECT id FROM public.invoices WHERE order_number = $1', [order.order_number]);
    await db.query('SELECT public.wallet_credit($1, 10000, $2, NULL, $3)', [buyer.id, 'اعتبار آزمون', key()]);
    const spend = await r('SELECT public.wallet_debit($1, 10000, $2, $3, $4) AS r', [buyer.id, 'خرید', inv.id, key()]);
    await balanced();
    await check(20000, 20000, 1);
    const rent = await q1("SELECT id FROM public.acc_accounts WHERE code = '6101'");
    await db.query('SELECT public.acc_expense($1)', [{ account_id: rent.id, paid_from: await acc('cash'), amount: 7000, idempotency_key: key() }]);
    await check(20000, 13000, 1);
    await db.query('SELECT public.wallet_reverse($1, $2, $3)', [spend.transaction_id, 'بازگشت اعتبار', key()]);
    await importOrder('refunded');
    await check(0, -7000, 0);
    assert.equal(await onHand(pr.id), stockBefore);
  });
});
