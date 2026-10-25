'use client';

import { useMemo, useState } from 'react';
import { useFormStatus } from 'react-dom';
import { openingAction, purchaseAction, saleAction } from './actions';
import { AmountField, JalaliDateField, digitsOnly, grouped } from './inputs';

// Forms with rows (items, payments) build one JSON payload; the server action validates it and the database
// posts it. Each form gets its idempotency key once when it mounts: a double click never records twice.

export interface ProductOpt { id: string; sku: string; name: string; sale_price: number; cost_price: number; on_hand: number }
export interface Opt { id: string; label: string }
export interface MoneyOpt { id: string; name: string; kind: string }

const fmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const fa = (n: number) => fmt.format(Math.round(n));
const toLatin = (v: string) => v.replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d))).replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)));
const n = (v: string) => { const x = Number(toLatin(v).replace(/[,،٬\s]/g, '')); return Number.isFinite(x) ? x : 0; };
const newKey = () => (typeof crypto !== 'undefined' && 'randomUUID' in crypto ? crypto.randomUUID() : `${Date.now()}-${Math.random()}`);
const productLabel = (p: ProductOpt) => `${p.name} (${p.sku})`;

function Submit({ label }: { label: string }) {
  const { pending } = useFormStatus();
  return <button className="btn btn-primary" type="submit" disabled={pending}>{pending ? 'در حال ثبت…' : label}</button>;
}

function Money({ label, value, onChange, id }: { label: string; value: string; onChange: (v: string) => void; id: string }) {
  return <AmountField id={id} label={label} value={value} onChange={onChange} />;
}

function DateField({ value, onChange, id }: { value: string; onChange: (v: string) => void; id: string }) {
  return <JalaliDateField id={id} label="تاریخ" value={value} onChange={onChange} />;
}

interface Row { product: string; qty: string; price: string; disc: string }

