import type { PoolClient } from 'pg';

/**
 * Accounting for a micro business (migrations 0060-0061). Every write goes through one SECURITY DEFINER
 * function that posts a balanced, append-only journal entry; sales are invoices, so the analytics see them.
 * Staff record documents; reports, reversals, opening balances and the lock date are the owner's.
 */

export interface Account { id: string; code: string; name: string; type: string; kind: string; is_system: boolean; active: boolean }
export interface Supplier { id: string; name: string; phone: string | null; active: boolean }
export interface SaleProduct { id: string; sku: string; name: string; sale_price: number; cost_price: number; on_hand: number }
export interface CustomerOption { id: string; label: string; phone: string | null }
export interface RecentEntry {
  entry_id: string; entry_no: number; entry_date: string; kind: string; description: string; amount: number; reversed: boolean;
  source_type: string | null; source_id: string | null; created_at: string;
}
export interface MoneyBalance { account_id: string; code: string; name: string; kind: string; balance: number }
export interface PartyBalance { party: 'customer' | 'supplier'; party_id: string; name: string; phone: string | null; balance: number; last_entry: string }
export interface TrialRow { account_id: string; code: string; name: string; type: string; kind: string; active: boolean; debit: number; credit: number; balance: number }
export interface ProfitLoss {
  from: string; to: string; income: { code: string; name: string; amount: number }[]; expenses: { code: string; name: string; amount: number }[];
  cost_of_sales: number; total_income: number; gross_profit: number; total_expenses: number; net_profit: number;
}
export interface Cheque {
  id: string; direction: 'received' | 'issued'; cheque_number: string; bank_name: string | null; amount: number; due_date: string;
  status: 'open' | 'cleared' | 'bounced' | 'void'; party: string | null; settled_on: string | null;
}
export interface PurchaseRow { id: string; purchase_no: number; purchase_date: string; supplier: string; reference: string | null; total_amount: number; paid_amount: number; status: string }
export interface SaleRow { id: string; order_number: string; purchased_at: string; customer: string | null; total_amount: number; status: string }
export interface LedgerRow { entry_id: string; entry_no: number; entry_date: string; kind: string; description: string; account_name: string; debit: number; credit: number; balance: number; opening: number }
export interface InvoiceView {
  invoice: { id: string; order_number: string; status: string; purchased_at: string; subtotal: number; discount_amount: number; shipping_cost: number; tax_amount: number; total_amount: number };
  seller: string; customer: { name: string; phone: string | null } | null;
  items: { name: string; sku: string; quantity: number; unit_price: number; discount_amount: number; amount: number }[];
  payments: { account: string; amount: number }[]; due: number;
}

const num = <T extends Record<string, unknown>>(row: T, keys: (keyof T)[]): T => {
  for (const k of keys) if (row[k] !== null && row[k] !== undefined) (row as Record<string, unknown>)[k as string] = Number(row[k]);
  return row;
};

// ---- reads ---------------------------------------------------------------------------------
export async function initBooks(db: PoolClient) {
  await db.query('SELECT public.acc_init()');
}

export async function getAccounts(db: PoolClient): Promise<Account[]> {
  return (await db.query('SELECT id, code, name, type, kind, is_system, active FROM public.acc_accounts ORDER BY code')).rows;
}

export async function getSuppliers(db: PoolClient): Promise<Supplier[]> {
  return (await db.query('SELECT id, name, phone, active FROM public.suppliers ORDER BY active DESC, name')).rows;
}

export async function getSaleProducts(db: PoolClient): Promise<SaleProduct[]> {
  return (await db.query(`SELECT p.id, p.sku, p.name, p.sale_price::float8 AS sale_price, p.cost_price::float8 AS cost_price,
      coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = p.seller_id AND e.product_id = p.id), 0)::int AS on_hand
    FROM public.products p WHERE p.is_active ORDER BY p.name`)).rows;
}

export async function getCustomerOptions(db: PoolClient): Promise<CustomerOption[]> {
  return (await db.query(`SELECT id, coalesce(nullif(btrim(concat_ws(' ', first_name, last_name)), ''), code) || ' (' || code || ')' AS label, phone
    FROM public.customers WHERE erased_at IS NULL ORDER BY first_name NULLS LAST, code LIMIT 2000`)).rows;
}

