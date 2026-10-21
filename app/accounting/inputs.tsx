'use client';

import { useState, type MouseEvent } from 'react';
import { isoToJalali, jalaliToIso } from '@/lib/jalali.mjs';
import { expenseAction, moneyAction, recurringAction } from './actions';

// Inputs for people who type amounts all day: Persian digits with thousands separators as they type
// (۱٬۲۵۰٬۰۰۰ تومان), Jalali dates picked from day/month/year, and a confirmation before anything is undone.

const fmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const toLatin = (v: string) => v.replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d))).replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)));
/** whatever was typed -> plain Latin digits ('' when empty) */
export const digitsOnly = (v: string) => toLatin(v).replace(/[^0-9]/g, '').replace(/^0+(?=\d)/, '');
/** plain digits -> ۱٬۲۵۰٬۰۰۰ */
export const grouped = (raw: string) => (raw === '' ? '' : fmt.format(Number(raw)));

/** An amount in toman. Controlled (value/onChange with plain digits) or, with a name, a form field that submits plain digits. */
export function AmountField({ id, label, name, value, onChange, required, hint }: {
  id: string; label: string; name?: string; value?: string; onChange?: (raw: string) => void; required?: boolean; hint?: string;
}) {
  const [own, setOwn] = useState('');
  const raw = value ?? own;
  return (
    <label className="acc-field" htmlFor={id}><span>{label}</span>
      <span className="acc-amount">
        <input id={id} className="input" inputMode="numeric" autoComplete="off" value={grouped(raw)} required={required}
               onChange={(e) => { const r = digitsOnly(e.target.value); if (onChange) onChange(r); else setOwn(r); }} placeholder="۰" />
        <span className="muted">{hint ?? 'تومان'}</span>
      </span>
      {name && <input type="hidden" name={name} value={raw} />}
    </label>
  );
}

const MONTHS = ['فروردین', 'اردیبهشت', 'خرداد', 'تیر', 'مرداد', 'شهریور', 'مهر', 'آبان', 'آذر', 'دی', 'بهمن', 'اسفند'];
const faNum = (x: number) => new Intl.NumberFormat('fa-IR', { useGrouping: false }).format(x);
export const todayJalali = () => isoToJalali(new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date()));

/** A Jalali date from three selects; submits "1405/7/29" (the server converts it). Empty = today unless required. */
export function JalaliDateField({ id, label, name, value, onChange, years = [-1, 0, 1], required, defaultValue }: {
  id: string; label: string; name?: string; value?: string; onChange?: (v: string) => void; years?: number[]; required?: boolean; defaultValue?: string;
}) {
  const t = todayJalali();
  const parse = (v: string | undefined) => { const m = (v ?? '').match(/^(\d{4})\/(\d{1,2})\/(\d{1,2})$/); return m ? { jy: +m[1], jm: +m[2], jd: +m[3] } : null; };
  const [own, setOwn] = useState<string>(defaultValue ?? (required ? `${t.jy}/${t.jm}/${t.jd}` : ''));
  const cur = value ?? own;
  const d = parse(cur) ?? t;
  const set = (p: Partial<typeof d>) => {
    const next = { ...d, ...p };
    const len = next.jm <= 6 ? 31 : next.jm <= 11 ? 30 : isoToJalali(jalaliToIso(next.jy, 12, 30)).jm === 12 ? 30 : 29;
    const v = `${next.jy}/${next.jm}/${Math.min(next.jd, len)}`;
    if (onChange) onChange(v); else setOwn(v);
  };
  return (
    <fieldset className="acc-date" aria-labelledby={`${id}-l`}>
      <legend id={`${id}-l`} className="acc-date-legend">{label}{!cur && <span className="muted"> · امروز</span>}</legend>
      <select className="input" aria-label="روز" value={cur ? d.jd : ''} onChange={(e) => set({ jd: +e.target.value })}>
        {!cur && <option value="">روز</option>}
        {Array.from({ length: 31 }, (_, i) => <option key={i} value={i + 1}>{faNum(i + 1)}</option>)}
      </select>
      <select className="input" aria-label="ماه" value={cur ? d.jm : ''} onChange={(e) => set({ jm: +e.target.value })}>
        {!cur && <option value="">ماه</option>}
        {MONTHS.map((m, i) => <option key={m} value={i + 1}>{m}</option>)}
      </select>
      <select className="input" aria-label="سال" value={cur ? d.jy : ''} onChange={(e) => set({ jy: +e.target.value })}>
        {!cur && <option value="">سال</option>}
        {years.map((k) => t.jy + k).map((y) => <option key={y} value={y}>{faNum(y)}</option>)}
      </select>
      {cur && !required && <button type="button" className="btn" onClick={() => (onChange ? onChange('') : setOwn(''))}>امروز</button>}
      {name && <input type="hidden" name={name} value={cur} />}
    </fieldset>
  );
}

