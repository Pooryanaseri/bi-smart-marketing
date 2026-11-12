'use client';

import { useActionState } from 'react';
import { FileField } from '../file-field';
import { scanAction, type ScanState } from './actions';

const fa = (n: number) => new Intl.NumberFormat('fa-IR').format(Math.round(n));
const pct = (x: number) => `${fa(x * 100)}٪`;
const pct1 = (x: number) => `${new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 1 }).format(x * 100)}٪`;
const money = (n: number) => (n >= 1e9 ? `${new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 1 }).format(n / 1e9)} میلیارد تومان`
  : n >= 1e6 ? `${new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 1 }).format(n / 1e6)} میلیون تومان` : `${fa(n)} تومان`);
const faDate = (iso: string) => new Intl.DateTimeFormat('fa-IR-u-ca-persian', { dateStyle: 'medium' }).format(new Date(`${iso}T12:00:00Z`));

/** Upload -> the report, on the same page. */
export function ScanForm({ signup }: { signup: boolean }) {
  const [s, action, pending] = useActionState<ScanState | null, FormData>(scanAction, null);
  const r = s?.report;
  return (
    <div style={{ display: 'grid', gap: 14 }}>
      <form action={action} className="import-form" style={{ display: 'grid', gap: 10 }}>
        <label htmlFor="scanfile">فایل فروش (اکسل xlsx یا CSV؛ هر سطر یک قلم فروخته‌شده)</label>
        <FileField id="scanfile" name="file" accept=".xlsx,.csv" required />
        <label>مبلغ‌ها به
          <select name="unit" defaultValue="rial"><option value="rial">ریال</option><option value="toman">تومان</option></select>
        </label>
        <button type="submit" className="btn btn-primary" disabled={pending}>{pending ? 'در حال خواندن…' : 'اسکن کن'}</button>
        <p className="muted" style={{ margin: 0 }}>فایل شما فقط همین‌جا خوانده می‌شود و هیچ جا ذخیره نمی‌شود.</p>
      </form>
      {s?.error && <p className="notice danger-notice" role="alert">{s.error}</p>}
      {r && (
        <section className="scan-report" aria-labelledby="scan-h">
          <h2 id="scan-h" style={{ margin: 0 }}>نتیجه اسکن</h2>
          <p className="muted" style={{ margin: 0 }}>
            {fa(s!.lines!)} ردیف، {fa(r.orders)} فاکتور از {faDate(r.from)} تا {faDate(r.to)}؛ جمع فروش {money(r.revenue)}، میانگین هر فاکتور {money(r.aov)}.
          </p>
          <ul className="scan-findings">
            {r.leaving.count > 0 && (
              <li className="bad">
                <strong>{fa(r.leaving.count)} مشتری همیشگی دیر کرده‌اند.</strong> در یک سال {money(r.leaving.spendYear)} از شما خریدند و حالا از فاصله معمولشان خیلی گذشته است.
                {r.leaving.examples.length > 0 && <span className="muted"> مثلاً {r.leaving.examples.slice(0, 3).map((c) => `${c.name ?? 'بی‌نام'} (${fa(c.since)} روز؛ معمولاً هر ${fa(c.usual)} روز)`).join('، ')}.</span>}
              </li>
            )}
            {r.stopped.count > 0 && (
              <li className="bad">
                <strong>{fa(r.stopped.count)} کالا ۶۰ روز است فروش نرفته.</strong> قبلاً روی هم ماهی حدود {money(r.stopped.monthly)} فروش داشتند.
                <span className="muted"> مثلاً {r.stopped.examples.slice(0, 3).map((p) => p.name).join('، ')}.</span>
              </li>
            )}
            {r.pair && (
              <li className="good">
                <strong>«{r.pair.a}» و «{r.pair.b}» در {fa(r.pair.orders)} فاکتور با هم خریده شدند.</strong> یک پیشنهاد ترکیبی سودآور اینجاست.
              </li>
            )}
            {r.customers > 0 && (
              <li>
                <strong>۲۰٪ مشتریانتان {pct(r.top20Share)} از فروشِ مشتریان شناخته‌شده را می‌سازند.</strong> {fa(r.regulars)} نفر بیش از یک بار خریده‌اند ({pct(r.regularShare)}).
              </li>
            )}
            {r.identifiedShare < 0.5 && (
              <li className="bad">
                <strong>فقط {pct(r.identifiedShare)} فروش به مشتری شناخته‌شده وصل است.</strong> با پرسیدن شماره موقع فروش، می‌شود بقیه را هم برگرداند.
              </li>
            )}
            {/* 0197: profit, only from lines that carry a purchase price */}
            {r.profit && r.profit.under.lines > 0 && (
              <li className="bad">
                <strong>{fa(r.profit.under.lines)} ردیف زیر قیمت خرید فروخته شده:</strong> {money(r.profit.under.loss)} زیان.
                <span className="muted"> بیشترین: {r.profit.under.examples.map((u) => `${u.name} (${money(u.loss)})`).join('، ')}.</span>
              </li>
            )}
            {r.discount.total > 0 && (
              <li className={r.discount.share > 0.05 ? 'bad' : undefined}>
                <strong>{money(r.discount.total)} تخفیف داده شده؛ {pct1(r.discount.share)} فروش پیش از تخفیف.</strong>
                {r.discount.share > 0.05 && <span className="muted"> هر تخفیفی که مشتری را برنگرداند، مستقیم از سود کم می‌شود.</span>}
              </li>
            )}
            {r.profit && r.profit.costShare >= 0.8 && (
              <li className="good">
                <strong>سود خالص در این فایل {money(r.profit.profit)} است (حاشیه {pct(r.profit.margin)}).</strong>
                {r.profit.profit90 != null && <> سود ۹۰ روز اخیر {money(r.profit.profit90)}؛ این سود معمول سه ماه شماست و هدف سود اپ از همین عدد شروع می‌شود، بعد ابزارها فقط به اندازه شاهدشان اضافه می‌شوند.</>}
              </li>
            )}
            {(!r.profit || r.profit.costShare < 0.5) && (
              <li><strong>در این فایل قیمت خرید بیشتر کالاها نیست.</strong> <span className="muted">اگر ستون «قیمت خرید» یا «بهای تمام‌شده» را هم بیاورید، سود واقعی و فروش زیر قیمت خرید هم دیده می‌شود.</span></li>
            )}
            {r.leaving.count === 0 && r.stopped.count === 0 && !r.pair && <li>در این فایل نشانه روشنی از مشتری یا کالای از دست‌رفته پیدا نشد.</li>}
          </ul>
          {s!.skipped && (s!.skipped.totals + s!.skipped.returns + s!.skipped.no_date + s!.skipped.no_amount) > 0 && (
            <p className="muted" style={{ margin: 0 }}>کنار گذاشته شد: {fa(s!.skipped.totals)} سطر جمع، {fa(s!.skipped.returns)} برگشت، {fa(s!.skipped.no_date + s!.skipped.no_amount)} سطر بدون تاریخ یا مبلغ خوانا.</p>
          )}
          <div className="scan-cta">
            <p style={{ margin: 0 }}>
              اپ همین را هر روز نشان می‌دهد و با یک لمس پیام برگشت، پیشنهاد ترکیبی و فهرست تماس آماده می‌کند؛ هر ماه هم می‌گوید چقدر سود اضافه آورد.
            </p>
            {signup ? <a className="btn btn-primary" href="/signup">شروع ۱۴ روز رایگان</a> : <a className="btn" href="/login">ورود</a>}
            <span className="muted">پس از ثبت‌نام، همین فایل را در «ورود داده» بدهید تا همه‌چیز آماده شود.</span>
          </div>
        </section>
      )}
    </div>
  );
}
