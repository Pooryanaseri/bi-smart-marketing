import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { toman } from '@/lib/explain.mjs';
import { faInt } from '@/lib/format';
import { getContent } from '@/modules/content';
import { proposeBundleAction } from '../actions';
import { ShareButtons } from '../i/[code]/share-buttons';

export const dynamic = 'force-dynamic';

/** «پیشنهاد و محتوای هفته» (L3): offers that leave more profit, and what to post each day, from the store's own data. */
export default async function ContentPage({ searchParams }: { searchParams: Promise<{ g?: string; proposed?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const sp = await searchParams;
  const g = Number(sp.g);
  const guarantee = Number.isInteger(g) && g >= 1 && g <= 30 ? g : null;
  const base = (process.env.APP_BASE_URL ?? '').replace(/\/$/, '');
  const asOf = analyticsAsOf();
  const { store, v } = await withTenant(claims, async (db) => {
    const store = (await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name ?? '';
    return { store, v: await getContent(db, asOf, store, guarantee, base) };
  });

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>پیشنهاد و محتوای هفته</h1>
          <div className="muted">پیشنهادی که مشتری نمی‌تواند رد کند و هنوز سود بیشتری می‌گذارد؛ و متن آماده هر روز هفته از داده خود فروشگاه</div>
        </div>
      </header>
      {sp.proposed && <p className="notice" role="status">پیشنهاد ثبت شد و در «سبد و باندل» منتظر تأیید مالک است. پس از تأیید، تخفیفش در فروش اعمال و نتیجه‌اش سنجیده می‌شود.</p>}

      <section aria-labelledby="offer-h" style={{ display: 'grid', gap: 12 }}>
        <div className="section-head"><h2 id="offer-h" style={{ margin: 0 }}>🎁 پیشنهاد مقاومت‌ناپذیر</h2></div>
        <form method="get" className="inline-form">
          <label>اگر کالای ناراضی را پس می‌گیرید، تا چند روز؟
            <input name="g" inputMode="numeric" defaultValue={guarantee ? String(guarantee) : ''} placeholder="مثلاً ۷" style={{ inlineSize: 70 }} />
          </label>
          <button type="submit" className="btn">به متن‌ها اضافه کن</button>
          <span className="muted">فقط ضمانتی را بنویسید که واقعاً می‌دهید.</span>
        </form>
        {v.offers.length === 0 && <p className="muted">هنوز ترکیبی که هم مشتری بخواهد و هم سود اضافه بگذارد پیدا نشده است. با فروش بیشتر، تحلیل سبد کامل‌تر می‌شود.</p>}
        {v.offers.map((o) => (
          <article key={`${o.antecedentId}:${o.consequentId}`} className="card">
            <div className="card-body" style={{ display: 'grid', gap: 8 }}>
              <h3 style={{ margin: 0 }}>{o.anchorName} + {o.companionName}{o.bonus ? ` + ${o.bonus.name} هدیه` : ''}</h3>
              <p style={{ margin: 0 }}>
                قیمت پیشنهاد <strong>{toman(o.price)}</strong>{o.full > o.price ? <> به جای {toman(o.full)}</> : null}
                {o.discountPct > 0 ? ` (${faInt(o.discountPct)}٪ تخفیف روی ${o.companionName})` : ''}.
                سود اضافه هر فروش: <strong>{toman(o.extraProfit)}</strong>.
              </p>
              <ul className="muted" style={{ margin: 0, paddingInlineStart: 18 }}>{o.why.map((w) => <li key={w}>{w}</li>)}</ul>
              <div className="muted">متن آماده استوری و پست:</div>
              <p className="story-text">{o.text}</p>
              <ShareButtons url="" text={o.text} />
              <form action={proposeBundleAction} className="inline-form">
                <input type="hidden" name="antecedent" value={o.antecedentId} />
                <input type="hidden" name="consequent" value={o.consequentId} />
                <input type="hidden" name="discountPct" value={String(o.discountPct)} />
                <input type="hidden" name="key" value={randomUUID()} />
                <input type="hidden" name="back" value="/content" />
                <button type="submit" className="btn btn-primary">ثبت این پیشنهاد (با تأیید مالک)</button>
                {o.bonus && <span className="muted">هدیه ({o.bonus.name}) را هنگام فروش خودتان کنار بگذارید.</span>}
              </form>
            </div>
          </article>
        ))}
      </section>

      <section aria-labelledby="week-h" style={{ display: 'grid', gap: 12, marginBlockStart: 24 }}>
        <div className="section-head"><h2 id="week-h" style={{ margin: 0 }}>🗓️ برنامه محتوای این هفته</h2></div>
        {v.plan.length === 0 && <p className="muted">هنوز داده کافی برای متن آماده نیست. با ثبت فروش، کالای تازه یا <Link href="/calendar">مناسبت</Link>، این بخش پر می‌شود.</p>}
        {v.plan.map((p) => (
          <article key={p.day} className="card">
            <div className="card-body" style={{ display: 'grid', gap: 6 }}>
              <div className="section-head"><h3 style={{ margin: 0 }}>{p.day}: {p.title}</h3><span className="muted">{p.why}</span></div>
              <p className="story-text">{p.text}</p>
              <ShareButtons url="" text={p.text} />
            </div>
          </article>
        ))}
      </section>
    </main>
  );
}