/** Sale invoice: items, then one tap for how it was paid (card reader, cash, bank, on account, or split). */
export function SaleForm({ products, customers, money }: { products: ProductOpt[]; customers: Opt[]; money: MoneyOpt[] }) {
  const [key] = useState(newKey);
  const byLabel = useMemo(() => new Map(products.map((p) => [productLabel(p), p])), [products]);
  const custByLabel = useMemo(() => new Map(customers.map((c) => [c.label, c.id])), [customers]);
  const [rows, setRows] = useState<Row[]>([{ product: '', qty: '1', price: '', disc: '' }]);
  const [customer, setCustomer] = useState('');
  const [disc, setDisc] = useState(''); const [ship, setShip] = useState(''); const [tax, setTax] = useState('');
  // most sales are paid in full on the card reader: that is the default
  const [mode, setMode] = useState<string>(money.find((m) => m.kind === 'pos')?.id ?? money[0]?.id ?? 'credit');
  const [pay, setPay] = useState<Record<string, string>>({});
  const [date, setDate] = useState(''); const [note, setNote] = useState('');

  const lines = rows.map((r) => { const p = byLabel.get(r.product); const q = Math.trunc(n(r.qty)); return { p, q, amount: q * n(r.price) - n(r.disc) }; });
  const goods = lines.reduce((t, l) => t + (l.p ? l.amount : 0), 0) - n(disc);
  const total = goods + n(ship) + n(tax);
  const payments = mode === 'split' ? money.map((m) => ({ account_id: m.id, amount: n(pay[m.id] ?? '') })).filter((x) => x.amount > 0)
    : mode === 'credit' ? [] : [{ account_id: mode, amount: Math.max(total, 0) }];
  const paid = payments.reduce((t, x) => t + x.amount, 0);
  const due = total - paid;
  const customerId = custByLabel.get(customer) ?? '';
  const setRow = (i: number, patch: Partial<Row>) => setRows((rs) => rs.map((r, k) => {
    if (k !== i) return r;
    const next = { ...r, ...patch };
    const p = patch.product !== undefined ? byLabel.get(patch.product) : undefined;
    if (p && !r.price) next.price = String(p.sale_price);
    return next;
  }));
  const payload = JSON.stringify({
    idempotency_key: key, date, customer_id: customerId || null, note,
    items: lines.flatMap((l, i) => (l.p ? [{ product_id: l.p.id, quantity: l.q, unit_price: n(rows[i].price), discount_amount: n(rows[i].disc) }] : [])),
    discount_amount: n(disc), shipping: n(ship), tax: n(tax), payments,
  });
  if (!products.length) return <p className="notice">هنوز کالایی تعریف نشده است. کالاها را از <a href="/import">ورود داده</a> اضافه کنید.</p>;

  return (
    <form action={saleAction} className="acc-form">
      <input type="hidden" name="payload" value={payload} />
      <datalist id="sale-products">{products.map((p) => <option key={p.id} value={productLabel(p)}>{`موجودی ${fa(p.on_hand)}`}</option>)}</datalist>
      <datalist id="sale-customers">{customers.map((c) => <option key={c.id} value={c.label} />)}</datalist>

      <fieldset className="acc-rows"><legend>کالاها</legend>
        {rows.map((r, i) => {
          const p = byLabel.get(r.product);
          return (
            <div key={i} className="acc-row">
              <input className="input acc-product" list="sale-products" aria-label={`کالای ردیف ${i + 1}`} value={r.product}
                     onChange={(e) => setRow(i, { product: e.target.value })} placeholder="نام یا کد کالا" />
              <label className="acc-mini"><span aria-hidden="true">تعداد</span>
                <input className="input" inputMode="numeric" aria-label={`تعداد ردیف ${i + 1}`} value={grouped(digitsOnly(r.qty))} onChange={(e) => setRow(i, { qty: digitsOnly(e.target.value) })} /></label>
              <label className="acc-mini"><span aria-hidden="true">قیمت واحد</span>
                <input className="input" inputMode="numeric" aria-label={`قیمت واحد ردیف ${i + 1}`} value={grouped(digitsOnly(r.price))} onChange={(e) => setRow(i, { price: digitsOnly(e.target.value) })} placeholder="۰" /></label>
              <label className="acc-mini"><span aria-hidden="true">تخفیف</span>
                <input className="input" inputMode="numeric" aria-label={`تخفیف ردیف ${i + 1}`} value={grouped(digitsOnly(r.disc))} onChange={(e) => setRow(i, { disc: digitsOnly(e.target.value) })} placeholder="۰" /></label>
              {rows.length > 1 && <button type="button" className="btn" onClick={() => setRows((rs) => rs.filter((_, k) => k !== i))} aria-label={`حذف ردیف ${i + 1}`}>×</button>}
              <span className="muted acc-line">{p ? `${fa(lines[i].amount)} تومان${p.on_hand < lines[i].q ? ' · بیش از موجودی انبار' : ''}` : r.product ? 'از فهرست انتخاب کنید' : ''}</span>
            </div>
          );
        })}
        <button type="button" className="btn" onClick={() => setRows((rs) => [...rs, { product: '', qty: '1', price: '', disc: '' }])}>+ کالای دیگر</button>
      </fieldset>

      <fieldset className="acc-choice"><legend>پرداخت</legend>
        <div className="seg-control">
          {money.map((m) => <button key={m.id} type="button" className={`btn${mode === m.id ? ' btn-primary' : ''}`} aria-pressed={mode === m.id} onClick={() => setMode(m.id)}>{m.name}</button>)}
          <button type="button" className={`btn${mode === 'credit' ? ' btn-primary' : ''}`} aria-pressed={mode === 'credit'} onClick={() => setMode('credit')}>نسیه</button>
          <button type="button" className={`btn${mode === 'split' ? ' btn-primary' : ''}`} aria-pressed={mode === 'split'} onClick={() => setMode('split')}>ترکیبی</button>
        </div>
        {mode === 'split' && (
          <div className="acc-grid">
            {money.map((m) => <AmountField key={m.id} id={`sale-pay-${m.id}`} label={m.name} value={pay[m.id] ?? ''} onChange={(v) => setPay((x) => ({ ...x, [m.id]: v }))} />)}
          </div>
        )}
      </fieldset>

      <label className="acc-field" htmlFor="sale-customer"><span>مشتری {due > 0 ? '(برای نسیه لازم است)' : '(اختیاری)'}</span>
        <input id="sale-customer" className="input" list="sale-customers" value={customer} onChange={(e) => setCustomer(e.target.value)} placeholder="نام یا کد؛ خالی = مشتری گذری" />
      </label>
      {customer && !customerId && <p className="muted">این مشتری در فهرست نیست؛ فاکتور بدون مشتری ثبت می‌شود.</p>}

      <details className="acc-more">
        <summary>تخفیف فاکتور، ارسال، مالیات، تاریخ و توضیح</summary>
        <div className="acc-grid">
          <AmountField id="sale-disc" label="تخفیف کل فاکتور" value={disc} onChange={setDisc} />
          <AmountField id="sale-ship" label="هزینه ارسال" value={ship} onChange={setShip} />
          <AmountField id="sale-tax" label="مالیات بر ارزش افزوده" value={tax} onChange={setTax} />
        </div>
        <JalaliDateField id="sale-date" label="تاریخ فاکتور" value={date} onChange={setDate} />
        <label className="acc-field" htmlFor="sale-note"><span>توضیح</span>
          <input id="sale-note" className="input" value={note} onChange={(e) => setNote(e.target.value)} maxLength={200} />
        </label>
      </details>

      <div className="acc-sticky">
        <div className="acc-total" aria-live="polite">
          <span>جمع: <b>{fa(total)}</b> تومان</span>
          <span className={due > 0 ? 'danger-text' : ''}>{due > 0 ? `نسیه: ${fa(due)}` : due < 0 ? `بیش از جمع: ${fa(-due)}` : 'تسویه کامل'}</span>
        </div>
        <Submit label="ثبت فاکتور" />
      </div>
    </form>
  );
}

