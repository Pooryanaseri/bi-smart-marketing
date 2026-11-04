'use client';

import { useActionState, useTransition, type FormEvent } from 'react';
import { FileField } from '../file-field';
import { FIELDS, FIELD_FA } from '@/lib/sales-fields.mjs';
import { importSalesFileAction, previewSalesFileAction, type SalesState } from './sales-actions';

const fa = (n: number | undefined) => new Intl.NumberFormat('fa-IR').format(Math.round(n ?? 0));
const faDate = (iso?: string) => (iso ? new Intl.DateTimeFormat('fa-IR-u-ca-persian', { dateStyle: 'medium' }).format(new Date(`${iso}T12:00:00Z`)) : '');
const KIND_FA: Record<string, string> = { products: 'کالاها', customers: 'مشتریان', invoices: 'فاکتورها' };

/**
 * One sales file from accounting software: choose it -> see what was understood (nothing stored; correct any column)
 * -> import. The same form sends the file again for the import, so nothing large travels back and forth.
 */
export function SalesFileWizard() {
  const [preview, previewAction, previewing] = useActionState<SalesState | null, FormData>(previewSalesFileAction, null);
  const [imported, importAction, importing] = useActionState<SalesState | null, FormData>(importSalesFileAction, null);
  const [, startTransition] = useTransition();
  const p = imported?.done ? imported : preview && !preview.error ? preview : null;
  const err = imported?.error ?? preview?.error;
  // sent by hand, not as a form action: React resets a form after its action, and the chosen file must stay for step 2
  const submit = (e: FormEvent<HTMLFormElement>) => {
    e.preventDefault();
    const fd = new FormData(e.currentTarget);
    const step = ((e.nativeEvent as SubmitEvent).submitter as HTMLButtonElement | null)?.value;
    startTransition(() => (step === 'import' ? importAction(fd) : previewAction(fd)));
  };
  return (
    <form className="import-form sales-file" style={{ display: 'grid', gap: 10 }} onSubmit={submit}>
      <label htmlFor="sfile">فایل فروش (اکسل xlsx یا CSV، حداکثر ۵ مگابایت)</label>
      <FileField id="sfile" name="file" accept=".xlsx,.csv,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet,text/csv" required />
      <div className="inline-form">
        <label>مبلغ‌های فایل به
          <select name="unit" defaultValue={p?.unit ?? 'rial'}><option value="rial">ریال</option><option value="toman">تومان</option></select>
        </label>
        <label>اگر قیمت خرید در فایل نیست، حاشیه سود تقریبی (٪)
          <input name="margin" inputMode="numeric" defaultValue={String(p?.margin ?? 30)} style={{ inlineSize: 60 }} />
        </label>
      </div>
      {p?.headers && (
        <details open={!p.done}>
          <summary>ستون‌ها چطور خوانده شدند (اگر اشتباه است، درستش کنید و دوباره «بررسی» بزنید)</summary>
          <div className="form-grid" style={{ marginBlockStart: 8 }}>
            {FIELDS.map((f) => (
              <label key={f}>{FIELD_FA[f]}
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
            {importing ? 'در حال ورود…' : `ورود ${fa(p.invoices)} فاکتور`}
          </button>
        )}
      </div>
      {err && <p className="notice danger-notice" role="alert">{err}</p>}
      {p && (
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <strong>{p.done ? 'وارد شد.' : `پیش‌نمایش «${p.fileName}»؛ هنوز چیزی ذخیره نشده است.`}</strong>
          <p style={{ margin: 0 }}>
            {fa(p.lines)} ردیف فروش از {faDate(p.from)} تا {faDate(p.to)}: {fa(p.invoices)} فاکتور، {fa(p.customers)} مشتری، {fa(p.products)} کالا؛
            جمع فروش {fa(p.revenue)} تومان.
          </p>
          {p.skipped && Object.values(p.skipped).some((n) => n > 0) && (
            <p className="muted" style={{ margin: 0 }}>
              کنار گذاشته شد: {[['totals', 'سطر جمع'], ['returns', 'برگشت از فروش'], ['no_date', 'بدون تاریخ خوانا'], ['no_amount', 'بدون مبلغ'], ['no_product', 'بدون کالا']]
                .filter(([k]) => p.skipped![k as keyof typeof p.skipped] > 0).map(([k, l]) => `${fa(p.skipped![k as keyof typeof p.skipped])} ${l}`).join('، ')}.
            </p>
          )}
          {(p.estimatedCost ?? 0) > 0 && (
            <p className="notice warn-notice" style={{ margin: 0 }}>
              برای {fa(p.estimatedCost)} کالا قیمت خرید در فایل نبود و با حاشیه {fa(p.margin)}٪ تخمین زده شد. برای سود دقیق، بعداً قیمت خریدشان را در «کالاها» درست کنید.
            </p>
          )}
          {!p.done && ((p.productIssues ?? 0) > 0 || (p.customerIssues ?? 0) > 0) && (
            <p className="notice warn-notice" style={{ margin: 0 }}>{fa(p.productIssues)} کالا و {fa(p.customerIssues)} مشتری خطا دارند و وارد نمی‌شوند؛ جزئیات پس از ورود در فهرست ورودها می‌آید.</p>
          )}
          {p.sample && !p.done && (
            <ul className="plain-list">{p.sample.map((s, i) => <li key={i}>{faDate(s.date)} · {s.product} · {fa(s.quantity)} × {fa(s.unitPrice)} تومان{s.customer ? ` · ${s.customer}` : ''}</li>)}</ul>
          )}
          {p.done && p.results && (
            <ul className="plain-list">{p.results.map((r, i) => (
              <li key={i}>{KIND_FA[r.kind]}: {fa(r.summary.inserted)} تازه، {fa(r.summary.updated)} به‌روز، {fa(r.summary.rejected)} رد{r.summary.reused ? ' (قبلاً وارد شده بود)' : ''}</li>
            ))}</ul>
          )}
        </div></div>
      )}
    </form>
  );
}
