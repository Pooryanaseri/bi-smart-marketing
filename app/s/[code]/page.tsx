import {isChannel} from '@/modules/acquisition';
import { headers } from 'next/headers';
import { redirect } from 'next/navigation';
import { withPublicActions } from '@/lib/db';
import { toman } from '@/lib/explain.mjs';
import { ipKey, normalizePhone } from '@/lib/local-auth.mjs';
import { MadeWith } from '../../made-with';

export const dynamic = 'force-dynamic';

// «ویترین آنلاین» (migration 0153): the store's products with price and «موجود / ناموجود» (never a count), for the
// Instagram bio. «می‌خواهم» leaves a number and becomes an inquiry the store follows up; opening the page records nothing.
// The SMS tick is a request the owner confirms, not consent by itself (the number is not verified here).
const CODE = /^[0-9A-Za-z]{10}$/;
const UUID = /^[0-9a-f-]{36}$/i;
interface Item { id: string; name: string; price: number; category: string | null; in_stock: boolean }
interface Page { store: string; bale: string | null; ref: string | null; products: Item[] }
const STATES: Record<string, string> = {
  sent: 'درخواست شما ثبت شد؛ فروشگاه با شما تماس می‌گیرد.',
  rate: 'تعداد درخواست‌ها زیاد بود؛ کمی بعد دوباره امتحان کنید.',
  invalid: 'شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).',
  closed: 'این ویترین الان بسته است.',
};

async function want(formData: FormData) {
  'use server';
  const code = String(formData.get('code') ?? '');
  const product = String(formData.get('product') ?? '');
  if (!CODE.test(code)) redirect('/s/invalid');
  const phone = normalizePhone(String(formData.get('phone') ?? ''));
  if (!phone || !UUID.test(product)) redirect(`/s/${code}?state=invalid#form-${product}`);
  const ip = (await headers()).get('x-forwarded-for')?.split(',')[0]?.trim() || null;
  const source=String(formData.get('via')??'');
  const via=isChannel(source)?source:'direct';
  const s = await withPublicActions(async (db) => {
    await db.query("SELECT set_config('app.storefront_channel',$1,true)",[via]);
    return (await db.query<{ s: string }>('SELECT public.storefront_request($1, $2, $3, $4, $5, $6) AS s',
    [code, product, phone, String(formData.get('name') ?? '').slice(0, 80), formData.get('consent') === 'yes', ipKey(ip)])).rows[0].s; });
  redirect(`/s/${code}?state=${s}&via=${via}&p=${product}#top`);
}

export default async function StorefrontPage({ params, searchParams }: { params: Promise<{ code: string }>; searchParams: Promise<{ state?: string; p?: string;via?:string }> }) {
  const { code } = await params;
  const { state, p: asked,via } = await searchParams;
  const page: Page | null = CODE.test(code)
    ? await withPublicActions(async (db) => (await db.query('SELECT public.storefront_page($1) AS p', [code])).rows[0].p) : null;
  const groups = new Map<string, Item[]>();
  for (const x of page?.products ?? []) { const k = x.category ?? 'سایر'; groups.set(k, [...(groups.get(k) ?? []), x]); }
  const askedName = page?.products.find((x) => x.id === asked)?.name;
  return (
    <main className="shell storefront" id="top">
      {!page ? <div className="card login"><div className="card-body"><p className="notice">این پیوند معتبر نیست یا ویترین فعلاً بسته است.</p></div></div> : (
        <>
          <header style={{ display: 'grid', gap: 4, marginBlockEnd: 12 }}>
            <h1 style={{ margin: 0 }}>{page.store}</h1>
            <div className="muted">قیمت‌ها به تومان · روی «می‌خواهم» بزنید تا فروشگاه با شما تماس بگیرد</div>
            {page.bale && <a className="btn" href={`https://ble.ir/${page.bale}`} target="_blank" rel="noopener noreferrer">پیام در بله</a>}
          </header>
          {state && STATES[state] && (
            <p className={`notice${state === 'sent' ? ' success-notice' : ''}`} role="status">
              {state === 'sent' && askedName ? `«${askedName}»: ` : ''}{STATES[state]}
              {state === 'sent' && page.bale && <> برای سریع‌تر شدن، در <a href={`https://ble.ir/${page.bale}`} target="_blank" rel="noopener noreferrer">بله</a> هم پیام بدهید.</>}
            </p>
          )}
          {page.products.length === 0 && <p className="muted">فعلاً کالایی در ویترین نیست.</p>}
          {[...groups.entries()].map(([cat, items]) => (
            <section key={cat} aria-label={cat} style={{ display: 'grid', gap: 8, marginBlockEnd: 16 }}>
              <h2 style={{ margin: 0, fontSize: 17 }}>{cat}</h2>
              <ul className="storefront-list">
                {items.map((x) => (
                  <li key={x.id} className="card" id={`form-${x.id}`}><div className="card-body" style={{ display: 'grid', gap: 6 }}>
                    <div className="storefront-row">
                      <strong>{x.name}</strong>
                      <span>{toman(x.price)}</span>
                    </div>
                    <span className={`badge ${x.in_stock ? 'success' : 'warning'}`} style={{ justifySelf: 'start' }}>{x.in_stock ? 'موجود' : 'ناموجود'}</span>
                    <details>
                      <summary className="btn btn-primary">{x.in_stock ? 'می‌خواهم' : 'وقتی رسید خبرم کنید'}</summary>
                      <form action={want} style={{ display: 'grid', gap: 8, marginBlockStart: 8 }}>
                        <input type="hidden" name="via" value={typeof via==="string"&&isChannel(via)?via:"direct"} />
                        <input type="hidden" name="code" value={code} />
                        <input type="hidden" name="product" value={x.id} />
                        <label style={{ display: 'grid', gap: 4 }}>شماره همراه<input name="phone" inputMode="tel" dir="ltr" placeholder="09121234567" required /></label>
                        <label style={{ display: 'grid', gap: 4 }}>نام (اختیاری)<input name="name" maxLength={80} /></label>
                        <label className="consent-check"><input type="checkbox" name="consent" value="yes" />
                          <span>مایلم پیامک خبرهای {page.store} را هم دریافت کنم (اختیاری).</span></label>
                        <button type="submit" className="btn btn-primary">ثبت درخواست</button>
                      </form>
                    </details>
                  </div></li>
                ))}
              </ul>
            </section>
          ))}
          <p className="muted">شماره شما فقط نزد همین فروشگاه می‌ماند و برای پاسخ به همین درخواست به کار می‌رود.</p>
        </>
      )}
      {page?.ref && <MadeWith />}
    </main>
  );
}