interface PRow { product: string; qty: string; cost: string }

/** Purchase from a supplier: the moving-average cost of each product is updated by the database. */
export function PurchaseForm({ products, suppliers, money, preselect }: { products: ProductOpt[]; suppliers: Opt[]; money: MoneyOpt[]; preselect?: string }) {
  const [key] = useState(newKey);
  const byLabel = useMemo(() => new Map(products.map((p) => [productLabel(p), p])), [products]);
  const [supplier, setSupplier] = useState(suppliers[0]?.id ?? '');
  // a product just added for this purchase (products page form, 0123) starts in the first row
  const first = products.find((p) => p.id === preselect);
  const [rows, setRows] = useState<PRow[]>([{ product: first ? productLabel(first) : '', qty: '1', cost: first?.cost_price ? String(first.cost_price) : '' }]);
  const [ship, setShip] = useState(''); const [tax, setTax] = useState(''); const [ref, setRef] = useState('');
  const [pay, setPay] = useState<Record<string, string>>({});
  const [date, setDate] = useState(''); const [note, setNote] = useState('');
  const lines = rows.map((r) => ({ p: byLabel.get(r.product), q: Math.trunc(n(r.qty)), c: n(r.cost) }));
  const goods = lines.reduce((t, l) => t + (l.p ? l.q * l.c : 0), 0);
  const total = goods + n(ship) + n(tax);
  const paid = money.reduce((t, m) => t + n(pay[m.id] ?? ''), 0);
  const setRow = (i: number, patch: Partial<PRow>) => setRows((rs) => rs.map((r, k) => {
    if (k !== i) return r;
    const next = { ...r, ...patch };
    const p = patch.product !== undefined ? byLabel.get(patch.product) : undefined;
    if (p && !r.cost) next.cost = String(Math.round(p.cost_price));
    return next;
  }));
  const payload = JSON.stringify({
    idempotency_key: key, date, supplier_id: supplier || null, reference: ref, note, shipping: n(ship), tax: n(tax),
    items: lines.flatMap((l) => (l.p ? [{ product_id: l.p.id, quantity: l.q, unit_cost: l.c }] : [])),
    payments: money.map((m) => ({ account_id: m.id, amount: n(pay[m.id] ?? '') })).filter((x) => x.amount > 0),
  });
  if (!suppliers.length) return <p className="notice">اول یک تأمین‌کننده اضافه کنید (فرم پایین همین صفحه).</p>;
  return (
    <form action={purchaseAction} className="acc-form">
      <input type="hidden" name="payload" value={payload} />
      <datalist id="purchase-products">{products.map((p) => <option key={p.id} value={productLabel(p)} />)}</datalist>
      <div className="acc-grid">
        <label className="acc-field" htmlFor="pu-supplier"><span>تأمین‌کننده</span>
          <select id="pu-supplier" className="input" value={supplier} onChange={(e) => setSupplier(e.target.value)}>
            {suppliers.map((s) => <option key={s.id} value={s.id}>{s.label}</option>)}
          </select>
        </label>
        <label className="acc-field" htmlFor="pu-ref"><span>شماره فاکتور فروشنده</span>
          <input id="pu-ref" className="input" dir="ltr" value={ref} onChange={(e) => setRef(e.target.value)} maxLength={60} />
        </label>
        <DateField id="pu-date" value={date} onChange={setDate} />
      </div>
      <fieldset className="acc-rows"><legend>کالاها (بهای خرید هر واحد)</legend>
        {rows.map((r, i) => (
          <div key={i} className="acc-row">
            <input className="input acc-product" list="purchase-products" aria-label={`کالای ردیف ${i + 1}`} value={r.product}
                   onChange={(e) => setRow(i, { product: e.target.value })} placeholder="نام یا کد کالا" />
            <label className="acc-mini"><span aria-hidden="true">تعداد</span>
              <input className="input" inputMode="numeric" aria-label={`تعداد ردیف ${i + 1}`} value={grouped(digitsOnly(r.qty))} onChange={(e) => setRow(i, { qty: digitsOnly(e.target.value) })} /></label>
            <label className="acc-mini"><span aria-hidden="true">قیمت خرید هر واحد</span>
              <input className="input" inputMode="numeric" aria-label={`قیمت خرید واحد ردیف ${i + 1}`} value={grouped(digitsOnly(r.cost))} onChange={(e) => setRow(i, { cost: digitsOnly(e.target.value) })} placeholder="۰" /></label>
            <span className="muted acc-line">{lines[i].p ? `${fa(lines[i].q * lines[i].c)} تومان` : r.product ? 'از فهرست انتخاب کنید' : ''}</span>
            {rows.length > 1 && <button type="button" className="btn" onClick={() => setRows((rs) => rs.filter((_, k) => k !== i))} aria-label={`حذف ردیف ${i + 1}`}>×</button>}
          </div>
        ))}
        <button type="button" className="btn" onClick={() => setRows((rs) => [...rs, { product: '', qty: '1', cost: '' }])}>+ ردیف</button>
      </fieldset>
      <div className="acc-grid">
        <Money id="pu-ship" label="کرایه حمل (به بهای کالا اضافه می‌شود)" value={ship} onChange={setShip} />
        <Money id="pu-tax" label="مالیات بر ارزش افزوده خرید" value={tax} onChange={setTax} />
      </div>
      <fieldset className="acc-rows"><legend>پرداخت (باقی‌مانده بدهی به تأمین‌کننده می‌شود)</legend>
        <div className="acc-grid">
          {money.map((m) => (
            <div key={m.id} className="acc-pay">
              <Money id={`pu-pay-${m.id}`} label={m.name} value={pay[m.id] ?? ''} onChange={(v) => setPay((x) => ({ ...x, [m.id]: v }))} />
              <button type="button" className="btn" onClick={() => setPay({ [m.id]: String(Math.max(total, 0)) })}>کل مبلغ</button>
            </div>
          ))}
        </div>
      </fieldset>
      <label className="acc-field" htmlFor="pu-note"><span>توضیح</span>
        <input id="pu-note" className="input" value={note} onChange={(e) => setNote(e.target.value)} maxLength={200} />
      </label>
      <div className="acc-total" aria-live="polite">
        <span>جمع خرید: <b>{fa(total)}</b> تومان</span><span>پرداخت‌شده: {fa(paid)}</span>
        <span>{total - paid > 0 ? `بدهی به تأمین‌کننده: ${fa(total - paid)}` : 'تسویه کامل'}</span>
      </div>
      <Submit label="ثبت خرید" />
    </form>
  );
}