/** A submit button that names the effect and asks once before undoing anything. */
export function ConfirmSubmit({ label, message, danger = true, name, value }: { label: string; message: string; danger?: boolean; name?: string; value?: string }) {
  const onClick = (e: MouseEvent<HTMLButtonElement>) => { if (!window.confirm(message)) e.preventDefault(); };
  return <button className={`btn${danger ? ' btn-danger' : ''}`} type="submit" name={name} value={value} onClick={onClick}>{label}</button>;
}

/** Expense: paid now from an account, or owed to a supplier (only the matching choice is shown). */
export function ExpenseForm({ formKey, expenseAccounts, money, suppliers }: {
  formKey: string; expenseAccounts: { id: string; label: string }[]; money: { id: string; label: string }[]; suppliers: { id: string; label: string }[];
}) {
  const [mode, setMode] = useState<'paid' | 'owed'>('paid');
  return (
    <form action={expenseAction} className="card card-body acc-form">
      <h3>هزینه</h3>
      <input type="hidden" name="key" value={formKey} />
      <input type="hidden" name="mode" value={mode} />
      <label className="acc-field" htmlFor="exp-acc"><span>بابت</span>
        <select id="exp-acc" name="account_id" className="input" required defaultValue="">
          <option value="" disabled>انتخاب کنید (اجاره، حقوق، …)</option>
          {expenseAccounts.map((o) => <option key={o.id} value={o.id}>{o.label}</option>)}
        </select>
      </label>
      <AmountField id="exp-amount" label="مبلغ" name="amount" required />
      <fieldset className="acc-choice"><legend>پرداخت شد؟</legend>
        <label><input type="radio" checked={mode === 'paid'} onChange={() => setMode('paid')} /> بله، پرداخت شد</label>
        <label><input type="radio" checked={mode === 'owed'} onChange={() => setMode('owed')} disabled={!suppliers.length} /> نه، بعداً به تأمین‌کننده می‌دهیم</label>
      </fieldset>
      {mode === 'paid' ? (
        <label className="acc-field" htmlFor="exp-from"><span>از کجا پرداخت شد</span>
          <select id="exp-from" name="paid_from" className="input" required defaultValue="">
            <option value="" disabled>انتخاب کنید</option>
            {money.map((o) => <option key={o.id} value={o.id}>{o.label}</option>)}
          </select>
        </label>
      ) : (
        <label className="acc-field" htmlFor="exp-sup"><span>بدهی به</span>
          <select id="exp-sup" name="supplier_id" className="input" required defaultValue="">
            <option value="" disabled>انتخاب کنید</option>
            {suppliers.map((o) => <option key={o.id} value={o.id}>{o.label}</option>)}
          </select>
        </label>
      )}
      <label className="acc-field" htmlFor="exp-note"><span>توضیح</span><input id="exp-note" name="note" className="input" maxLength={200} /></label>
      <JalaliDateField id="exp-date" label="تاریخ" name="date" />
      <button className="btn btn-primary" type="submit">ثبت هزینه</button>
    </form>
  );
}

/**
 * Transfer between money accounts. The gateway, the courier or the bank may keep a fee: the amount leaves the
 * source, amount − fee arrives, the fee is booked as «کارمزد بانک و درگاه» in the same document.
 */
