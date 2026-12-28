import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { toman } from '@/lib/explain.mjs';
import { faInt } from '@/lib/format';
import { getCaptionInput, getContent } from '@/modules/content';
import { buildCaption, TONES } from '@/lib/caption.mjs';
import { proposeBundleAction } from '../actions';
import { ShareButtons } from '../i/[code]/share-buttons';

export const dynamic = 'force-dynamic';

/** «محتوا و پیام‌ها» (L3): offers that leave more profit, and what to post each day, from the store's own data. */
export default async function ContentPage({ searchParams }: { searchParams: Promise<{ g?: string; proposed?: string; cp?: string; tone?: string }> }) {
  const claims = await getSessionClaims('/content');
  if (!claims) redirect('/');
  const sp = await searchParams;
  const g = Number(sp.g);
  const guarantee = Number.isInteger(g) && g >= 1 && g <= 30 ? g : null;
  const base = (process.env.APP_BASE_URL ?? '').replace(/\/$/, '');
  const asOf = analyticsAsOf();
  const cp = sp.cp && /^[0-9a-f-]{36}$/i.test(sp.cp) ? sp.cp : null;
  const tone = sp.tone && sp.tone in TONES ? sp.tone : 'friendly';
  const { store, v, ci } = await withTenant(claims, async (db) => {
    const store = (await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name ?? '';
    return { store, v: await getContent(db, asOf, store, guarantee, base), ci: await getCaptionInput(db, asOf, cp) };
  });
  const cap = ci.product ? buildCaption(ci.product, { store, tone, slot: ci.slot }) : null;

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>محتوا و پیام‌ها</h1>
          <div className="muted">پیشنهاد متناسب با فروشگاه و هنوز سود بیشتری می‌گذارد؛ و متن آماده هر روز هفته از داده خود فروشگاه</div>
        </div>
      </header>
      <nav className="inline-form"><Link href="/calendar">تقویم</Link><Link href="/gifts">هدیه و معرفی</Link>
      {claims.seller_role!=='staff'&&<Link href="/settings/coach-copy">ویرایش پیامک جذب</Link>}
      {claims.seller_role==='owner'&&<Link href="/acquisition/outreach">نتیجه انتشار</Link>}</nav>
      {claims.seller_role === "owner" && <Link className="btn btn-primary" href={cp ? "/content/studio?product="+cp : "/content/studio"}>استودیوی محتوا · طراحی پست و استوری</Link>}
      {sp.proposed && <p className="notice" role="status">پیشنهاد ثبت شد و در «سبد و بسته» منتظر تأیید مالک است. پس از تأیید، تخفیفش در فروش اعمال و نتیجه‌اش سنجیده می‌شود.</p>}

      <details className="home-more" open={!!sp.g}><summary>پیشنهاد فروش و متن آماده</summary><section aria-labelledby="offer-h" style={{ display: 'grid', gap: 12 }}>
        <div className="section-head"><h2 id="offer-h" style={{ margin: 0 }}>🎁 پیشنهاد فروش</h2></div>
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
      </section></details>

      <details className="home-more"><summary>برنامه هفتگی</summary><section aria-labelledby="week-h" style={{ display: 'grid', gap: 12, marginBlockStart: 24 }}>
        <div className="section-head"><h2 id="week-h" style={{ margin: 0 }}>🗓️ برنامه محتوای این هفته</h2></div>
        <p className="muted" style={{ margin: 0 }}>برای یک کالای دلخواه، پایین همین صفحه «کپشن کالا» را ببینید.</p>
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
      </section></details>

      <details className="home-more"><summary>نوشتن کپشن کالا</summary><section aria-labelledby="cap-h" style={{ display: 'grid', gap: 12, marginBlockStart: 24 }}>
        <div className="section-head"><h2 id="cap-h" style={{ margin: 0 }}>✍️ کپشن کالا</h2></div>
        <form method="get" action="/content#cap-h" className="inline-form">
          <select name="cp" defaultValue={cp ?? ''} aria-label="کالا" required>
            <option value="">— کالا —</option>
            {ci.products.map((x) => <option key={x.id} value={x.id}>{x.name}</option>)}
          </select>
          <select name="tone" defaultValue={tone} aria-label="لحن">
            {Object.entries(TONES).map(([k, l]) => <option key={k} value={k}>{l}</option>)}
          </select>
          <button type="submit" className="btn btn-primary">بنویس</button>
        </form>
        {cap && (
          <article className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            {cap.caption ? (
              <>
                <p className="story-text">{cap.caption}{'\n\n'}{cap.hashtags.join(' ')}</p>
                <ShareButtons url="" text={`${cap.caption}\n\n${cap.hashtags.join(' ')}`} />
                {cap.when && <div><strong>کی بگذارید:</strong> {cap.when.text} <span className="muted">· {cap.when.why}</span></div>}
              </>
            ) : <p style={{ margin: 0 }}>این کالا الان موجودی ندارد؛ برای کالای ناموجود پست نگذارید.</p>}
            <ul className="muted" style={{ margin: 0, paddingInlineStart: 18 }}>{cap.facts.map((f) => <li key={f}>{f}</li>)}</ul>
            <div className="muted">فقط عددهای واقعی فروشگاه؛ بدون «فقط امروز» یا کمبود ساختگی. موجودی فقط وقتی گفته می‌شود که واقعاً کم است.</div>
          </div></article>
        )}
      </section></details>
    </main>
  );
}