export async function getRecent(db: PoolClient, limit = 40): Promise<RecentEntry[]> {
  return (await db.query('SELECT *, entry_date::text AS entry_date, amount::float8 AS amount FROM public.acc_recent($1)', [limit])).rows;
}

export async function getMoneyBalances(db: PoolClient): Promise<MoneyBalance[]> {
  return (await db.query('SELECT account_id, code, name, kind, balance::float8 AS balance FROM public.acc_money_balances()')).rows;
}

export async function getPartyBalances(db: PoolClient): Promise<PartyBalance[]> {
  return (await db.query('SELECT party, party_id, name, phone, balance::float8 AS balance, last_entry::text FROM public.acc_party_balances()')).rows;
}

export async function getTrialBalance(db: PoolClient, to: string): Promise<TrialRow[]> {
  return (await db.query(`SELECT account_id, code, name, type, kind, active, debit::float8 AS debit, credit::float8 AS credit, balance::float8 AS balance
    FROM public.acc_trial_balance($1::date)`, [to])).rows;
}

export async function getProfitLoss(db: PoolClient, from: string, to: string): Promise<ProfitLoss> {
  const r = (await db.query('SELECT public.acc_profit_loss($1::date, $2::date) AS r', [from, to])).rows[0].r;
  return num(r, ['cost_of_sales', 'total_income', 'gross_profit', 'total_expenses', 'net_profit']);
}

export async function getCheques(db: PoolClient): Promise<Cheque[]> {
  return (await db.query(`SELECT ch.id, ch.direction, ch.cheque_number, ch.bank_name, ch.amount::float8 AS amount, ch.due_date::text, ch.status,
      coalesce(s.name, nullif(btrim(concat_ws(' ', c.first_name, c.last_name)), ''), c.code) AS party, ch.settled_on::text
    FROM public.acc_cheques ch
    LEFT JOIN public.customers c ON c.seller_id = ch.seller_id AND c.id = ch.customer_id
    LEFT JOIN public.suppliers s ON s.seller_id = ch.seller_id AND s.id = ch.supplier_id
    ORDER BY (ch.status = 'open') DESC, ch.due_date, ch.created_at DESC LIMIT 200`)).rows;
}

export async function getPurchases(db: PoolClient, limit = 30): Promise<PurchaseRow[]> {
  return (await db.query(`SELECT pu.id, pu.purchase_no, pu.purchase_date::text, s.name AS supplier, pu.reference, pu.total_amount::float8 AS total_amount,
      pu.paid_amount::float8 AS paid_amount, pu.status
    FROM public.acc_purchases pu JOIN public.suppliers s ON s.seller_id = pu.seller_id AND s.id = pu.supplier_id
    ORDER BY pu.purchase_no DESC LIMIT $1`, [limit])).rows;
}

export async function getSales(db: PoolClient, limit = 30): Promise<SaleRow[]> {
  return (await db.query(`SELECT i.id, i.order_number, i.purchased_at::text, coalesce(nullif(btrim(concat_ws(' ', c.first_name, c.last_name)), ''), c.code) AS customer,
      i.total_amount::float8 AS total_amount, i.status
    FROM public.invoices i LEFT JOIN public.customers c ON c.seller_id = i.seller_id AND c.id = i.customer_id
    WHERE i.posted_entry_id IS NOT NULL ORDER BY i.purchased_at DESC LIMIT $1`, [limit])).rows;
}

export async function getLedger(db: PoolClient, f: { account?: string; customer?: string; supplier?: string }, from: string, to: string): Promise<LedgerRow[]> {
  return (await db.query(`SELECT entry_id, entry_no, entry_date::text, kind, description, account_name, debit::float8 AS debit, credit::float8 AS credit,
      balance::float8 AS balance, opening::float8 AS opening FROM public.acc_ledger($1, $2, $3, $4::date, $5::date)`,
    [f.account ?? null, f.customer ?? null, f.supplier ?? null, from, to])).rows;
}

export async function getInvoiceView(db: PoolClient, id: string): Promise<InvoiceView | null> {
  return (await db.query('SELECT public.acc_invoice_view($1) AS r', [id])).rows[0]?.r ?? null;
}

