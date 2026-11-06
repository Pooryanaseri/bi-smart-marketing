'use client';

import { useActionState, useTransition, type FormEvent } from 'react';
import { FileField } from '../file-field';
import { BOOK_FIELDS, BOOK_FIELD_FA } from '@/lib/books-fields.mjs';
import { importBooksFileAction, previewBooksFileAction, type BooksState } from './books-actions';

const fa = (n: number | undefined) => new Intl.NumberFormat('fa-IR').format(Math.round(n ?? 0));
const faDate = (iso?: string | null) => (iso ? new Intl.DateTimeFormat('fa-IR-u-ca-persian', { dateStyle: 'medium' }).format(new Date(`${iso}T12:00:00Z`)) : '');
const SKIP_FA: Record<string, string> = {
  totals: 'سطر جمع', returns: 'برگشت از خرید', no_date: 'بدون تاریخ خوانا', no_amount: 'بدون مبلغ', no_product: 'بدون کالا', no_title: 'بدون عنوان', before: 'پیش از تاریخ «از»',
};

/**
 * A purchases or an expenses file from accounting software: choose it -> see what was understood (nothing stored) ->
 * post it to the books. Same pattern as the sales file (the form sends the file again for step 2).
 */
export function BooksFileWizard() {
  const [preview, previewAction, previewing] = useActionState<BooksState | null, FormData>(previewBooksFileAction, null);
  const [imported, importAction, importing] = useActionState<BooksState | null, FormData>(importBooksFileAction, null);
  const [, startTransition] = useTransition();
  const p = imported?.done ? imported : preview && !preview.error ? preview : null;
  const err = imported?.error ?? preview?.error;
  const submit = (e: FormEvent<HTMLFormElement>) => {
    e.preventDefault();
    const fd = new FormData(e.currentTarget);
    const step = ((e.nativeEvent as SubmitEvent).submitter as HTMLButtonElement | null)?.value;
    startTransition(() => (step === 'import' ? importAction(fd) : previewAction(fd)));
  };
  const isP = p?.kind === 'purchase';
  return (
    <form className="import-form books-file" style={{ display: 'grid', gap: 10 }} onSubmit={submit}>
      <label htmlFor="bfile">فایل خرید یا هزینه (اکسل xlsx یا CSV، حداکثر ۵ مگابایت)</label>
      <FileField id="bfile" name="file" accept=".xlsx,.csv,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet,text/csv" required />
      <div className="inline-form">
        <label>نوع فایل
          <select name="kind" defaultValue={p?.kind ?? 'auto'}>
            <option value="auto">خودکار تشخیص بده</option><option value="purchase">خرید کالا از تأمین‌کننده</option><option value="expense">هزینه‌ها (اجاره، حقوق، قبض…)</option>
          </select>
        </label>
        <label>مبلغ‌های فایل به
          <select name="unit" defaultValue={p?.unit ?? 'rial'}><option value="rial">ریال</option><option value="toman">تومان</option></select>
        </label>
        <label>فقط از تاریخ (اختیاری)
          <input name="from" placeholder="۱۴۰۵/۰۱/۰۱" style={{ inlineSize: 120 }} />
        </label>
      </div>
      <div className="inline-form">
        <label>پول خریدها
          <select name="pay" defaultValue={p?.pay ?? 'clearing'}>
            <option value="clearing">در همان نرم‌افزار تسویه شده</option><option value="credit">هنوز بدهکار تأمین‌کننده‌ایم (نسیه)</option>
          </select>
        </label>
        <label>حاشیه سود تقریبی برای قیمت فروش کالاهای تازه (٪)
          <input name="margin" inputMode="numeric" defaultValue={String(p?.margin ?? 30)} style={{ inlineSize: 60 }} />
        </label>
      </div>
      {p?.headers && p.kind && (
        <details open={!p.done}>
          <summary>ستون‌ها چطور خوانده شدند (اگر اشتباه است، درستش کنید و دوباره «بررسی» بزنید)</summary>
          <input type="hidden" name="kind_shown" value={p.kind} />
          <div className="form-grid" style={{ marginBlockStart: 8 }}>
            {BOOK_FIELDS[p.kind].map((f: string) => (
              <label key={f}>{BOOK_FIELD_FA[f]}
                <select name={`map_${f}`} defaultValue={p.map?.[f] === undefined ? '' : String(p.map[f])}>
                  <option value="">— ندارد —</option>
                  {p.headers!.map((h, i) => <option key={i} value={i}>{h || `ستون ${fa(i + 1)}`}</option>)}
                </select>
              </label>
            ))}
          </div>
        </details>
      )}
      <div className="inline-form">
        <button className="btn" type="submit" value="preview" disabled={previewing || importing}>{previewing ? 'در حال بررسی…' : 'بررسی (بدون ذخیره)'}</button>
        {p && !p.done && (
          <button className="btn btn-primary" type="submit" value="import" disabled={previewing || importing}>
            {importing ? 'در حال ثبت…' : `ثبت ${fa(p.docs)} ${isP ? 'خرید' : 'هزینه'} در دفاتر`}
          </button>
        )}
      </div>
      {err && <p className="notice danger-notice" role="alert">{err}</p>}
      {p && (
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <strong>{p.done ? 'در دفاتر ثبت شد.' : `پیش‌نمایش «${p.fileName}» (${isP ? 'خرید' : 'هزینه'})؛ هنوز چیزی ذخیره نشده است.`}</strong>
          <p style={{ margin: 0 }}>
            {isP
              ? <>{fa(p.docs)} فاکتور خرید ({fa(p.lines)} قلم) از {faDate(p.first)} تا {faDate(p.last)}، از {fa(p.suppliers)} تأمین‌کننده{p.newSuppliers ? ` (${fa(p.newSuppliers)} تازه)` : ''}؛ جمع {fa(p.total)} تومان.</>
              : <>{fa(p.docs)} هزینه از {faDate(p.first)} تا {faDate(p.last)}؛ جمع {fa(p.total)} تومان.</>}
          </p>
          {isP && (p.newProducts ?? 0) > 0 && (
            <p className="muted" style={{ margin: 0 }}>{fa(p.newProducts)} کالا هنوز در اپ نیست و ساخته می‌شود؛ قیمت خرید از فایل، قیمت فروش با حاشیه {fa(p.margin)}٪ (بعداً در «کالاها» درستش کنید).</p>
          )}
          {!isP && p.accounts && (
            <ul className="plain-list">{p.accounts.map((a) => <li key={a.name}>{a.name}: {fa(a.count)} ردیف، {fa(a.amount)} تومان</li>)}</ul>
          )}
          {p.skipped && Object.values(p.skipped).some((n) => n > 0) && (
            <p className="muted" style={{ margin: 0 }}>
              کنار گذاشته شد: {Object.entries(p.skipped).filter(([, n]) => n > 0).map(([k, n]) => `${fa(n)} ${SKIP_FA[k] ?? k}`).join('، ')}.
            </p>
          )}
          {isP && !p.done && (
            <p className="notice warn-notice" style={{ margin: 0 }}>
              خریدها کالا را به انبار اضافه می‌کنند و قیمت خرید را به‌روز می‌کنند.
              {p.opening ? ` موجودی اول دوره در ${faDate(p.opening)} ثبت شده است؛ خریدهای پیش از آن را با «فقط از تاریخ» کنار بگذارید تا انبار دو بار شمرده نشود.`
                : ' اگر موجودی فعلی انبار را جدا ثبت کرده‌اید، فقط خریدهای بعد از آن را وارد کنید (فقط از تاریخ).'}
            </p>
          )}
          {p.sample && !p.done && <ul className="plain-list">{p.sample.map((s, i) => <li key={i}>{s}</li>)}</ul>}
          {p.done && (
            <ul className="plain-list">
              <li>{fa(p.posted)} سند تازه ثبت شد{p.reused ? `؛ ${fa(p.reused)} سند قبلاً ثبت شده بود و تکرار نشد` : ''}.</li>
              {p.failed?.map((f) => <li key={f.reason}>{fa(f.count)} سند ثبت نشد: {f.reason}.</li>)}
              {(p.pay === 'clearing' || !isP) && <li className="muted">پرداخت‌ها در حساب «تسویه در نرم‌افزار حسابداری» آمده‌اند تا موجودی صندوق و بانک واقعی شما دست نخورد.</li>}
            </ul>
          )}
        </div></div>
      )}
    </form>
  );
}
