import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { PlainSummary } from '../plain-summary';
import { explainBooks } from '@/lib/explain.mjs';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faDec, faInt, faPct } from '@/lib/format';
import { isoToJalali, jalaliToIso } from '@/lib/jalali.mjs';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';
import {
  ACC_ERRORS, getAccounts, getCheques, getCreditCost, getCustomerOptions, getLedger, getLockDate, getMoneyBalances, getPartyBalances, getProfitLoss,
  type CreditCostRow, getImportedSummary, getPurchases, getRecurring, getRecent, getSaleProducts, getSales, getStockValue, getSuppliers, getTrialBalance, initBooks,
} from '@/modules/accounting';
import {
  accountAction, cashCloseAction, recurringActiveAction, chequeAction, lockAction, moneyAction, reconcileStockAction, retryImportedAction, reverseEntryAction, settleChequeAction,
  stockCountAction, supplierAction, voidChequeAction, voidPurchaseAction, voidSaleAction,
} from './actions';
import { productSaveAction } from '../actions';
import { OpeningForm, PurchaseForm, SaleForm } from './forms';
import { Findings } from '../finding';
import { insightCards } from '../insight-findings';
import { getOpenInsights } from '@/modules/insights';
import { AmountField, ConfirmSubmit, ExpenseForm, JalaliDateField, RecurringForm, TransferForm } from './inputs';
import { FilterLink } from '../filter-link';

export const dynamic = 'force-dynamic';

const TABS = [
  ['sale', 'فروش'], ['purchase', 'خرید'], ['money', 'دریافت و پرداخت'], ['cheques', 'چک‌ها'], ['stock', 'انبار و صندوق'],
  ['docs', 'اسناد'], ['reports', 'گزارش‌ها'], ['setup', 'تنظیمات دفاتر'],
] as const;
const OWNER_TABS = new Set(['reports', 'setup']);
/** the chart of accounts' «کسری و اضافی انبار» (0060): a negative amount is a stock count surplus */
const STOCK_ADJUST_CODE = '5102';
const KIND_FA: Record<string, string> = {
  sale: 'فروش', purchase: 'خرید', expense: 'هزینه', receipt: 'دریافت', payment: 'پرداخت', transfer: 'انتقال', cheque: 'چک',
  opening: 'افتتاحیه', stock_adjustment: 'شمارش انبار', cash_close: 'بستن صندوق', capital: 'آورده', owner_draw: 'برداشت', reversal: 'برگشت',
};
const OK_FA: Record<string, string> = {
  sale: 'فاکتور فروش ثبت شد.', purchase: 'خرید ثبت شد.', expense: 'هزینه ثبت شد.', receipt: 'دریافت از مشتری ثبت شد.', payment: 'پرداخت ثبت شد.',
  transfer: 'انتقال ثبت شد.', capital: 'آورده ثبت شد.', owner_draw: 'برداشت مالک ثبت شد.', cheque: 'چک ثبت شد.', cheque_clear: 'وصول چک ثبت شد.',
  cheque_bounce: 'برگشت چک ثبت شد؛ بدهی به حساب طرف برگشت.', count: 'شمارش ثبت شد.', close: 'صندوق بسته شد.', supplier: 'تأمین‌کننده اضافه شد.', recurring: 'هزینه ثابت ذخیره شد؛ از این پس خودکار ثبت می‌شود.', recurring_state: 'وضعیت هزینه ثابت تغییر کرد.',
  returned: 'مرجوعی ثبت شد: کالا به انبار و پول از همان حساب‌ها برگشت.', cancelled: 'فاکتور ابطال شد.', purchase_void: 'خرید ابطال شد.',
  reversed: 'سند برگشت خورد.', account: 'حساب اضافه شد.', lock: 'تاریخ قفل دفاتر ثبت شد.', opening: 'مانده‌های افتتاحیه ثبت شد.',
  cheque_void: 'چک باطل شد.', reconciled: 'حساب موجودی کالا با انبار تطبیق داده شد.', retried: 'فروش‌های واردشده دوباره ثبت شدند.',
};
// only the fixed texts: a key like "__proto__" or "constructor" finds nothing
const pick = (table: Record<string, string>, k?: string) => (k && Object.hasOwn(table, k) ? table[k] : null);
const REVERSIBLE = new Set(['expense', 'receipt', 'payment', 'transfer', 'capital', 'owner_draw']);

const tm = (v: number) => `${faInt(v)} تومان`;
const jalaliText = (iso: string) => { const j = isoToJalali(iso); return `${j.jy}/${j.jm}/${j.jd}`; };
function toIso(v: string | undefined, fallback: string): string {
  const s = (v ?? '').replace(FA_DIGITS, latinDigit);
  const m = s.match(/^(1[34]\d{2})[/.-](\d{1,2})[/.-](\d{1,2})$/);
  return m ? jalaliToIso(Number(m[1]), Number(m[2]), Number(m[3])) : /^\d{4}-\d{2}-\d{2}$/.test(s) ? s : fallback;
}

type SP = Promise<Record<string, string | undefined>>;