export async function getLockDate(db: PoolClient): Promise<string | null> {
  return (await db.query('SELECT locked_until::text FROM public.acc_settings LIMIT 1')).rows[0]?.locked_until ?? null;
}

export async function getJournal(db: PoolClient, from: string, to: string) {
  return (await db.query(`SELECT entry_no, entry_date::text, kind, description, line_no, account_code, account_name, debit::float8 AS debit,
      credit::float8 AS credit, party, reverses_no FROM public.acc_journal($1::date, $2::date)`, [from, to])).rows as {
    entry_no: number; entry_date: string; kind: string; description: string; line_no: number; account_code: string; account_name: string;
    debit: number; credit: number; party: string | null; reverses_no: number | null;
  }[];
}

// ---- writes (each one function, one transaction, one balanced entry) ---------------------------
const call = async (db: PoolClient, fn: string, arg: unknown) => (await db.query(`SELECT public.${fn}($1::jsonb) AS r`, [JSON.stringify(arg)])).rows[0].r;

import { submitSale } from './sale';
export const postSale = (db: PoolClient, p: Record<string,unknown>) => submitSale(db,p,{type:'books'});
export const postPurchase = (db: PoolClient, p: unknown) => call(db, 'acc_purchase', p);
export const postExpense = (db: PoolClient, p: unknown) => call(db, 'acc_expense', p);
export const createRecurring = (db: PoolClient, p: unknown) => call(db, 'acc_create_recurring', p);
export const postMoney = (db: PoolClient, p: unknown) => call(db, 'acc_money', p);
export const postCheque = (db: PoolClient, p: unknown) => call(db, 'acc_cheque', p);
export const postOpening = (db: PoolClient, p: unknown) => call(db, 'acc_opening', p);
export const postStockCount = (db: PoolClient, p: unknown) => call(db, 'acc_stock_count', p);

export async function voidSale(db: PoolClient, id: string, mode: 'returned' | 'cancelled', reason: string) {
  return (await db.query('SELECT public.acc_void_sale($1, $2, $3) AS r', [id, mode, reason])).rows[0].r;
}
export async function voidPurchase(db: PoolClient, id: string, reason: string) {
  return (await db.query('SELECT public.acc_void_purchase($1, $2) AS r', [id, reason])).rows[0].r;
}
export async function settleCheque(db: PoolClient, id: string, action: 'clear' | 'bounce', account: string | null) {
  return (await db.query('SELECT public.acc_settle_cheque($1, $2, $3) AS r', [id, action, account])).rows[0].r;
}
export async function cashClose(db: PoolClient, account: string, counted: number) {
  return (await db.query('SELECT public.acc_cash_close($1, $2) AS r', [account, counted])).rows[0].r;
}
export async function reverseEntry(db: PoolClient, id: string, reason: string) {
  return (await db.query('SELECT public.acc_reverse_entry($1, $2) AS r', [id, reason])).rows[0].r;
}
export async function createSupplier(db: PoolClient, name: string, phone: string | null) {
  return (await db.query('SELECT public.acc_create_supplier($1, $2) AS r', [name, phone])).rows[0].r as string;
}
export async function createAccount(db: PoolClient, kind: string, name: string) {
  return (await db.query('SELECT public.acc_create_account($1, $2) AS r', [kind, name])).rows[0].r as string;
}
export async function voidCheque(db: PoolClient, id: string, reason: string) {
  return (await db.query('SELECT public.acc_void_cheque($1, $2) AS r', [id, reason])).rows[0].r;
}
export async function reconcileStock(db: PoolClient, key: string) {
  return (await db.query('SELECT public.acc_reconcile_stock($1) AS r', [key])).rows[0].r;
}
export async function getStockValue(db: PoolClient): Promise<{ stock_value: number; book_value: number; difference: number }> {
  return num((await db.query('SELECT public.acc_stock_value() AS r')).rows[0].r, ['stock_value', 'book_value', 'difference']);
}
export interface ImportedSummary { posted: number; not_in_books: number; errors: { invoice_id: string; order_number: string; error: string }[]; books_started_on: string }
export async function getImportedSummary(db: PoolClient): Promise<ImportedSummary> {
  return num((await db.query('SELECT public.acc_imported_summary() AS r')).rows[0].r, ['posted', 'not_in_books']);
}
export async function retryImported(db: PoolClient): Promise<number> {
  return Number((await db.query('SELECT public.acc_retry_imported() AS n')).rows[0].n);
}
export async function setLock(db: PoolClient, until: string) {
  await db.query('SELECT public.acc_set_lock($1::date)', [until]);
}

