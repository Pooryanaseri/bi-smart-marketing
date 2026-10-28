import { headers } from 'next/headers';
import { redirect } from 'next/navigation';
import { withPublicActions } from '@/lib/db';
import { toman } from '@/lib/explain.mjs';
import { faDate, faInt } from '@/lib/format';
import { ipKey, normalizePhone } from '@/lib/local-auth.mjs';
import { MadeWith } from '../../made-with';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';

export const dynamic = 'force-dynamic';

// A pre-order page (migration 0135): the item, its price and arrival, the real number reserved; a reservation needs a
// number and a quantity, no payment. Opening the page records nothing; the message consent is the visitor's own tick.
const CODE = /^[0-9A-Za-z]{10}$/;
interface Page { store: string; title: string; description: string | null; price: number; arrival_date: string; cap: number | null; reserved: number; people: number; open: boolean }
const STATES: Record<string, string> = {
  reserved: 'رزرو شما ثبت شد. وقتی کالا رسید، فروشگاه با شما تماس می‌گیرد.', updated: 'تعداد رزرو شما به‌روز شد.',
  full: 'همه تعدادی که فروشگاه می‌آورد رزرو شده است.', closed: 'رزرو این کالا بسته است.', rate: 'تعداد درخواست‌ها زیاد بود؛ کمی بعد دوباره امتحان کنید.',
  invalid: 'شماره همراه یا تعداد درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).',
};

async function reserve(formData: FormData) {
  'use server';
  const code = String(formData.get('code') ?? '');
  if (!CODE.test(code)) redirect('/p/invalid');
  const phone = normalizePhone(String(formData.get('phone') ?? ''));
  const qty = Number(String(formData.get('qty') ?? '1').replace(FA_DIGITS, latinDigit));
  if (!phone || !Number.isInteger(qty)) redirect(`/p/${code}?state=invalid`);
  const ip = (await headers()).get('x-forwarded-for')?.split(',')[0]?.trim() || null;
  const s = await withPublicActions(async (db) => (await db.query<{ s: string }>('SELECT public.reserve_preorder($1, $2, $3, $4, $5, $6) AS s',
    [code, phone, String(formData.get('name') ?? '').slice(0, 80), qty, formData.get('consent') === 'yes', ipKey(ip)])).rows[0].s);
  redirect(`/p/${code}?state=${s}`);
}

export default async function PreorderPage({ params, searchParams }: { params: Promise<{ code: string }>; searchParams: Promise<{ state?: string }> }) {
  const { code } = await params;
  const { state } = await searchParams;
  const p: Page | null = CODE.test(code)
    ? await withPublicActions(async (db) => (await db.query('SELECT public.preorder_page($1) AS p', [code])).rows[0].p) : null;
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body" style={{ display: 'grid', gap: 12 }}>
          {!p ? <p className="notice">این پیوند معتبر نیست یا ناقص کپی شده است.</p> : (
            <>
              <div>
                <div className="muted">{p.store} · پیش‌فروش</div>
                <h1 style={{ margin: 0, fontSize: 22 }}>📦 {p.title}</h1>
              </div>
              {p.description && <p style={{ margin: 0 }}>{p.description}</p>}
              <dl className="receipt-sum">
                <dt>قیمت</dt><dd><strong>{toman(p.price)}</strong></dd>
                <dt>رسیدن حدود</dt><dd>{faDate(p.arrival_date)}</dd>
                <dt>تا الان رزرو شده</dt><dd>{faInt(p.reserved)}{p.cap ? ` از ${faInt(p.cap)}` : ''} عدد</dd>
              </dl>
              {state && STATES[state] && <p className={`notice${state === 'reserved' || state === 'updated' ? ' success-notice' : ''}`} role="status">{STATES[state]}</p>}
              {p.open && state !== 'reserved' && state !== 'updated' && (
                <form action={reserve} style={{ display: 'grid', gap: 10 }}>
                  <input type="hidden" name="code" value={code} />
                  <label style={{ display: 'grid', gap: 4 }}>شماره همراه<input name="phone" inputMode="tel" dir="ltr" placeholder="09121234567" required /></label>
                  <label style={{ display: 'grid', gap: 4 }}>نام (اختیاری)<input name="name" maxLength={80} /></label>
                  <label style={{ display: 'grid', gap: 4 }}>چند عدد؟<input name="qty" inputMode="numeric" defaultValue="1" dir="ltr" required /></label>
                  <label className="consent-check"><input type="checkbox" name="consent" value="yes" />
                    <span>مایلم پیامک خبرهای {p.store} را هم دریافت کنم (اختیاری).</span></label>
                  <button type="submit" className="btn btn-primary">رزرو (بدون پیش‌پرداخت)</button>
                </form>
              )}
              {!p.open && !state && <p className="notice">رزرو این کالا بسته است.</p>}
              <p className="muted" style={{ margin: 0 }}>شماره شما فقط نزد همین فروشگاه می‌ماند و برای خبر دادن رسیدن کالا به کار می‌رود.</p>
            </>
          )}
        </div>
      </div>
      {CODE.test(code) && <MadeWith kind="p" code={code} />}
    </main>
  );
}