/** Accounting for a micro business: one place for the daily books. */
export default async function AccountingPage({ searchParams }: { searchParams: SP }) {
  const claims = await getSessionClaims('/accounting');
  if (!claims) redirect('/');
  const sp = await searchParams;
  const owner = claims.seller_role === 'owner';
  const requested = TABS.find(([t]) => t === sp.tab)?.[0] ?? 'sale';
  const tab = !owner && OWNER_TABS.has(requested) ? 'sale' : requested;
  const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date());
  const tj = isoToJalali(today);
  const monthStart = jalaliToIso(tj.jy, tj.jm, 1);
  const from = toIso(sp.from, monthStart), to = toIso(sp.to, today);
  // the owner's monthly price rise for the cost of credit (percent, 0-20); empty = the store's own price index
  const rateIn = Number((sp.rate ?? '').replace(FA_DIGITS, latinDigit).replace('٫', '.'));
  const rate = sp.rate && Number.isFinite(rateIn) && rateIn >= 0 && rateIn <= 20 ? rateIn / 100 : null;
  const key = randomUUID();   // one per render: a double submit of the same form is the same document

  // 0184: a supporter on «پایه» (or without the owner's permission) watches and enters nothing: no forms here
  if (claims.seller_role === 'support' && !(await withTenant(claims, async (db) => (await db.query('SELECT public.can_enter_data() AS ok')).rows[0].ok === true))) {
    return (
      <main className="shell">
        <header className="topbar"><div><h1>حسابداری</h1></div></header>
        <p className="notice">مربی این فروشگاه ناظر است و در حسابداری چیزی ثبت نمی‌کند. برای ورود داده به مجوز مالک نیاز دارید.</p>
      </main>
    );
  }
  const d = await withTenant(claims, async (db) => {
    await initBooks(db);
    const accounts = await getAccounts(db);
    const base = { accounts, suppliers: await getSuppliers(db) };
    if (tab === 'sale') return { ...base, products: await getSaleProducts(db), customers: await getCustomerOptions(db), sales: await getSales(db, 15) };
    if (tab === 'purchase') return { ...base, products: await getSaleProducts(db), purchases: await getPurchases(db, 15) };
    if (tab === 'money') return { ...base, customers: await getCustomerOptions(db), balances: await getMoneyBalances(db) };
    if (tab === 'cheques') return { ...base, customers: await getCustomerOptions(db), cheques: await getCheques(db) };
    if (tab === 'stock') return { ...base, products: await getSaleProducts(db), balances: await getMoneyBalances(db) };
    if (tab === 'docs') return { ...base, recent: await getRecent(db, 50), sales: await getSales(db, 30), purchases: await getPurchases(db, 30) };
    if (tab === 'reports') {
      const stock = await getStockValue(db);
      const imported = await getImportedSummary(db);
      const ledgerKey = sp.ledger?.match(/^(customer|supplier|account):([0-9a-f-]{36})$/i);
      return {
        ...base, stock, imported, pl: await getProfitLoss(db, from, to), balances: await getMoneyBalances(db), parties: await getPartyBalances(db),
        trial: await getTrialBalance(db, to), credit: await getCreditCost(db, today, rate), insights: await getOpenInsights(db),
        ledger: ledgerKey ? { kind: ledgerKey[1], id: ledgerKey[2], rows: await getLedger(db, { [ledgerKey[1]]: ledgerKey[2] }, from, to) } : null,
      };
    }
    return { ...base, products: await getSaleProducts(db), customers: await getCustomerOptions(db), lock: await getLockDate(db), recurring: await getRecurring(db) };
  });

  const allMoney = d.accounts.filter((a) => ['cash', 'bank', 'pos'].includes(a.kind) && a.active).map((a) => ({ id: a.id, name: a.name, kind: a.kind, code: a.code }));
  // the clearing accounts of imported sales (1107 gateway, 1108 courier) are for transfers to the bank, not a way a customer pays at the counter
  const money = allMoney.filter((a) => a.code !== '1107' && a.code !== '1108');
  const expenseAccounts = d.accounts.filter((a) => a.kind === 'expense' && a.active);
  const supplierOpts = d.suppliers.filter((s) => s.active).map((s) => ({ id: s.id, label: s.name }));
  const okText = pick(OK_FA, sp.ok);
  const errText = pick(ACC_ERRORS, sp.err);
  // the average cost is the owner's: staff record purchases with the supplier's price, not the book cost
  const products = 'products' in d ? (owner ? d.products : d.products.map((p) => ({ ...p, cost_price: 0 }))) : [];
  const diff = Number(sp.d ?? 0);

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>حسابداری</h1>
          <div className="muted">فروش، خرید، هزینه و صندوق فروشگاه در یک جا · اشتباه پاک نمی‌شود، با «برگشت» اصلاح می‌شود</div>
        </div>
      </header>

      <nav className="acc-tabs" aria-label="بخش‌های حسابداری">
        {TABS.filter(([t]) => owner || !OWNER_TABS.has(t)).map(([t, label]) => (
          <FilterLink key={t} href={`/accounting?tab=${t}`} className={`btn${t === tab ? ' btn-primary' : ''}`} aria-current={t === tab ? 'page' : undefined}>{label}</FilterLink>
        ))}
      </nav>

      {okText && (
        <p className="notice" role="status">
          {okText}
          {sp.ok === 'sale' && sp.inv && /^[0-9a-f-]{36}$/i.test(sp.inv) && <> <Link href={`/accounting/invoices/${sp.inv}`}>چاپ فاکتور</Link></>}
          {(sp.ok === 'count' || sp.ok === 'close') && Number.isFinite(diff) && <> اختلاف: {faInt(diff)}{sp.ok === 'close' ? ' تومان' : ' عدد'}</>}
          {sp.ok === 'retried' && Number.isFinite(diff) && <> ({faInt(diff)} مورد)</>}
        </p>
      )}
      {errText && <p className="notice danger-notice" role="alert">{errText}</p>}

      {tab === 'sale' && 'products' in d && 'customers' in d && 'sales' in d && (
        <section className="section" aria-labelledby="sale-h">
          <div className="section-head"><h2 id="sale-h">فاکتور فروش</h2><span className="muted">سود هر فروش با میانگین قیمت خرید کالا حساب می‌شود</span></div>
          <div className="card"><div className="card-body">
            <SaleForm key={sp.inv ?? 'new'} products={products} customers={d.customers} money={money} />
          </div></div>
          <h3>فروش‌های اخیر</h3>
          <SalesTable sales={d.sales} />
        </section>
      )}

      {tab === 'purchase' && 'products' in d && 'purchases' in d && (
        <section className="section" aria-labelledby="pu-h">
          <div className="section-head"><h2 id="pu-h">خرید از تأمین‌کننده</h2><span className="muted">کالا به انبار می‌رود و میانگین قیمت خرید به‌روز می‌شود</span></div>
          <div className="card"><div className="card-body"><PurchaseForm key={sp.n ?? sp.product ?? 'new'} products={products} suppliers={supplierOpts} money={money}
            preselect={sp.product && /^[0-9a-f-]{36}$/i.test(sp.product) ? sp.product : undefined} /></div></div>
          {owner && (
            <details className="card">
              <summary className="card-body"><strong>+ کالای تازه برای این خرید</strong> <span className="muted">(بعد از افزودن، در ردیف اول همین فرم می‌آید)</span></summary>
              <form action={productSaveAction} className="card-body sell-form" style={{ paddingBlockStart: 0 }}>
                <input type="hidden" name="back" value="purchase" />
                <label>نام کالا<input name="name" required minLength={2} maxLength={120} /></label>
                <label>کد کالا (اختیاری)<input name="sku" maxLength={40} dir="ltr" /></label>
                <label>دسته (اختیاری)<input name="category" maxLength={80} /></label>
                <label>قیمت فروش (تومان)<input name="sale_price" inputMode="numeric" required dir="ltr" /></label>
                <label>قیمت خرید همین خرید (تومان)<input name="cost_price" inputMode="numeric" required dir="ltr" /></label>
                <p className="muted" style={{ margin: 0 }}>موجودی را همین فاکتور خرید اضافه می‌کند؛ اینجا وارد نکنید.</p>
                <button type="submit" className="btn">افزودن کالا</button>
              </form>
            </details>
          )}
          <SupplierForm back="purchase" />
          <h3>خریدهای اخیر</h3>
          {owner ? <PurchasesTable purchases={d.purchases} /> : <p className="muted">فهرست و قیمت خریدها را فقط مالک می‌بیند.</p>}
        </section>
      )}

      {tab === 'money' && 'customers' in d && 'balances' in d && (
        <section className="section" aria-labelledby="money-h">
          <div className="section-head"><h2 id="money-h">دریافت و پرداخت</h2></div>
          <Balances balances={d.balances} />
          <div className="acc-cards">
            <ExpenseForm formKey={`exp-${key}`} expenseAccounts={expenseAccounts.map((a) => ({ id: a.id, label: a.name }))}
              money={money.map((m) => ({ id: m.id, label: m.name }))} suppliers={supplierOpts} />
            <form id="receipt" action={moneyAction} className="card card-body acc-form">
              <h3>دریافت از مشتری</h3>
              <input type="hidden" name="kind" value="receipt" /><input type="hidden" name="key" value={`rec-${key}`} />
              <Select name="customer_id" label="مشتری" options={d.customers.map((c) => ({ id: c.id, label: c.label }))} />
              <Amount name="amount" label="مبلغ" />
              <Select name="account_id" label="به حساب" options={money.map((m) => ({ id: m.id, label: m.name }))} />
              <Note /><DateInput />
              <button className="btn btn-primary" type="submit">ثبت دریافت</button>
            </form>
            <form action={moneyAction} className="card card-body acc-form">
              <h3>پرداخت به تأمین‌کننده</h3>
              <input type="hidden" name="kind" value="payment" /><input type="hidden" name="key" value={`pay-${key}`} />
              <Select name="supplier_id" label="تأمین‌کننده" options={supplierOpts} />
              <Amount name="amount" label="مبلغ" />
              <Select name="account_id" label="از حساب" options={money.map((m) => ({ id: m.id, label: m.name }))} />
              <Note /><DateInput />
              <button className="btn btn-primary" type="submit">ثبت پرداخت</button>
            </form>
            <TransferForm key={`tr-${key}`} formKey={`tr-${key}`} to={money.map((m) => ({ id: m.id, label: m.name }))}
              from={allMoney.map((m) => ({ id: m.id, label: m.name, balance: d.balances.find((b) => b.account_id === m.id)?.balance ?? 0 }))} />
            {owner && (
              <form action={moneyAction} className="card card-body acc-form">
                <h3>آورده یا برداشت مالک</h3>
                <input type="hidden" name="key" value={`own-${key}`} />
                <label className="acc-field"><span>نوع</span>
                  <select name="kind" className="input"><option value="capital">آورده سرمایه</option><option value="owner_draw">برداشت مالک</option></select></label>
                <Amount name="amount" label="مبلغ" />
                <Select name="account_id" label="حساب" options={money.map((m) => ({ id: m.id, label: m.name }))} />
                <Note /><DateInput />
                <button className="btn btn-primary" type="submit">ثبت</button>
              </form>
            )}
          </div>
        </section>
      )}

      {tab === 'cheques' && 'cheques' in d && 'customers' in d && (
        <section className="section" aria-labelledby="ch-h">
          <div className="section-head"><h2 id="ch-h">چک‌ها</h2><span className="muted">چک‌های باز به ترتیب سررسید</span></div>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>نوع</th><th>شماره</th><th>طرف حساب</th><th className="num">مبلغ</th><th>سررسید</th><th>وضعیت</th><th /></tr></thead>
            <tbody>
              {d.cheques.length === 0 && <tr><td colSpan={7} className="empty">چکی ثبت نشده است.</td></tr>}
              {d.cheques.map((c) => {
                const days = Math.round((Date.parse(c.due_date) - Date.parse(today)) / 864e5);
                return (
                  <tr key={c.id}>
                    <td>{c.direction === 'received' ? 'دریافتی' : 'صادره'}</td><td dir="ltr">{c.cheque_number}{c.bank_name ? ` · ${c.bank_name}` : ''}</td>
                    <td>{c.party ?? '—'}</td><td className="num">{faInt(c.amount)}</td>
                    <td>{faDate(c.due_date)}{c.status === 'open' && <span className={days <= 3 ? ' danger-text' : ' muted'}> ({days >= 0 ? `${faInt(days)} روز مانده` : `${faInt(-days)} روز گذشته`})</span>}</td>
                    <td>{c.status === 'open' ? 'باز' : c.status === 'cleared' ? `وصول ${faDate(c.settled_on)}` : c.status === 'void' ? 'باطل' : `برگشتی ${faDate(c.settled_on)}`}</td>
                    <td>{c.status === 'open' && (
                      <div className="inline-form">
                        <form action={settleChequeAction} className="inline-form">
                          <input type="hidden" name="id" value={c.id} /><input type="hidden" name="action" value="clear" />
                          <select name="account_id" className="input" aria-label="حساب وصول">{money.filter((m) => m.kind !== 'cash' || c.direction === 'received').map((m) => <option key={m.id} value={m.id}>{m.name}</option>)}</select>
                          <button className="btn" type="submit">وصول شد</button>
                        </form>
                        {owner && (
                          <form action={settleChequeAction}><input type="hidden" name="id" value={c.id} /><input type="hidden" name="action" value="bounce" />
                            <ConfirmSubmit label="برگشت خورد" message={`چک ${c.cheque_number} به مبلغ ${faInt(c.amount)} تومان برگشت خورده ثبت شود؟ مبلغ دوباره به حساب ${c.party ?? 'طرف حساب'} برمی‌گردد.`} /></form>
                        )}
                        {owner && (
                          <form action={voidChequeAction} className="inline-form"><input type="hidden" name="id" value={c.id} />
                            <input type="hidden" name="reason" value="ابطال چک ثبت‌شده به اشتباه" />
                            <ConfirmSubmit label="ابطال (ثبت اشتباه)" message={`چک ${c.cheque_number} از دفاتر حذف شود؟ (با سند برگشت؛ فقط برای ثبت اشتباه)`} /></form>
                        )}
                      </div>
                    )}</td>
                  </tr>
                );
              })}
            </tbody>
          </table></div></div>
          <div className="acc-cards">
            <form action={chequeAction} className="card card-body acc-form">
              <h3>چک دریافتی از مشتری</h3>
              <input type="hidden" name="direction" value="received" /><input type="hidden" name="key" value={`chr-${key}`} />
              <Select name="customer_id" label="مشتری" options={d.customers.map((c) => ({ id: c.id, label: c.label }))} />
              <ChequeFields />
              <button className="btn btn-primary" type="submit">ثبت چک دریافتی</button>
            </form>
            <form action={chequeAction} className="card card-body acc-form">
              <h3>چک صادره به تأمین‌کننده</h3>
              <input type="hidden" name="direction" value="issued" /><input type="hidden" name="key" value={`chi-${key}`} />
              <Select name="supplier_id" label="تأمین‌کننده" options={supplierOpts} />
              <ChequeFields />
              <button className="btn btn-primary" type="submit">ثبت چک صادره</button>
            </form>
          </div>
        </section>
      )}

      {tab === 'stock' && 'products' in d && 'balances' in d && (
        <section className="section" aria-labelledby="st-h">
          <div className="section-head"><h2 id="st-h">انبار و صندوق</h2></div>
          <div className="acc-cards">
            <form action={stockCountAction} className="card card-body acc-form">
              <h3>شمارش انبار</h3>
              <p className="muted">تعداد واقعی را بنویسید؛ اختلاف با بهای میانگین در «کسری و اضافی انبار» ثبت می‌شود.</p>
              <input type="hidden" name="key" value={`cnt-${key}`} />
              <Select name="product_id" label="کالا" options={d.products.map((p) => ({ id: p.id, label: `${p.name} (${p.sku}) · در سیستم ${faInt(p.on_hand)}` }))} />
              <Amount name="counted" label="تعداد شمرده‌شده" /><Note />
              <button className="btn btn-primary" type="submit">ثبت شمارش</button>
            </form>
            <form action={cashCloseAction} className="card card-body acc-form">
              <h3>بستن صندوق</h3>
              <p className="muted">پول نقد شمرده‌شده را بنویسید؛ کسری یا اضافه ثبت می‌شود.</p>
              <Select name="account_id" label="صندوق" options={d.balances.filter((b) => b.kind === 'cash').map((b) => ({ id: b.account_id, label: `${b.name} · در دفتر ${tm(b.balance)}` }))} />
              <Amount name="counted" label="مبلغ شمرده‌شده" />
              <button className="btn btn-primary" type="submit">بستن صندوق امروز</button>
            </form>
          </div>
        </section>
      )}

      {tab === 'docs' && 'recent' in d && 'sales' in d && 'purchases' in d && (
        <section className="section" aria-labelledby="docs-h">
          <div className="section-head"><h2 id="docs-h">اسناد</h2><span className="muted">{owner ? 'همه اسناد' : 'اسنادی که خودتان ثبت کرده‌اید'}</span></div>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th className="num">شماره</th><th>تاریخ</th><th>نوع</th><th>شرح</th><th className="num">مبلغ</th><th /></tr></thead>
            <tbody>
              {d.recent.length === 0 && <tr><td colSpan={6} className="empty">هنوز سندی ثبت نشده است.</td></tr>}
              {d.recent.map((e) => (
                <tr key={e.entry_id}>
                  <td className="num">{faInt(e.entry_no)}</td><td>{faDate(e.entry_date)}</td><td>{KIND_FA[e.kind] ?? e.kind}</td>
                  <td className="wrap">{e.description}{e.reversed && <span className="muted"> · برگشت خورده</span>}</td><td className="num">{faInt(e.amount)}</td>
                  <td>
                    {e.source_type === 'invoice' && e.kind === 'sale' && e.source_id && <Link href={`/accounting/invoices/${e.source_id}`}>چاپ</Link>}
                    {owner && REVERSIBLE.has(e.kind) && !e.reversed && (
                      <form action={reverseEntryAction} className="inline-form"><input type="hidden" name="id" value={e.entry_id} />
                        <input name="reason" className="input" placeholder="دلیل برگشت" required minLength={3} aria-label={`دلیل برگشت سند ${e.entry_no}`} />
                        <ConfirmSubmit label="برگشت سند" message={`سند ${e.entry_no} (${e.description}) با یک سند برگشت خنثی شود؟`} /></form>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table></div></div>
          {owner && (
            <>
              <h3>مرجوعی یا ابطال فاکتور فروش</h3>
              <SalesTable sales={d.sales} withVoid />
              <h3>ابطال خرید</h3>
              <PurchasesTable purchases={d.purchases} withVoid />
            </>
          )}
        </section>
      )}

      {tab === 'reports' && owner && 'insights' in d && (
        <Findings id="find-h" title="نسیه و چک" empty="نسیه یا چکی نیست که هزینه‌اش بیش از سود مشتری باشد.">
          {insightCards(d.insights, ['credit'], owner, '/accounting?tab=reports')}
        </Findings>
      )}
      {tab === 'reports' && owner && 'pl' in d && 'trial' in d && 'parties' in d && 'balances' in d && (
        <section className="section" aria-labelledby="rep-h">
          <div className="section-head"><h2 id="rep-h">گزارش‌ها</h2>
            <form className="inline-form" method="get" action="/accounting">
              <input type="hidden" name="tab" value="reports" />
              <JalaliDateField id="rep-from" label="از" name="from" defaultValue={jalaliText(from)} years={[-2, -1, 0]} required />
              <JalaliDateField id="rep-to" label="تا" name="to" defaultValue={jalaliText(to)} years={[-2, -1, 0]} required />
              <button className="btn" type="submit">نمایش</button>
            </form>
          </div>
          {(() => {
            // the period in words, and any line a non-accountant would misread (a stock count surplus makes «هزینه‌ها» negative)
            const b = explainBooks({ revenue: d.pl.total_income, cogs: d.pl.cost_of_sales, expenses: d.pl.total_expenses, net: d.pl.net_profit,
              adjustments: d.pl.expenses.find((x) => x.code === STOCK_ADJUST_CODE)?.amount ?? 0 });
            return <PlainSummary title={`${faDate(from)} تا ${faDate(to)} به زبان ساده`} tone={b.tone} headline={b.headline} reasons={b.notes} />;
          })()}
          <div className="kpi-grid">
            <div className="kpi"><div className="kpi-label">فروش و درآمد</div><div className="kpi-value">{faInt(d.pl.total_income)}</div></div>
            <div className="kpi"><div className="kpi-label">بهای تمام‌شده کالای فروش‌رفته</div><div className="kpi-value">{faInt(d.pl.cost_of_sales)}</div></div>
            <div className="kpi"><div className="kpi-label">سود ناخالص</div><div className="kpi-value">{faInt(d.pl.gross_profit)}</div></div>
            <div className="kpi"><div className="kpi-label">هزینه‌ها</div><div className="kpi-value">{faInt(d.pl.total_expenses)}</div></div>
            <div className="kpi"><div className="kpi-label">سود خالص دوره</div><div className={`kpi-value${d.pl.net_profit < 0 ? ' danger-text' : ''}`}>{faInt(d.pl.net_profit)}</div>
              <div className="kpi-note">{faDate(from)} تا {faDate(to)} · تومان</div></div>
          </div>
          {d.pl.expenses.length > 0 && (
            <div className="card" style={{ marginBlockStart: 12 }}><div className="table-wrap"><table className="table-stack">
              <thead><tr><th>هزینه</th><th className="num">مبلغ</th></tr></thead>
              <tbody>{d.pl.expenses.map((x) => <tr key={x.code}><td>{x.name}</td><td className="num">{faInt(x.amount)}</td></tr>)}</tbody>
            </table></div></div>
          )}
          <h3>موجودی حساب‌ها</h3>
          <Balances balances={d.balances} />
          <div className="card" style={{ marginBlockStart: 12 }}><div className="card-body">
            ارزش کالای انبار (با میانگین قیمت خرید): <b>{tm(d.stock.stock_value)}</b> · در دفاتر: {tm(d.stock.book_value)}
            {d.stock.difference !== 0 && (
              <form action={reconcileStockAction} className="inline-form" style={{ marginBlockStart: 8 }}>
                <input type="hidden" name="key" value={`rec-${key}`} />
                <span className="muted">اختلاف {tm(d.stock.difference)}: کالایی بیرون از حسابداری جابه‌جا شده (ورود فایل، فروشگاه اینترنتی) یا قیمت خرید دستی تغییر کرده است.</span>
                <ConfirmSubmit danger={false} label="تطبیق دفاتر با انبار" message={`اختلاف ${faInt(d.stock.difference)} تومان در «کسری و اضافی انبار» ثبت شود؟`} />
              </form>
            )}
          </div></div>
          <div className="card" style={{ marginBlockStart: 12 }}><div className="card-body">
            <b>فروش‌های فروشگاه اینترنتی و فایل</b>
            <p className="muted" style={{ margin: '4px 0' }}>
              از {faDate(d.imported.books_started_on)} خودکار در دفاتر ثبت می‌شوند: {faInt(d.imported.posted)} فروش در دفاتر
              {d.imported.not_in_books > 0 && <> · {faInt(d.imported.not_in_books)} مرجوع یا لغوشده (بیرون از دفاتر)</>}.
              پولشان در حساب «فروش‌های اینترنتی و واردشده (درگاه)» است و فروش‌های پرداخت در محل در «طلب از پیک و پست»؛
              وقتی درگاه یا پیک پول را داد، از «دریافت و پرداخت» به صندوق یا بانک انتقال بزنید.
            </p>
            {d.imported.errors.length > 0 && (
              <>
                <p className="notice danger-notice">{faInt(d.imported.errors.length)} فروش ثبت نشد: {d.imported.errors.slice(0, 10).map((e) => e.order_number).join('، ')}
                  {' '}(معمولاً به‌خاطر قفل دفاتر یا کالای بدون قیمت خرید).</p>
                <form action={retryImportedAction}><button className="btn" type="submit">ثبت دوباره</button></form>
              </>
            )}
          </div></div>
          <h3>طلب و بدهی</h3>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>طرف حساب</th><th>نوع</th><th className="num">مانده</th><th>آخرین سند</th><th /></tr></thead>
            <tbody>
              {d.parties.length === 0 && <tr><td colSpan={5} className="empty">طلب یا بدهی باز نیست.</td></tr>}
              {d.parties.map((p) => (
                <tr key={`${p.party}-${p.party_id}`}>
                  <td>{p.name}{p.phone && <span className="muted" dir="ltr"> {p.phone}</span>}</td>
                  <td>{p.party === 'customer' ? (p.balance > 0 ? 'طلب از مشتری' : 'بستانکار (به مشتری بدهکاریم)') : (p.balance > 0 ? 'بدهی به تأمین‌کننده' : 'طلب از تأمین‌کننده')}</td>
                  <td className="num">{faInt(Math.abs(p.balance))}</td><td>{faDate(p.last_entry)}</td>
                  <td><FilterLink href={`/accounting?tab=reports&from=${jalaliText(from)}&to=${jalaliText(to)}&ledger=${p.party}:${p.party_id}`}>صورت‌حساب</FilterLink></td>
                </tr>
              ))}
            </tbody>
          </table></div></div>
          {'credit' in d && <CreditCost rows={d.credit} rate={rate} />}
          {d.ledger && (
            <>
              <h3 id="ledger">صورت‌حساب</h3>
              <div className="card"><div className="table-wrap"><table className="table-stack">
                <thead><tr><th>تاریخ</th><th className="num">سند</th><th>شرح</th><th className="num">بدهکار</th><th className="num">بستانکار</th><th className="num">مانده</th></tr></thead>
                <tbody>
                  <tr><td colSpan={5} className="muted">مانده ابتدای دوره</td><td className="num">{faInt(d.ledger.rows[0]?.opening ?? 0)}</td></tr>
                  {d.ledger.rows.map((r, i) => (
                    <tr key={`${r.entry_id}-${i}`}><td>{faDate(r.entry_date)}</td><td className="num">{faInt(r.entry_no)}</td><td className="wrap">{r.description}</td>
                      <td className="num">{r.debit ? faInt(r.debit) : ''}</td><td className="num">{r.credit ? faInt(r.credit) : ''}</td><td className="num">{faInt(r.balance)}</td></tr>
                  ))}
                </tbody>
              </table></div></div>
            </>
          )}
          <h3>تراز آزمایشی تا {faDate(to)}</h3>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>کد</th><th>حساب</th><th className="num">گردش بدهکار</th><th className="num">گردش بستانکار</th><th className="num">مانده</th></tr></thead>
            <tbody>
              {d.trial.filter((t) => t.debit || t.credit).map((t) => (
                <tr key={t.account_id}><td dir="ltr">{t.code}</td><td>{t.name}</td><td className="num">{faInt(t.debit)}</td><td className="num">{faInt(t.credit)}</td>
                  <td className="num">{faInt(t.balance)}</td></tr>
              ))}
              <tr><td /><td><b>جمع</b></td><td className="num"><b>{faInt(d.trial.reduce((s, t) => s + t.debit, 0))}</b></td>
                <td className="num"><b>{faInt(d.trial.reduce((s, t) => s + t.credit, 0))}</b></td><td /></tr>
            </tbody>
          </table></div></div>
          <h3>خروجی برای حسابدار</h3>
          <div className="inline-form">
            <a className="btn" href={`/api/accounting/export?kind=journal&from=${from}&to=${to}`}>دفتر روزنامه (فایل اکسل)</a>
            <a className="btn" href={`/api/accounting/export?kind=trial&to=${to}`}>تراز آزمایشی (فایل اکسل)</a>
            <a className="btn" href="/api/accounting/export?kind=parties">طلب و بدهی (فایل اکسل)</a>
          </div>
          <p className="muted">این گزارش‌ها برای مدیریت و تحویل به حسابدار است؛ اظهارنامه مالیاتی و سامانه مؤدیان در این نسخه نیستند.</p>
        </section>
      )}

      {tab === 'setup' && owner && 'lock' in d && 'products' in d && 'customers' in d && (
        <section className="section" aria-labelledby="setup-h">
          <div className="section-head"><h2 id="setup-h">تنظیمات دفاتر</h2></div>
          <div className="acc-cards">
            <form action={accountAction} className="card card-body acc-form">
              <h3>حساب جدید</h3>
              <label className="acc-field"><span>نوع</span><select name="kind" className="input">
                <option value="bank">حساب بانکی</option><option value="pos">کارت‌خوان</option><option value="cash">صندوق</option><option value="expense">نوع هزینه</option></select></label>
              <label className="acc-field"><span>نام</span><input name="name" className="input" required minLength={2} maxLength={80} placeholder="بانک ملت - جاری" /></label>
              <button className="btn btn-primary" type="submit">افزودن</button>
            </form>
            <form action={lockAction} className="card card-body acc-form">
              <h3>قفل دفاتر</h3>
              <p className="muted">پس از تحویل به حسابدار، هیچ سندی با تاریخ تا این روز ثبت یا برگشت نمی‌شود.{d.lock && ` قفل فعلی: ${faDate(d.lock)}`}</p>
              <JalaliDateField id="lock-until" label="قفل تا تاریخ" name="until" years={[-2, -1, 0]} required />
              <button className="btn btn-primary" type="submit">ثبت قفل</button>
            </form>
            <SupplierForm back="setup" />
            <RecurringForm expenseAccounts={expenseAccounts.map((a) => ({ id: a.id, label: a.name }))}
              money={money.map((m) => ({ id: m.id, label: m.name }))} suppliers={supplierOpts} />
          </div>
          {'recurring' in d && d.recurring.length > 0 && (
            <>
              <h3>هزینه‌های ثابت ماهانه</h3>
              <div className="card"><div className="table-wrap"><table className="table-stack">
                <thead><tr><th>عنوان</th><th>بابت</th><th className="num">مبلغ</th><th>روز ماه</th><th>پرداخت</th><th>آخرین ثبت</th><th /></tr></thead>
                <tbody>{d.recurring.map((r) => (
                  <tr key={r.id}>
                    <td>{r.title}{!r.active && <span className="muted"> · متوقف</span>}
                      {r.last_error && <div className="danger-text acc-mini">ثبت نشد: {r.last_error}</div>}</td>
                    <td>{r.account}</td><td className="num">{faInt(r.amount)}</td><td>{faInt(r.day_of_month)}</td><td>{r.source}</td>
                    <td>{r.last_period ? r.last_period.replace(/\d/g, (x) => '۰۱۲۳۴۵۶۷۸۹'[Number(x)]).replace('-', '/') : '—'}</td>
                    <td><form action={recurringActiveAction}><input type="hidden" name="id" value={r.id} /><input type="hidden" name="active" value={String(!r.active)} />
                      <button className="btn" type="submit">{r.active ? 'توقف' : 'ادامه'}</button></form></td>
                  </tr>))}</tbody>
              </table></div></div>
            </>
          )}
          <h3>حساب‌ها</h3>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>کد</th><th>نام</th><th>نوع</th></tr></thead>
            <tbody>{d.accounts.map((a) => <tr key={a.id}><td dir="ltr">{a.code}</td><td>{a.name}{!a.active && <span className="muted"> · غیرفعال</span>}</td>
              <td>{({ asset: 'دارایی', liability: 'بدهی', equity: 'سرمایه', income: 'درآمد', expense: 'هزینه' } as Record<string, string>)[a.type]}</td></tr>)}</tbody>
          </table></div></div>
          <h3>مانده‌های افتتاحیه (انتقال از نرم‌افزار قبلی)</h3>
          <div className="card"><div className="card-body">
            <OpeningForm key={sp.ok ?? 'new'} products={products} customers={d.customers} suppliers={supplierOpts} money={money} />
          </div></div>
        </section>
      )}
    </main>
  );
}

function Select({ name, label, options, optional }: { name: string; label: string; options: { id: string; label: string }[]; optional?: boolean }) {
  return (
    <label className="acc-field"><span>{label}</span>
      <select name={name} className="input" required={!optional} defaultValue="">
        <option value="" disabled={!optional}>{optional ? '—' : 'انتخاب کنید'}</option>
        {options.map((o) => <option key={o.id} value={o.id}>{o.label}</option>)}
      </select>
    </label>
  );
}
// ids must be unique on the page (several forms have an amount and a date)
const uid = (p: string) => `${p}-${randomUUID().slice(0, 8)}`;
function Amount({ name, label }: { name: string; label: string }) {
  return <AmountField id={uid(name)} name={name} label={label} required />;
}
const Note = () => <label className="acc-field"><span>توضیح</span><input name="note" className="input" maxLength={200} /></label>;
const DateInput = () => <JalaliDateField id={uid('date')} label="تاریخ" name="date" />;
function ChequeFields() {
  return (
    <>
      <label className="acc-field"><span>شماره چک</span><input name="cheque_number" className="input" dir="ltr" required maxLength={40} /></label>
      <label className="acc-field"><span>بانک</span><input name="bank_name" className="input" maxLength={60} /></label>
      <Amount name="amount" label="مبلغ" />
      <JalaliDateField id={uid('due')} label="سررسید" name="due_date" years={[0, 1, 2]} required />
      <DateInput />
    </>
  );
}
function SupplierForm({ back }: { back: string }) {
  return (
    <form action={supplierAction} className="card card-body acc-form" style={{ marginBlockStart: 12 }}>
      <h3>تأمین‌کننده جدید</h3>
      <input type="hidden" name="back" value={back} />
      <label className="acc-field"><span>نام</span><input name="name" className="input" required minLength={2} maxLength={80} /></label>
      <label className="acc-field"><span>تلفن</span><input name="phone" className="input" dir="ltr" inputMode="tel" /></label>
      <button className="btn" type="submit">افزودن تأمین‌کننده</button>
    </form>
  );
}
function Balances({ balances }: { balances: { account_id: string; name: string; balance: number }[] }) {
  return (
    <div className="kpi-grid">
      {balances.map((b) => (
        <div key={b.account_id} className="kpi"><div className="kpi-label">{b.name}</div>
          <div className={`kpi-value${b.balance < 0 ? ' danger-text' : ''}`}>{faInt(b.balance)}</div><div className="kpi-note">تومان</div></div>
      ))}
    </div>
  );
}
const STATUS_FA: Record<string, string> = { completed: 'تکمیل', returned: 'مرجوع', cancelled: 'باطل', posted: 'ثبت‌شده', void: 'باطل' };
function SalesTable({ sales, withVoid }: { sales: { id: string; order_number: string; purchased_at: string; customer: string | null; total_amount: number; status: string }[]; withVoid?: boolean }) {
  return (
    <div className="card"><div className="table-wrap"><table className="table-stack">
      <thead><tr><th>شماره</th><th>تاریخ</th><th>مشتری</th><th className="num">مبلغ</th><th>وضعیت</th><th /></tr></thead>
      <tbody>
        {sales.length === 0 && <tr><td colSpan={6} className="empty">هنوز فاکتوری ثبت نشده است؛ اولین فروش را با فرم بالا ثبت کنید.</td></tr>}
        {sales.map((s) => (
          <tr key={s.id}>
            <td dir="ltr">{s.order_number}</td><td>{faDate(s.purchased_at)}</td><td>{s.customer ?? 'گذری'}</td><td className="num">{faInt(s.total_amount)}</td>
            <td>{STATUS_FA[s.status] ?? s.status}</td>
            <td><div className="inline-form"><Link href={`/accounting/invoices/${s.id}`}>چاپ</Link>
              {withVoid && s.status === 'completed' && (
                <form action={voidSaleAction} className="inline-form"><input type="hidden" name="id" value={s.id} />
                  <input name="reason" className="input" placeholder="دلیل" required minLength={3} aria-label={`دلیل برای فاکتور ${s.order_number}`} />
                  <ConfirmSubmit name="mode" value="returned" label="ثبت مرجوعی"
                    message={`فاکتور ${s.order_number} به مبلغ ${faInt(s.total_amount)} تومان مرجوع شود؟ کالا به انبار و پول از همان حساب‌ها برمی‌گردد.`} />
                  <ConfirmSubmit name="mode" value="cancelled" label="ابطال فاکتور"
                    message={`فاکتور ${s.order_number} باطل شود؟ (فقط برای فاکتوری که به اشتباه ثبت شده؛ اثرش روی انبار و حساب‌ها حذف می‌شود)`} />
                </form>
              )}</div></td>
          </tr>
        ))}
      </tbody>
    </table></div></div>
  );
}
function PurchasesTable({ purchases, withVoid }: { purchases: { id: string; purchase_no: number; purchase_date: string; supplier: string; reference: string | null; total_amount: number; paid_amount: number; status: string }[]; withVoid?: boolean }) {
  return (
    <div className="card"><div className="table-wrap"><table className="table-stack">
      <thead><tr><th className="num">شماره</th><th>تاریخ</th><th>تأمین‌کننده</th><th className="num">مبلغ</th><th className="num">پرداخت‌شده</th><th>وضعیت</th>{withVoid && <th />}</tr></thead>
      <tbody>
        {purchases.length === 0 && <tr><td colSpan={7} className="empty">خریدی ثبت نشده است.</td></tr>}
        {purchases.map((p) => (
          <tr key={p.id}>
            <td className="num">{faInt(p.purchase_no)}</td><td>{faDate(p.purchase_date)}</td><td>{p.supplier}{p.reference && <span className="muted" dir="ltr"> {p.reference}</span>}</td>
            <td className="num">{faInt(p.total_amount)}</td><td className="num">{faInt(p.paid_amount)}</td><td>{STATUS_FA[p.status] ?? p.status}</td>
            {withVoid && <td>{p.status === 'posted' && (
              <form action={voidPurchaseAction} className="inline-form"><input type="hidden" name="id" value={p.id} />
                <input name="reason" className="input" placeholder="دلیل" required minLength={3} aria-label={`دلیل ابطال خرید ${p.purchase_no}`} />
                <ConfirmSubmit label="ابطال خرید" message={`خرید شماره ${p.purchase_no} به مبلغ ${faInt(p.total_amount)} تومان باطل شود؟ کالا از انبار کم می‌شود.`} /></form>
            )}</td>}
          </tr>
        ))}
      </tbody>
    </table></div></div>
  );
}

const CREDIT_VERDICT: Record<CreditCostRow['verdict'], { text: string; tone: string }> = {
  credit_costs_more: { text: 'هزینه نسیه بیش از سودش', tone: 'danger' },
  bounced: { text: 'چک برگشتی', tone: 'danger' },
  watch: { text: 'بیش از یک‌چهارم سودش', tone: 'warning' },
  ok: { text: 'قابل‌قبول', tone: 'neutral' },
};

/** The cost of waiting for credit sales and dated cheques at the monthly price rise (0111). */
function CreditCost({ rows, rate }: { rows: CreditCostRow[]; rate: number | null }) {
  const first = rows[0];
  const total = rows.reduce((s, r) => s + r.total_cost, 0);
  const sur = first?.evidence.surcharge_to_break_even;
  return (
    <>
      <h3 id="credit-h">هزینه فروش نسیه و چک</h3>
      <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
        <p className="muted" style={{ margin: 0 }}>
          وقتی قیمت‌ها هر ماه بالا می‌رود، پولی که دیرتر می‌رسد کم‌ارزش‌تر است. ارزش ازدست‌رفته = مبلغ × (۱ − (۱ + تورم ماهانه)^(−ماه‌های انتظار)).
          برای طلب، قدیمی‌ترین فروش‌های پرداخت‌نشده حساب می‌شوند؛ برای چک دریافتی، از روز دریافت تا سررسید. سود هر مشتری از فاکتورهای معتبر ۳۶۵ روز گذشته است.
        </p>
        <form className="inline-form" method="get" action="/accounting">
          <input type="hidden" name="tab" value="reports" />
          <label htmlFor="credit-rate">تورم ماهانه (٪)</label>
          <input id="credit-rate" name="rate" inputMode="decimal" defaultValue={rate == null ? '' : String(rate * 100)} placeholder="شاخص قیمت فروشگاه" style={{ inlineSize: 140 }} />
          <button className="btn" type="submit">حساب کن</button>
        </form>
        {first && (
          <p style={{ margin: 0 }}>
            {first.rate_source === 'none'
              ? 'شاخص قیمت فروشگاه هنوز داده کافی ندارد؛ برای قیمت‌گذاری انتظار، تورم ماهانه را وارد کنید.'
              : <>تورم ماهانه {faPct(first.monthly_rate)} ({first.rate_source === 'owner' ? 'واردشده' : 'از شاخص قیمت فروشگاه'}) · هزینه انتظار همه: <b>{faInt(total)} تومان</b>
                {sur && <> · برای اینکه قیمت نسیه هم‌ارزش نقد بماند: ۳۰ روز +{faPct(sur['30'])}، ۶۰ روز +{faPct(sur['60'])}، ۹۰ روز +{faPct(sur['90'])}</>}</>}
          </p>
        )}
        {rows.length === 0 ? <p className="muted" style={{ margin: 0 }}>طلب باز یا چک دریافتی سررسیدنشده‌ای نیست.</p> : (
          <div className="table-wrap"><table className="table-stack">
            <thead><tr><th>مشتری</th><th className="num">طلب</th><th className="num">چک باز</th><th className="num">ارزش ازدست‌رفته</th><th className="num">سود ۳۶۵ روز</th><th>نتیجه</th></tr></thead>
            <tbody>{rows.slice(0, 50).map((r) => (
              <tr key={r.customer_id}>
                <td>{r.customer_name}{r.phone && <span className="muted" dir="ltr"> {r.phone}</span>}</td>
                <td className="num">{r.receivable ? faInt(r.receivable) : '—'}{r.receivable_age_days != null && <div className="muted">میانگین {faInt(r.receivable_age_days)} روز</div>}</td>
                <td className="num">{r.open_cheques ? faInt(r.open_cheques_amount) : '—'}{r.cheque_wait_days != null && <div className="muted">{faInt(r.open_cheques)} چک · {faDec(r.cheque_wait_days)} روز انتظار</div>}</td>
                <td className="num">{faInt(r.total_cost)}</td>
                <td className="num">{faInt(r.profit_365)}</td>
                <td><span className={`badge ${CREDIT_VERDICT[r.verdict].tone}`}>{CREDIT_VERDICT[r.verdict].text}</span>{r.bounced_cheques > 0 && r.verdict !== 'bounced' && <div className="muted">{faInt(r.bounced_cheques)} چک برگشتی</div>}</td>
              </tr>
            ))}</tbody>
          </table></div>
        )}
      </div></div>
    </>
  );
}
