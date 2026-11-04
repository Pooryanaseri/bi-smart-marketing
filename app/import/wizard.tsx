'use client';

import { useActionState } from 'react';
import { FileField } from '../file-field';
import { faInt } from '@/lib/format';
import { importCsvAction, previewCsvAction, type PreviewState } from './actions';

const KIND_FA = { customers: 'مشتریان', products: 'کالاها', invoices: 'فاکتورها' } as const;
const FIELD_FA: Record<string, string> = {
  code: 'کد مشتری', first_name: 'نام', last_name: 'نام خانوادگی', phone: 'موبایل', email: 'ایمیل', birth_date: 'تاریخ تولد', city: 'شهر',
  region: 'استان', marketing_consent: 'رضایت بازاریابی', consent_sms: 'رضایت پیامک', consent_email: 'رضایت ایمیل', sku: 'کد کالا', name: 'نام کالا',
  category: 'دسته', cost_price: 'بهای تمام‌شده', sale_price: 'قیمت فروش', season: 'فصل', reorder_point: 'نقطه سفارش', target_stock: 'موجودی هدف',
  active: 'فعال', currency: 'واحد پول', order_number: 'شماره فاکتور', customer_code: 'کد مشتری', status: 'وضعیت', purchased_at: 'تاریخ خرید',
  shipping_cost: 'هزینه ارسال', tax_amount: 'مالیات', invoice_discount: 'تخفیف فاکتور', total_amount: 'جمع کل', quantity: 'تعداد',
  unit_price: 'قیمت واحد', item_discount: 'تخفیف ردیف', unit_cost: 'بهای واحد',
};

/** Three steps: choose a file -> see exactly what would happen (nothing stored) -> import. */
export function ImportWizard({ issueLabel }: { issueLabel: Record<string, string> }) {
  const [state, preview, pending] = useActionState<PreviewState | null, FormData>(previewCsvAction, null);
  const p = state && !state.error ? state : null;
  return (
    <div style={{ display: 'grid', gap: 12 }}>
      <ol className="steps" aria-label="مراحل">
        <li className={!p ? 'current' : 'done'}>۱. انتخاب فایل</li>
        <li className={p ? 'current' : ''}>۲. بررسی پیش از ورود</li>
        <li>۳. ورود</li>
      </ol>
      <form action={preview} className="import-form">
        <label htmlFor="kind">نوع داده</label>
        <select id="kind" name="kind" className="input" defaultValue={p?.kind ?? 'customers'} required>
          <option value="customers">مشتریان</option>
          <option value="products">کالاها</option>
          <option value="invoices">فاکتورها (هر خط یک ردیف کالا)</option>
        </select>
        <label htmlFor="file">فایل CSV (UTF-8، حداکثر ۲ مگابایت)</label>
        <FileField id="file" name="file" accept=".csv,text/csv" required />
        <button className="btn" type="submit" disabled={pending}>{pending ? 'در حال بررسی…' : 'بررسی (بدون ذخیره)'}</button>
      </form>
      {state?.error && <p className="notice danger-notice" role="alert">{state.error}</p>}
      {p?.summary && (
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 10 }}>
          <strong>پیش‌نمایش ورود {KIND_FA[p.kind!]} از «{p.fileName}» — هنوز چیزی ذخیره نشده است</strong>
          <div className="chips">
            <span>ردیف: {faInt(p.summary.rows)}</span><span>جدید: {faInt(p.summary.inserted)}</span><span>به‌روزرسانی: {faInt(p.summary.updated)}</span>
            <span>نادیده: {faInt(p.summary.skipped)}</span><span className={p.summary.rejected ? 'danger-text' : ''}>رد: {faInt(p.summary.rejected)}</span>
            <span>هشدار: {faInt(p.summary.warnings)}</span>
          </div>
          <details open={p.mapping!.some((m) => !m.field)}>
            <summary>ستون‌ها چطور خوانده شدند ({faInt(p.mapping!.filter((m) => m.field).length)} شناخته‌شده، {faInt(p.mapping!.filter((m) => !m.field).length)} نادیده)</summary>
            <ul className="mapping">{p.mapping!.map((m, i) => (
              <li key={i}><bdi>{m.header}</bdi> ← {m.field ? (FIELD_FA[m.field] ?? m.field) : <span className="muted">نادیده گرفته می‌شود</span>}</li>
            ))}</ul>
          </details>
          {p.issues!.length > 0 && (
            <div className="table-wrap"><table className="table-stack">
              <thead><tr><th className="num">ردیف</th><th>کلید</th><th>نوع</th><th>توضیح</th><th>مقدار</th></tr></thead>
              <tbody>{p.issues!.map((i, n) => (
                <tr key={n}><td className="num">{faInt(i.rowNumber)}</td><td><bdi dir="ltr">{i.recordKey ?? '—'}</bdi></td>
                  <td><span className={`badge ${i.severity === 'error' ? 'danger' : 'warning'}`}>{i.severity === 'error' ? 'رد می‌شود' : 'هشدار'}</span></td>
                  <td className="wrap">{issueLabel[i.code] ?? i.code}</td><td><bdi dir="ltr">{i.value ?? ''}</bdi></td></tr>
              ))}</tbody>
            </table></div>
          )}
          <form action={importCsvAction} className="inline-form">
            <input type="hidden" name="kind" value={p.kind} />
            <textarea name="csvText" defaultValue={p.csvText} hidden readOnly aria-hidden />
            <button className="btn btn-primary" type="submit">
              {p.summary.rejected ? `ورود ${faInt(p.summary.rows - p.summary.rejected)} ردیف درست (ردیف‌های ردشده وارد نمی‌شوند)` : 'ورود همه ردیف‌ها'}
            </button>
            <span className="muted">یا فایل را درست کنید و دوباره بررسی کنید.</span>
          </form>
        </div></div>
      )}
    </div>
  );
}