/** What the shop sees for a refusal (by key, so a URL can only show these texts; never the raw database message). */
export const ACC_ERRORS: Record<string, string> = {
  locked: 'دفاتر تا تاریخ قفل بسته شده‌اند؛ تاریخ سند را بعد از آن بگذارید.',
  future: 'تاریخ سند نمی‌تواند در آینده باشد.',
  credit_customer: 'برای فروش نسیه، مشتری را انتخاب کنید.',
  cash_only: 'این مشتری «فقط نقدی» است؛ فروش نسیه به او را فقط مالک ثبت می‌کند.',
  overpaid: 'مبلغ پرداختی از جمع فاکتور بیشتر است.',
  discount: 'تخفیف از مبلغ کالا بیشتر است یا قیمت نامعتبر است.',
  no_items: 'دست‌کم یک کالا اضافه کنید.',
  quantity: 'تعداد باید عدد صحیح مثبت باشد.',
  supplier: 'تأمین‌کننده را انتخاب کنید.',
  customer: 'مشتری را انتخاب کنید.',
  money_account: 'یک حساب صندوق، بانک یا کارت‌خوان فعال انتخاب کنید.',
  expense_account: 'یک حساب هزینه فعال انتخاب کنید.',
  paid_or_owed: 'یا حساب پرداخت را انتخاب کنید یا تأمین‌کننده (پرداخت بعداً).',
  same_account: 'دو حساب متفاوت انتخاب کنید.',
  amount: 'مبلغ نامعتبر است.',
  owner: 'این کار فقط با مالک فروشگاه است.',
  closed: 'این سند قبلاً بسته یا برگشت خورده است.',
  from_document: 'این سند را از خود فاکتور، خرید، چک یا شمارش برگردانید.',
  reason: 'دلیل را بنویسید.',
  nothing: 'هیچ مانده‌ای وارد نشده است.',
  lock_future: 'تاریخ قفل نمی‌تواند در آینده باشد.',
  cash_closed: 'صندوق امروز قبلاً بسته شده است.',
  duplicate: 'این مورد تکراری است.',
  supplier_invalid: 'نام یا شماره تأمین‌کننده نامعتبر است (نام تکراری هم مجاز نیست).',
  cheque_invalid: 'اطلاعات چک ناقص، تکراری یا نامعتبر است.',
  forbidden: 'اجازه این کار را ندارید.',
  not_found: 'مورد انتخاب‌شده پیدا نشد.',
  value: 'یکی از مقدارها (تاریخ یا عدد) نامعتبر است.',
  input: 'ورودی فرم ناقص است.',
  sold: 'کالاهای این خرید فروخته شده‌اند؛ ابطال ممکن نیست. به‌جای آن شمارش انبار یا خرید جدید ثبت کنید.',
  staff_date: 'کارمند فقط اسناد ۷ روز اخیر را ثبت می‌کند؛ تاریخ قدیمی‌تر را مالک ثبت کند.',
  failed: 'ثبت انجام نشد؛ ورودی‌ها را بررسی کنید.',
};

