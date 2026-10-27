import { redirect } from 'next/navigation';
import { withPublicActions } from '@/lib/db';
import { toman } from '@/lib/explain.mjs';
import { faDate, faInt } from '@/lib/format';
import { ShareButtons } from '../../i/[code]/share-buttons';
import { MadeWith } from '../../made-with';

export const dynamic = 'force-dynamic';

// «صفحه من» (migration 0137): the customer's own wallet, points, last purchases and friend link, by a random code.
// Every figure is the store's real record; opening the page records nothing.
const CODE = /^[0-9A-Za-z]{10}$/;
interface Mine {
  store: string; first_name: string | null; wallet: number; subscribed: boolean;
  credits: { amount: number; expires_at: string | null; reason: string }[];
  points: { points: number; tier: string | null } | null;
  purchases: { at: string; number: string | null; total: number }[];
  gift: { link: string; amount: number; days: number } | null;
}

async function optOut(formData: FormData) {
  'use server';
  const code = String(formData.get('code') ?? '');
  if (!CODE.test(code)) redirect('/m/invalid');
  await withPublicActions((db) => db.query('SELECT public.opt_out_by_page($1)', [code]));
  redirect(`/m/${code}?state=opted_out`);
}

export default async function MyPage({ params, searchParams }: { params: Promise<{ code: string }>; searchParams: Promise<{ state?: string }> }) {
  const { code } = await params;
  const { state } = await searchParams;
  const m: Mine | null = CODE.test(code)
    ? await withPublicActions(async (db) => (await db.query('SELECT public.customer_page($1) AS p', [code])).rows[0].p) : null;
  const base = (process.env.APP_BASE_URL ?? '').replace(/\/$/, '');
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body" style={{ display: 'grid', gap: 14 }}>
          {!m ? <p className="notice">این پیوند معتبر نیست یا ناقص کپی شده است.</p> : (
            <>
              <div>
                <div className="muted">{m.store}</div>
                <h1 style={{ margin: 0, fontSize: 21 }}>{m.first_name ? `${m.first_name} عزیز، خوش آمدید` : 'صفحه شما'}</h1>
              </div>
              <section className="my-wallet" aria-label="کیف پول">
                <div className="muted">موجودی کیف پول شما</div>
                <div className="kpi-value">{toman(m.wallet)}</div>
                {m.credits.length > 0 && (
                  <ul className="plain-list">
                    {m.credits.map((c, i) => <li key={i}>{toman(c.amount)} · {c.reason}{c.expires_at ? ` · تا ${faDate(c.expires_at)}` : ''}</li>)}
                  </ul>
                )}
                {Number(m.wallet) > 0 && <p className="muted" style={{ margin: 0 }}>هنگام خرید شماره همراهتان را بگویید تا از مبلغ خرید کم شود.</p>}
              </section>
              {m.points && <p style={{ margin: 0 }}>امتیاز باشگاه: <strong>{faInt(m.points.points)}</strong>{m.points.tier ? ` · رده ${m.points.tier}` : ''}</p>}
              {m.gift && (
                <section className="gift-share" aria-label="هدیه برای دوست">
                  <h2 style={{ margin: 0, fontSize: 17 }}>🎁 {toman(m.gift.amount)} هدیه برای دوستتان</h2>
                  <p style={{ margin: 0 }}>این پیوند را برای دوستی بفرستید که هنوز از {m.store} خرید نکرده است؛ او هدیه خرید اول می‌گیرد و پس از خریدش شما هم پاداش می‌گیرید.</p>
                  <ShareButtons url={`${base}/g/${m.gift.link}`} text={`از ${m.store} خرید کردم و راضی بودم. با این پیوند ${toman(m.gift.amount)} هدیه برای خرید اولت می‌گیری:`} />
                </section>
              )}
              {m.purchases.length > 0 && (
                <section aria-label="خریدهای اخیر">
                  <div className="muted">خریدهای اخیر</div>
                  <ul className="plain-list">
                    {m.purchases.map((p, i) => <li key={i}>{faDate(p.at)}{p.number ? ` · ${p.number}` : ''} · {toman(p.total)}</li>)}
                  </ul>
                </section>
              )}
              {state === 'opted_out' || !m.subscribed
                ? <p className="muted" style={{ margin: 0 }}>پیامک تبلیغاتی این فروشگاه برای شما خاموش است.</p>
                : <form action={optOut}><input type="hidden" name="code" value={code} /><button type="submit" className="btn">دیگر پیامک تبلیغاتی نفرستید</button></form>}
              <p className="muted" style={{ margin: 0 }}>این صفحه فقط با پیوند خودتان باز می‌شود؛ آن را با کسی به اشتراک نگذارید.</p>
            </>
          )}
        </div>
      </div>
      {CODE.test(code) && <MadeWith kind="m" code={code} />}
    </main>
  );
}
