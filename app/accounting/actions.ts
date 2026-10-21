'use server';

import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import type { PoolClient } from 'pg';
import { getSessionClaims, type TenantClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { isoToJalali, jalaliToIso } from '@/lib/jalali.mjs';
import {
  accountingError, cashClose, createAccount, createSupplier, postCheque, postExpense, postMoney, postOpening, postPurchase, postSale,
  createRecurring, postStockCount, reconcileStock, setRecurringActive, retryImported, reverseEntry, setLock, settleCheque, voidCheque, voidPurchase, voidSale,
} from '@/modules/accounting';

// Every accounting form posts here. The database decides what is allowed (role, balance, lock date);
// the page shows only fixed messages by key (?ok= / ?err=), never text taken from the URL.
const TABS = ['sale', 'purchase', 'money', 'cheques', 'stock', 'docs', 'reports', 'setup'] as const;
type Tab = (typeof TABS)[number];
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const digits = (v: unknown) => String(v ?? '').trim().replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d))).replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)));
const amount = (v: unknown) => { const s = digits(v).replace(/[,،٬\s]/g, ''); return s === '' ? 0 : Number(s); };
const uuidOrNull = (v: unknown) => (UUID.test(String(v ?? '')) ? String(v) : null);
const text = (v: unknown, max = 200) => String(v ?? '').trim().slice(0, max);

/** A Jalali date "1405/07/29" (or ISO) -> ISO; empty -> today (the database decides). */
function isoDate(v: unknown): string | undefined {
  const s = digits(v);
  if (!s) return undefined;
  if (/^\d{4}-\d{2}-\d{2}$/.test(s)) return s;
  const m = s.match(/^(1[34]\d{2})[/.-](\d{1,2})[/.-](\d{1,2})$/);
  if (!m) throw Object.assign(new Error('bad date'), { code: '22007' });
  const [jy, jm, jd] = [Number(m[1]), Number(m[2]), Number(m[3])];
  const iso = jalaliToIso(jy, jm, jd);
  // a day that does not exist (1405/13/40, 1405/7/31) is refused, not rolled over into another date
  const back = isoToJalali(iso);
  if (jm < 1 || jm > 12 || jd < 1 || back.jy !== jy || back.jm !== jm || back.jd !== jd) throw Object.assign(new Error('bad date'), { code: '22007' });
  return iso;
}

async function run(tab: Tab, fn: (db: PoolClient, claims: TenantClaims) => Promise<string>) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  let ok: string;
  try {
    ok = await withTenant(claims, (db) => fn(db, claims));
  } catch (e) {
    const err = e as { code?: string; constraint?: string; message?: string };
    // the code and constraint always; the message (it may quote names or amounts) only outside production
    console.error(`accounting ${tab}: ${err.code ?? 'error'}${err.constraint ? ` ${err.constraint}` : ''}${process.env.NODE_ENV !== 'production' ? ` ${err.message}` : ''}`);
    redirect(`/accounting?tab=${tab}&err=${accountingError(e)}`);
  }
  revalidatePath('/accounting');
  redirect(`/accounting?tab=${tab}&${ok}`);
}

// ---- sale and purchase: the client builds the JSON (rows of items) --------------------------------
export async function saleAction(formData: FormData) {
  await run('sale', async (db) => {
    const p = JSON.parse(String(formData.get('payload') ?? '{}'));
    const r = await postSale(db, {
      idempotency_key: text(p.idempotency_key, 80), date: isoDate(p.date), customer_id: uuidOrNull(p.customer_id),
      items: (Array.isArray(p.items) ? p.items : []).slice(0, 100).map((i: Record<string, unknown>) => ({
        product_id: uuidOrNull(i.product_id), quantity: Math.trunc(amount(i.quantity)), unit_price: amount(i.unit_price), discount_amount: amount(i.discount_amount),
      })),
      discount_amount: amount(p.discount_amount), shipping: amount(p.shipping), tax: amount(p.tax),
      payments: (Array.isArray(p.payments) ? p.payments : []).slice(0, 10).map((x: Record<string, unknown>) => ({ account_id: uuidOrNull(x.account_id), amount: amount(x.amount) })),
      note: text(p.note),
    });
    return `ok=sale&inv=${r.invoice_id}`;
  });
}