export function accountingError(e: unknown): keyof typeof ACC_ERRORS {
  const err = e as { code?: string; message?: string; constraint?: string };
  const m = err.message ?? '';
  const known: [RegExp, string][] = [
    [/locked until/, 'locked'], [/in the future/, 'future'], [/credit needs a customer/, 'credit_customer'], [/cash only: no sale on account/, 'cash_only'], [/paid more/, 'overpaid'],
    [/discount is larger|invalid price or discount/, 'discount'], [/at least one item/, 'no_items'],
    [/quantity|invalid opening stock|counted quantity/, 'quantity'], [/active supplier|choose the supplier|needs the supplier/, 'supplier'],
    [/choose the customer|needs the customer|unknown customer/, 'customer'], [/cash, bank or card-reader|active cash account/, 'money_account'],
    [/expense account/, 'expense_account'], [/paid from a money account/, 'paid_or_owed'], [/two different accounts/, 'same_account'],
    [/amount must be positive|cannot be negative|counted amount/, 'amount'], [/only the owner/, 'owner'],
    [/idempotency_key is required/, 'input'],
    [/already (reversed|void|returned|cancelled|cleared|bounced)|this invoice is already|this cheque is already|already void/, 'closed'],
    [/undo this from its document/, 'from_document'], [/reason is required/, 'reason'], [/nothing to open/, 'nothing'],
    [/lock date cannot be in the future/, 'lock_future'], [/already sold/, 'sold'], [/last 7 days/, 'staff_date'],
  ];
  for (const [re, key] of known) if (re.test(m)) return key;
  if (err.code === '23505') return err.constraint?.includes('cash_closes') ? 'cash_closed'
    : err.constraint?.includes('suppliers') ? 'supplier_invalid' : err.constraint?.includes('cheques') ? 'cheque_invalid' : 'duplicate';
  if (err.code === '23514' && err.constraint?.includes('suppliers')) return 'supplier_invalid';
  if (err.code === '23514' && err.constraint?.includes('acc_cheques')) return 'cheque_invalid';
  if (err.code === '42501') return 'forbidden';
  if (err.code === 'P0002') return 'not_found';
  if (err.code === '22P02' || err.code === '22007' || err.code === '22008') return 'value';
  return 'failed';
}

/** Recurring expenses (0069): booked by the nightly worker on their day of the Jalali month. Owner only. */
export interface RecurringRow { id: string; title: string; account: string; amount: number; day_of_month: number; source: string; active: boolean;
  last_period: string | null; last_error: string | null }
export async function getRecurring(db: PoolClient): Promise<RecurringRow[]> {
  return (await db.query(`SELECT r.id, r.title, a.name AS account, r.amount::float8 AS amount, r.day_of_month, coalesce(m.name, s.name) AS source,
      r.active, r.last_period, r.last_error
    FROM public.acc_recurring r JOIN public.acc_accounts a ON a.seller_id = r.seller_id AND a.id = r.expense_account_id
    LEFT JOIN public.acc_accounts m ON m.seller_id = r.seller_id AND m.id = r.paid_from
    LEFT JOIN public.suppliers s ON s.seller_id = r.seller_id AND s.id = r.supplier_id
    ORDER BY r.active DESC, r.day_of_month, r.title`)).rows;
}
export async function setRecurringActive(db: PoolClient, id: string, active: boolean) {
  await db.query('SELECT public.acc_set_recurring_active($1, $2)', [id, active]);
}

/** What waiting for credit sales and received cheques costs per customer at the monthly price rise (0111). Owner only. */
export interface CreditCostRow {
  customer_id: string; customer_name: string; phone: string | null; receivable: number; receivable_age_days: number | null;
  receivable_value_lost: number; open_cheques: number; open_cheques_amount: number; cheque_wait_days: number | null; cheque_value_lost: number;
  bounced_cheques: number; profit_365: number; total_cost: number; monthly_rate: number | null; rate_source: 'owner' | 'price_index' | 'none';
  verdict: 'credit_costs_more' | 'bounced' | 'watch' | 'ok';
  evidence: { surcharge_to_break_even: Record<'30' | '60' | '90', number> | null };
}

export async function getCreditCost(db: PoolClient, asOf: string, monthlyRate: number | null): Promise<CreditCostRow[]> {
  return (await db.query(`SELECT customer_id, customer_name, phone, receivable::float8 AS receivable, receivable_age_days::float8 AS receivable_age_days,
      receivable_value_lost::float8 AS receivable_value_lost, open_cheques, open_cheques_amount::float8 AS open_cheques_amount,
      cheque_wait_days::float8 AS cheque_wait_days, cheque_value_lost::float8 AS cheque_value_lost, bounced_cheques, profit_365::float8 AS profit_365,
      total_cost::float8 AS total_cost, monthly_rate::float8 AS monthly_rate, rate_source, verdict, evidence
    FROM public.credit_cost($1::date, $2)`, [asOf, monthlyRate])).rows;
}
