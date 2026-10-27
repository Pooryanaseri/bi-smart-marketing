import { redirect } from 'next/navigation';
import { withPublicActions } from '@/lib/db';
import { toman } from '@/lib/explain.mjs';
import { faDate, faInt } from '@/lib/format';
import { ShareButtons } from './share-buttons';
import { MadeWith } from '../../made-with';

export const dynamic = 'force-dynamic';

// The digital receipt (migration 0130), by the code in its SMS. Opening it records nothing; the friend gift is shown
// only when the receipt was queued with one (the sharer eligible, the gift below the average first order's profit).
const CODE = /^[0-9A-Za-z]{10}$/;

interface Receipt {
  store: string; first_name: string | null; order_number: string | null; purchased_at: string; valid: boolean; subscribed: boolean;
  items: { name: string; quantity: number; unit_price: number; line_total: number }[];
  subtotal: number; discount: number; shipping: number; tax: number; total: number; wallet: number;
  gift: { amount: number; days: number; link: string } | null;
  page: string | null;
}

async function optOut(formData: FormData) {
  'use server';
  const code = String(formData.get('code') ?? '');
  if (!CODE.test(code)) redirect('/i/invalid');
  await withPublicActions((db) => db.query('SELECT public.opt_out_by_receipt($1)', [code]));
  redirect(`/i/${code}?state=opted_out`);
}

export default async function ReceiptPage({ params, searchParams }: { params: Promise<{ code: string }>; searchParams: Promise<{ state?: string }> }) {
  const { code } = await params;
  const { state } = await searchParams;
  const r: Receipt | null = CODE.test(code)
    ? await withPublicActions(async (db) => (await db.query('SELECT public.receipt_page($1) AS p', [code])).rows[0].p)
    : null;
  const base = (process.env.APP_BASE_URL ?? '').replace(/\/$/, '');
  const n = (v: unknown) => Number(v) || 0;

  return (
    <main className="shell">
      <div className="card login receipt-page">
        <div className="card-body" style={{ display: 'grid', gap: 12 }}>
          {!r ? <p className="notice">این پیوند معتبر نیست یا ناقص کپی شده است.</p> : (
            <>
              <div>
                <div className="muted">فاکتور خرید{r.order_number ? ` · شماره ${r.order_number}` : ''} · {faDate(r.purchased_at)}</div>
                <h1 style={{ margin: 0, fontSize: 20 }}>{r.store}</h1>
                {r.first_name && <div className="muted">{r.first_name} عزیز، از خریدتان سپاسگزاریم.</div>}
              </div>
              {!r.valid && <p className="notice">این فاکتور لغو یا اصلاح شده است.</p>}
              <table className="receipt-table">
                <thead><tr><th scope="col">کالا</th><th scope="col">تعداد</th><th scope="col">مبلغ</th></tr></thead>
                <tbody>
                  {r.items.map((it, i) => (
                    <tr key={i}><td>{it.name}</td><td>{faInt(it.quantity)}</td><td>{toman(it.line_total)}</td></tr>
                  ))}
                </tbody>
              </table>
              <dl className="receipt-sum">
                {n(r.discount) > 0 && <><dt>تخفیف</dt><dd>{toman(r.discount)}</dd></>}
                {n(r.shipping) > 0 && <><dt>ارسال</dt><dd>{toman(r.shipping)}</dd></>}
                {n(r.tax) > 0 && <><dt>مالیات</dt><dd>{toman(r.tax)}</dd></>}
                {n(r.wallet) > 0 && <><dt>از کیف پول</dt><dd>{toman(r.wallet)}</dd></>}
                <dt><strong>جمع</strong></dt><dd><strong>{toman(r.total)}</strong></dd>
              </dl>

              {r.gift && r.valid && (
                <section className="gift-share" aria-label="هدیه برای دوست">
                  <h2 style={{ margin: 0, fontSize: 17 }}>🎁 {toman(r.gift.amount)} هدیه برای دوستتان</h2>
                  <p style={{ margin: 0 }}>
                    این پیوند را برای دوستی بفرستید که هنوز از {r.store} خرید نکرده است. با ثبت شماره‌اش، {toman(r.gift.amount)} برای خرید اولش هدیه می‌گیرد
                    (تا {faInt(r.gift.days)} روز)، و پس از خرید او شما هم پاداش معرفی می‌گیرید.
                  </p>
                  <ShareButtons url={`${base}/g/${r.gift.link}`}
                    text={`از ${r.store} خرید کردم و راضی بودم. با این پیوند ${toman(r.gift.amount)} هدیه برای خرید اولت می‌گیری:`} />
                </section>
              )}

              {r.page && <p style={{ margin: 0 }}><a className="btn" href={`/m/${r.page}`}>صفحه من: کیف پول، امتیاز و خریدها</a></p>}

              {state === 'opted_out' || !r.subscribed
                ? <p className="muted" style={{ margin: 0 }}>پیامک تبلیغاتی این فروشگاه برای شما خاموش است.</p>
                : (
                  <form action={optOut}>
                    <input type="hidden" name="code" value={code} />
                    <button type="submit" className="btn">دیگر پیامک تبلیغاتی نفرستید</button>
                  </form>
                )}
            </>
          )}
        </div>
      </div>
      {CODE.test(code) && <MadeWith kind="i" code={code} />}
    </main>
  );
}