/** Opening balances when moving from another program: money, what customers owe, what is owed to suppliers, stock. */
export function OpeningForm({ products, customers, suppliers, money }: { products: ProductOpt[]; customers: Opt[]; suppliers: Opt[]; money: MoneyOpt[] }) {
  const [key] = useState(newKey);
  const prodByLabel = useMemo(() => new Map(products.map((p) => [productLabel(p), p.id])), [products]);
  const custByLabel = useMemo(() => new Map(customers.map((c) => [c.label, c.id])), [customers]);
  const [m, setM] = useState<Record<string, string>>({});
  const [cust, setCust] = useState([{ who: '', amount: '' }]);
  const [sup, setSup] = useState([{ who: suppliers[0]?.id ?? '', amount: '' }]);
  const [stock, setStock] = useState([{ product: '', qty: '', cost: '' }]);
  const [date, setDate] = useState('');
  const payload = JSON.stringify({
    idempotency_key: key, date,
    money: money.map((a) => ({ account_id: a.id, amount: n(m[a.id] ?? '') })).filter((x) => x.amount > 0),
    customers: cust.map((c) => ({ customer_id: custByLabel.get(c.who) ?? null, amount: n(c.amount) })).filter((x) => x.customer_id && x.amount > 0),
    suppliers: sup.map((s) => ({ supplier_id: s.who || null, amount: n(s.amount) })).filter((x) => x.supplier_id && x.amount > 0),
    stock: stock.map((s) => ({ product_id: prodByLabel.get(s.product) ?? null, quantity: Math.trunc(n(s.qty)), unit_cost: n(s.cost) })).filter((x) => x.product_id && x.quantity > 0),
  });
  return (
    <form action={openingAction} className="acc-form">
      <input type="hidden" name="payload" value={payload} />
      <datalist id="op-customers">{customers.map((c) => <option key={c.id} value={c.label} />)}</datalist>
      <datalist id="op-products">{products.map((p) => <option key={p.id} value={productLabel(p)} />)}</datalist>
      <fieldset className="acc-rows"><legend>موجودی حساب‌ها</legend>
        <div className="acc-grid">{money.map((a) => <Money key={a.id} id={`op-m-${a.id}`} label={a.name} value={m[a.id] ?? ''} onChange={(v) => setM((x) => ({ ...x, [a.id]: v }))} />)}</div>
      </fieldset>
      <fieldset className="acc-rows"><legend>طلب از مشتریان</legend>
        {cust.map((c, i) => (
          <div key={i} className="acc-row">
            <input className="input acc-product" list="op-customers" aria-label="مشتری" value={c.who} onChange={(e) => setCust((r) => r.map((x, k) => (k === i ? { ...x, who: e.target.value } : x)))} />
            <input className="input acc-num" inputMode="numeric" dir="ltr" aria-label="مبلغ" value={c.amount} onChange={(e) => setCust((r) => r.map((x, k) => (k === i ? { ...x, amount: e.target.value } : x)))} placeholder="مبلغ" />
          </div>
        ))}
        <button type="button" className="btn" onClick={() => setCust((r) => [...r, { who: '', amount: '' }])}>+ مشتری</button>
      </fieldset>
      {suppliers.length > 0 && (
        <fieldset className="acc-rows"><legend>بدهی به تأمین‌کنندگان</legend>
          {sup.map((s, i) => (
            <div key={i} className="acc-row">
              <select className="input acc-product" aria-label="تأمین‌کننده" value={s.who} onChange={(e) => setSup((r) => r.map((x, k) => (k === i ? { ...x, who: e.target.value } : x)))}>
                {suppliers.map((o) => <option key={o.id} value={o.id}>{o.label}</option>)}
              </select>
              <input className="input acc-num" inputMode="numeric" dir="ltr" aria-label="مبلغ" value={s.amount} onChange={(e) => setSup((r) => r.map((x, k) => (k === i ? { ...x, amount: e.target.value } : x)))} placeholder="مبلغ" />
            </div>
          ))}
          <button type="button" className="btn" onClick={() => setSup((r) => [...r, { who: suppliers[0]?.id ?? '', amount: '' }])}>+ تأمین‌کننده</button>
        </fieldset>
      )}
      <fieldset className="acc-rows"><legend>موجودی کالا (فقط کالایی که هنوز در سیستم شمرده نشده)</legend>
        {stock.map((s, i) => (
          <div key={i} className="acc-row">
            <input className="input acc-product" list="op-products" aria-label="کالا" value={s.product} onChange={(e) => setStock((r) => r.map((x, k) => (k === i ? { ...x, product: e.target.value } : x)))} />
            <input className="input acc-num" inputMode="numeric" dir="ltr" aria-label="تعداد" value={s.qty} onChange={(e) => setStock((r) => r.map((x, k) => (k === i ? { ...x, qty: e.target.value } : x)))} placeholder="تعداد" />
            <input className="input acc-num" inputMode="numeric" dir="ltr" aria-label="بهای واحد" value={s.cost} onChange={(e) => setStock((r) => r.map((x, k) => (k === i ? { ...x, cost: e.target.value } : x)))} placeholder="بهای واحد" />
          </div>
        ))}
        <button type="button" className="btn" onClick={() => setStock((r) => [...r, { product: '', qty: '', cost: '' }])}>+ کالا</button>
      </fieldset>
      <DateField id="op-date" value={date} onChange={setDate} />
      <p className="muted">اختلاف جمع دارایی‌ها و بدهی‌ها به حساب «سرمایه» می‌رود.</p>
      <Submit label="ثبت مانده‌های افتتاحیه" />
    </form>
  );
}