export async function purchaseAction(formData: FormData) {
  await run('purchase', async (db) => {
    const p = JSON.parse(String(formData.get('payload') ?? '{}'));
    const r = await postPurchase(db, {
      idempotency_key: text(p.idempotency_key, 80), date: isoDate(p.date), supplier_id: uuidOrNull(p.supplier_id), reference: text(p.reference, 60),
      items: (Array.isArray(p.items) ? p.items : []).slice(0, 100).map((i: Record<string, unknown>) => ({
        product_id: uuidOrNull(i.product_id), quantity: Math.trunc(amount(i.quantity)), unit_cost: amount(i.unit_cost),
      })),
      shipping: amount(p.shipping), tax: amount(p.tax),
      payments: (Array.isArray(p.payments) ? p.payments : []).slice(0, 10).map((x: Record<string, unknown>) => ({ account_id: uuidOrNull(x.account_id), amount: amount(x.amount) })),
      note: text(p.note),
    });
    return `ok=purchase&n=${encodeURIComponent(String(r.purchase_no))}`;
  });
}

// ---- simple forms ----------------------------------------------------------------------------
export async function expenseAction(fd: FormData) {
  await run('money', async (db) => {
    const owed = fd.get('mode') === 'owed';
    await postExpense(db, { idempotency_key: text(fd.get('key'), 80), date: isoDate(fd.get('date')), account_id: uuidOrNull(fd.get('account_id')),
      amount: amount(fd.get('amount')), paid_from: owed ? null : uuidOrNull(fd.get('paid_from')), supplier_id: owed ? uuidOrNull(fd.get('supplier_id')) : null,
      note: text(fd.get('note')) });
    return 'ok=expense';
  });
}

export async function moneyAction(fd: FormData) {
  await run('money', async (db) => {
    const kind = String(fd.get('kind'));
    if (!['receipt', 'payment', 'transfer', 'capital', 'owner_draw'].includes(kind)) throw Object.assign(new Error('input'), { code: '22023' });
    await postMoney(db, { kind, idempotency_key: text(fd.get('key'), 80), date: isoDate(fd.get('date')), amount: amount(fd.get('amount')),
      account_id: uuidOrNull(fd.get('account_id')), to_account_id: uuidOrNull(fd.get('to_account_id')), customer_id: uuidOrNull(fd.get('customer_id')),
      supplier_id: uuidOrNull(fd.get('supplier_id')), note: text(fd.get('note')), fee: kind === 'transfer' ? amount(fd.get('fee')) : 0 });
    return `ok=${kind}`;
  });
}

export async function chequeAction(fd: FormData) {
  await run('cheques', async (db) => {
    const direction = fd.get('direction') === 'issued' ? 'issued' : 'received';
    await postCheque(db, { direction, idempotency_key: text(fd.get('key'), 80), date: isoDate(fd.get('date')), cheque_number: digits(fd.get('cheque_number')).slice(0, 40),
      bank_name: text(fd.get('bank_name'), 60), amount: amount(fd.get('amount')), due_date: isoDate(fd.get('due_date')),
      customer_id: direction === 'received' ? uuidOrNull(fd.get('customer_id')) : null, supplier_id: direction === 'issued' ? uuidOrNull(fd.get('supplier_id')) : null });
    return 'ok=cheque';
  });
}

export async function settleChequeAction(fd: FormData) {
  await run('cheques', async (db) => {
    const action = fd.get('action') === 'bounce' ? 'bounce' : 'clear';
    await settleCheque(db, String(uuidOrNull(fd.get('id'))), action, uuidOrNull(fd.get('account_id')));
    return `ok=cheque_${action}`;
  });
}

export async function stockCountAction(fd: FormData) {
  await run('stock', async (db) => {
    const r = await postStockCount(db, { idempotency_key: text(fd.get('key'), 80), product_id: uuidOrNull(fd.get('product_id')),
      counted: Math.trunc(amount(fd.get('counted'))), note: text(fd.get('note')) });
    return `ok=count&d=${Number(r.difference) || 0}`;
  });
}

export async function cashCloseAction(fd: FormData) {
  await run('stock', async (db) => {
    const r = await cashClose(db, String(uuidOrNull(fd.get('account_id'))), amount(fd.get('counted')));
    return `ok=close&d=${Number(r.difference) || 0}`;
  });
}