export function TransferForm({ formKey, from, to }: {
  formKey: string; from: { id: string; label: string; balance: number }[]; to: { id: string; label: string }[];
}) {
  const [src, setSrc] = useState('');
  const [amt, setAmt] = useState('');
  const [fee, setFee] = useState('');
  const bal = from.find((a) => a.id === src)?.balance;
  const arrives = Number(amt || 0) - Number(fee || 0);
  return (
    <form action={moneyAction} className="card card-body acc-form">
      <h3>انتقال بین حساب‌ها</h3>
      <input type="hidden" name="kind" value="transfer" /><input type="hidden" name="key" value={formKey} />
      <label className="acc-field" htmlFor="tr-from"><span>از</span>
        <select id="tr-from" name="account_id" className="input" required value={src} onChange={(e) => setSrc(e.target.value)}>
          <option value="" disabled>انتخاب کنید</option>
          {from.map((o) => <option key={o.id} value={o.id}>{o.label}</option>)}
        </select>
      </label>
      {bal !== undefined && (
        <p className="muted acc-mini">مانده: {grouped(String(Math.max(0, Math.round(bal))))} تومان
          {bal > 0 && <> · <button type="button" className="btn" onClick={() => setAmt(String(Math.round(bal)))}>کل مانده</button></>}
        </p>
      )}
      <label className="acc-field" htmlFor="tr-to"><span>به</span>
        <select id="tr-to" name="to_account_id" className="input" required defaultValue="">
          <option value="" disabled>انتخاب کنید</option>
          {to.filter((o) => o.id !== src).map((o) => <option key={o.id} value={o.id}>{o.label}</option>)}
        </select>
      </label>
      <AmountField id="tr-amount" label="مبلغ (از حساب مبدأ)" name="amount" value={amt} onChange={setAmt} required />
      <AmountField id="tr-fee" label="کارمزد کسرشده (اگر هست)" name="fee" value={fee} onChange={setFee} />
      {Number(fee || 0) > 0 && (
        <p className={arrives > 0 ? 'muted acc-mini' : 'notice danger-notice'} role="status">
          {arrives > 0 ? <>به مقصد می‌رسد: {grouped(String(arrives))} تومان · کارمزد به هزینه «کارمزد بانک و درگاه»</> : 'کارمزد باید کمتر از مبلغ باشد.'}
        </p>
      )}
      <label className="acc-field" htmlFor="tr-note"><span>توضیح</span><input id="tr-note" name="note" className="input" maxLength={200} /></label>
      <JalaliDateField id="tr-date" label="تاریخ" name="date" />
      <button className="btn btn-primary" type="submit" disabled={Number(fee || 0) > 0 && arrives <= 0}>ثبت انتقال</button>
    </form>
  );
}

/** A fixed monthly expense (rent, salary, internet) the nightly worker books by itself on its day of the Jalali month. */
export function RecurringForm({ expenseAccounts, money, suppliers }: {
  expenseAccounts: { id: string; label: string }[]; money: { id: string; label: string }[]; suppliers: { id: string; label: string }[];
}) {
  const [mode, setMode] = useState<'paid' | 'owed'>('paid');
  return (
    <form action={recurringAction} className="card card-body acc-form">
      <h3>هزینه ثابت ماهانه (ثبت خودکار)</h3>
      <p className="muted acc-mini">یک بار تعریف کنید؛ هر ماه در همان روز خودکار ثبت می‌شود. از ماه بعد اگر روزش در این ماه گذشته باشد.</p>
      <input type="hidden" name="mode" value={mode} />
      <label className="acc-field" htmlFor="rec-title"><span>عنوان</span><input id="rec-title" name="title" className="input" required minLength={2} maxLength={80} placeholder="اجاره مغازه" /></label>
      <label className="acc-field" htmlFor="rec-acc"><span>بابت</span>
        <select id="rec-acc" name="account_id" className="input" required defaultValue="">
          <option value="" disabled>انتخاب کنید (اجاره، حقوق، …)</option>
          {expenseAccounts.map((o) => <option key={o.id} value={o.id}>{o.label}</option>)}
        </select>
      </label>
      <AmountField id="rec-amount" label="مبلغ ماهانه" name="amount" required />
      <label className="acc-field" htmlFor="rec-day"><span>روز ماه (شمسی)</span>
        <select id="rec-day" name="day" className="input" required defaultValue="1">
          {Array.from({ length: 31 }, (_, i) => <option key={i} value={i + 1}>{faNum(i + 1)}</option>)}
        </select>
      </label>
      <fieldset className="acc-choice"><legend>پرداخت</legend>
        <label><input type="radio" checked={mode === 'paid'} onChange={() => setMode('paid')} /> از حساب پرداخت می‌شود</label>
        <label><input type="radio" checked={mode === 'owed'} onChange={() => setMode('owed')} disabled={!suppliers.length} /> بدهی به تأمین‌کننده می‌شود</label>
      </fieldset>
      {mode === 'paid' ? (
        <label className="acc-field" htmlFor="rec-from"><span>از حساب</span>
          <select id="rec-from" name="paid_from" className="input" required defaultValue="">
            <option value="" disabled>انتخاب کنید</option>
            {money.map((o) => <option key={o.id} value={o.id}>{o.label}</option>)}
          </select>
        </label>
      ) : (
        <label className="acc-field" htmlFor="rec-sup"><span>بدهی به</span>
          <select id="rec-sup" name="supplier_id" className="input" required defaultValue="">
            <option value="" disabled>انتخاب کنید</option>
            {suppliers.map((o) => <option key={o.id} value={o.id}>{o.label}</option>)}
          </select>
        </label>
      )}
      <p className="muted acc-mini">روزهای ۳۱ در ماه‌های ۳۰ روزه، روز آخر ماه ثبت می‌شود.</p>
      <button className="btn btn-primary" type="submit">ذخیره</button>
    </form>
  );
}