export async function supplierAction(fd: FormData) {
  const back = (TABS as readonly string[]).includes(String(fd.get('back'))) ? (String(fd.get('back')) as Tab) : 'purchase';
  await run(back, async (db) => {
    await createSupplier(db, text(fd.get('name'), 80), digits(fd.get('phone')).replace(/[\s-]/g, '') || null);
    return 'ok=supplier';
  });
}

// ---- owner -----------------------------------------------------------------------------------
export async function voidSaleAction(fd: FormData) {
  await run('docs', async (db) => {
    const mode = fd.get('mode') === 'cancelled' ? 'cancelled' : 'returned';
    await voidSale(db, String(uuidOrNull(fd.get('id'))), mode, text(fd.get('reason')));
    return `ok=${mode}`;
  });
}

export async function voidPurchaseAction(fd: FormData) {
  await run('docs', async (db) => {
    await voidPurchase(db, String(uuidOrNull(fd.get('id'))), text(fd.get('reason')));
    return 'ok=purchase_void';
  });
}

export async function reverseEntryAction(fd: FormData) {
  await run('docs', async (db) => {
    await reverseEntry(db, String(uuidOrNull(fd.get('id'))), text(fd.get('reason')));
    return 'ok=reversed';
  });
}

export async function accountAction(fd: FormData) {
  await run('setup', async (db) => {
    const kind = String(fd.get('kind'));
    await createAccount(db, ['cash', 'bank', 'pos', 'expense'].includes(kind) ? kind : 'x', text(fd.get('name'), 80));
    return 'ok=account';
  });
}

export async function lockAction(fd: FormData) {
  await run('setup', async (db) => {
    const d = isoDate(fd.get('until'));
    if (!d) throw Object.assign(new Error('bad date'), { code: '22007' });
    await setLock(db, d);
    return 'ok=lock';
  });
}

export async function openingAction(fd: FormData) {
  await run('setup', async (db) => {
    const p = JSON.parse(String(fd.get('payload') ?? '{}'));
    const rows = (k: string, idKey: string, extra: (x: Record<string, unknown>) => Record<string, unknown>) =>
      (Array.isArray(p[k]) ? p[k] : []).slice(0, 500).map((x: Record<string, unknown>) => ({ [idKey]: uuidOrNull(x[idKey]), ...extra(x) }));
    await postOpening(db, {
      idempotency_key: text(p.idempotency_key, 80), date: isoDate(p.date),
      money: rows('money', 'account_id', (x) => ({ amount: amount(x.amount) })),
      customers: rows('customers', 'customer_id', (x) => ({ amount: amount(x.amount) })),
      suppliers: rows('suppliers', 'supplier_id', (x) => ({ amount: amount(x.amount) })),
      stock: rows('stock', 'product_id', (x) => ({ quantity: Math.trunc(amount(x.quantity)), unit_cost: amount(x.unit_cost) })),
    });
    return 'ok=opening';
  });
}

export async function voidChequeAction(fd: FormData) {
  await run('cheques', async (db) => {
    await voidCheque(db, String(uuidOrNull(fd.get('id'))), text(fd.get('reason')));
    return 'ok=cheque_void';
  });
}

/** Owner: book the difference between the stock (at average cost) and the inventory account. */
export async function reconcileStockAction(fd: FormData) {
  await run('reports', async (db) => {
    await reconcileStock(db, text(fd.get('key'), 80));
    return 'ok=reconciled';
  });
}

/** Owner: book again the imported sales that could not be booked (e.g. after moving the lock date). */
export async function retryImportedAction() {
  await run('reports', async (db) => `ok=retried&d=${await retryImported(db)}`);
}

/** Owner: a fixed monthly expense the worker books by itself (rent, salary, internet). */
export async function recurringAction(fd: FormData) {
  await run('setup', async (db) => {
    const owed = fd.get('mode') === 'owed';
    await createRecurring(db, { title: text(fd.get('title'), 80), account_id: uuidOrNull(fd.get('account_id')), amount: amount(fd.get('amount')),
      day: digits(fd.get('day')).replace(/\D/g, '').slice(0, 2), paid_from: owed ? null : uuidOrNull(fd.get('paid_from')), supplier_id: owed ? uuidOrNull(fd.get('supplier_id')) : null });
    return 'ok=recurring';
  });
}

export async function recurringActiveAction(fd: FormData) {
  await run('setup', async (db) => {
    await setRecurringActive(db, String(uuidOrNull(fd.get('id'))), fd.get('active') === 'true');
    return 'ok=recurring_state';
  });
}
