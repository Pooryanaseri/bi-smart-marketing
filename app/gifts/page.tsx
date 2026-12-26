import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { toman } from '@/lib/explain.mjs';
import { faDate, faInt } from '@/lib/format';
import { getGifts, getPartners, linkVerdict, partnerText, storyText, type Gate } from '@/modules/gifts';
import { PlainSummary } from '../plain-summary';
import { ShareButtons } from '../i/[code]/share-buttons';
import { linkActiveAction, partnerAction, payoutAction, receiptAction, storyLinkAction } from './actions';

export const dynamic = 'force-dynamic';

const CHANNEL_FA: Record<string, string> = { instagram: 'اینستاگرام', telegram: 'تلگرام', other: 'جای دیگر' };

/** The gate in words: why a gift is or is not allowed, with the numbers behind it (GR-06, GR-09). */
function gateWords(g: Gate): string {
  if (g.basis === 'none') return `هنوز خرید کافی ثبت نشده (${faInt(g.orders)} خرید؛ دست‌کم ۱۰ لازم است) تا معلوم شود هدیه سود می‌ماند یا نه.`;
  const base = g.basis === 'first_orders' ? `سود خالص یک خرید اولِ معمولی ${toman(g.avg_profit)} است (از ${faInt(g.orders)} خرید اول در یک سال)`
    : `سود خالص یک خرید معمولی ${toman(g.avg_profit)} است (از ${faInt(g.orders)} خرید در یک سال)`;
  return g.ok ? `${base}؛ هدیه ${toman(g.amount)} کمتر از آن است، پس با هر خرید اول سود می‌ماند.`
    : `${base}؛ هدیه ${toman(g.amount)} از آن بیشتر است و خرید اول را زیان‌ده می‌کند.`;
}

/** «هدیه و استوری» (migration 0130): customers who bring customers, and what each link brought. */
export default async function GiftsPage({ searchParams }: { searchParams: Promise<{ made?: string; refused?: string; amount?: string }> }) {
  const claims = await getSessionClaims('/gifts');
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const sp = await searchParams;
  const { v, store, partners } = await withTenant(claims, async (db) => ({
    v: await getGifts(db, 90), partners: await getPartners(db),
    store: (await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name ?? '',
  }));
  const base = (process.env.APP_BASE_URL ?? '').replace(/\/$/, '');
  const f = v.friends;
  const storyClaims = v.links.reduce((a, l) => a + l.claims, 0), storyBuyers = v.links.reduce((a, l) => a + l.buyers, 0);
  const allClaims = f.claims + storyClaims, allBuyers = f.buyers + storyBuyers;
  const netAll = f.net_profit + v.links.reduce((a, l) => a + l.net_profit, 0);
  const receiptReady = v.receiptEnabled && v.messagingEnabled && v.program.enabled && v.friendGate.ok;

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>هدیه و استوری</h1>
          {owner && <Link href="/acquisition/hub">معرفی خودکار و شبکه همکاری</Link>}
          <div className="muted">مشتری، مشتری می‌آورد: فاکتور دیجیتال با هدیه برای دوست، و پیوند هدیه برای استوری · {faInt(v.days)} روز اخیر</div>
        </div>
      </header>

      <PlainSummary title="به زبان ساده" tone={allBuyers > 0 ? (netAll > 0 ? 'good' : 'bad') : 'none'}
        headline={allClaims === 0 ? 'هنوز کسی از راه هدیه نیامده است.'
          : `${faInt(allClaims)} نفر از راه هدیه شماره دادند و ${faInt(allBuyers)} نفرشان خرید کردند${allBuyers > 0 ? `؛ سود خالص خریدهایشان ${toman(netAll)} بود.` : '.'}`}
        reasons={[
          `فاکتور دیجیتال: ${receiptReady ? 'روشن است' : 'خاموش است'}${f.receipts_sent ? `؛ ${faInt(f.receipts_sent)} فاکتور فرستاده شد` : ''}.`,
          `پیوندهای استوری: ${faInt(v.links.filter((l) => l.active).length)} پیوند فعال.`,
        ]}
        next={!receiptReady ? 'فاکتور دیجیتال را روشن کنید: هر مشتری راضی یک پیوند هدیه برای دوستانش می‌گیرد.' : v.links.length === 0 ? 'یک پیوند هدیه برای استوری بسازید.' : null}
        link={null} />

      <section className="card" aria-labelledby="receipt-h" style={{ marginBlockStart: 16 }}>
        <div className="card-body" style={{ display: 'grid', gap: 10 }}>
          <div className="section-head"><h2 id="receipt-h">فاکتور دیجیتال + هدیه به دوست</h2><span className="muted">{v.receiptEnabled ? 'روشن' : 'خاموش'}</span></div>
          <p style={{ margin: 0 }}>
            پس از هر خرید، مشتریانی که پیامک را پذیرفته‌اند مانده امتیاز قطعی، مانده کیف پول به تومان و پیوند فاکتور را در یک پیامک می‌گیرند. اگر مشتری دست‌کم {faInt(v.program.min_referrer_orders)} خرید داشته و راضی بوده،
            زیر فاکتور یک دکمه «{toman(v.program.referee_reward)} هدیه برای دوستت» می‌بیند و با واتس‌اپ، تلگرام یا بله برای دوستانش می‌فرستد.
            دوستش با ثبت شماره هدیه می‌گیرد؛ پس از خرید اول دوست (دست‌کم {toman(v.program.min_order_amount)}) و گذشتن مهلت مرجوعی، خود مشتری {toman(v.program.referrer_reward)} پاداش می‌گیرد.
          </p>
          <p className="muted" style={{ margin: 0 }}>{gateWords(v.friendGate)}</p>
          {!v.messagingEnabled && <p className="notice warn-notice">ارسال پیام فروشگاه خاموش است؛ فاکتورها فرستاده نمی‌شوند. <Link href="/settings">تنظیمات</Link></p>}
          {!v.program.enabled && <p className="notice warn-notice">برنامه معرفی دوستان خاموش است؛ فاکتور بدون هدیه فرستاده می‌شود.</p>}
          {owner ? (
            <form action={receiptAction} className="inline-form">
              <label><input type="checkbox" name="on" defaultChecked={v.receiptEnabled} /> بعد از هر خرید، فاکتور دیجیتال بفرست</label>
              <button type="submit" className="btn">ذخیره</button>
            </form>
          ) : <p className="muted" style={{ margin: 0 }}>فقط مالک فروشگاه این را روشن یا خاموش می‌کند.</p>}
          <p style={{ margin: 0 }}>
            <strong>نتیجه:</strong> {linkVerdict(f, toman)}{f.sharers ? ` ${faInt(f.sharers)} مشتری پیوند هدیه دارند.` : ''}
          </p>
        </div>
      </section>

      <section className="card" aria-labelledby="story-h" style={{ marginBlockStart: 16 }}>
        <div className="card-body" style={{ display: 'grid', gap: 10 }}>
          <div className="section-head"><h2 id="story-h">پیوند هدیه برای استوری</h2></div>
          <p style={{ margin: 0 }}>
            برای هر استوری یا پست یک پیوند بسازید. هر کس پیوند را بزند و شماره‌اش را با کد پیامکی تأیید کند، مشتری شما می‌شود و هدیه خرید اول می‌گیرد.
            هر شماره فقط یک بار هدیه می‌گیرد و کسی که قبلاً خرید کرده هدیه نمی‌گیرد. برای هر پیوند جدا می‌بینید چند نفر آمدند، چند نفر خریدند و چه سودی ماند.
          </p>
          {sp.refused && (
            <p className="notice danger-notice" role="alert">
              پیوند ساخته نشد: {sp.refused === 'not_enough_data' ? 'هنوز خرید کافی برای سنجیدن سود هدیه ثبت نشده است.'
                : `هدیه ${toman(Number(sp.amount))} از سود خالص یک خرید اول معمولی بیشتر است. مبلغ کمتری انتخاب کنید.`}
            </p>
          )}
          {owner ? (
            <form action={storyLinkAction} className="form-grid">
              <label>نام پیوند (مثلاً «استوری کالای تازه»)<input name="title" required minLength={2} maxLength={80} /></label>
              <label>مبلغ هدیه (تومان)<input name="amount" inputMode="numeric" defaultValue={String(v.suggested)} required /></label>
              <label>اعتبار هدیه (روز)<input name="days" inputMode="numeric" defaultValue="14" required /></label>
              <label>کجا می‌گذارید؟
                <select name="channel" defaultValue="instagram">
                  {Object.entries(CHANNEL_FA).map(([k, l]) => <option key={k} value={k}>{l}</option>)}
                </select>
              </label>
              <p className="muted" style={{ margin: 0, gridColumn: '1 / -1' }}>{gateWords(v.storyGate)}</p>
              <button type="submit" className="btn btn-primary">ساخت پیوند</button>
            </form>
          ) : <p className="muted" style={{ margin: 0 }}>فقط مالک فروشگاه پیوند هدیه می‌سازد.</p>}
        </div>
      </section>

      <section aria-labelledby="links-h" style={{ marginBlockStart: 16, display: 'grid', gap: 12 }}>
        <h2 id="links-h" style={{ margin: 0 }}>پیوندهای شما</h2>
        {v.links.length === 0 && <p className="muted">هنوز پیوندی نساخته‌اید.</p>}
        {v.links.map((l) => {
          const url = `${base}/g/${l.code}`;
          return (
            <article key={l.id} className={`card${sp.made === l.code ? ' just-made' : ''}`}>
              <div className="card-body" style={{ display: 'grid', gap: 8 }}>
                <div className="section-head">
                  <h3 style={{ margin: 0 }}>{l.title}</h3>
                  <span className="muted">{CHANNEL_FA[l.channel] ?? l.channel} · {toman(l.amount)} · {faInt(l.days)} روز · {faDate(l.created_at)}{l.active ? '' : ' · متوقف'}</span>
                </div>
                <p style={{ margin: 0 }}>{linkVerdict(l, toman)}</p>
                {l.active && (
                  <>
                    <div className="muted">متن آماده استوری (کپی کنید؛ پیوند را در استیکر لینک بگذارید):</div>
                    <p className="story-text">{storyText(store, toman(l.amount), l.days, url)}</p>
                    <ShareButtons url={url} text={storyText(store, toman(l.amount), l.days, '').trim()} />
                  </>
                )}
                {owner && (
                  <form action={linkActiveAction}>
                    <input type="hidden" name="id" value={l.id} />
                    <input type="hidden" name="active" value={String(!l.active)} />
                    <button type="submit" className="btn">{l.active ? 'توقف این پیوند' : 'فعال کردن دوباره'}</button>
                  </form>
                )}
              </div>
            </article>
          );
        })}
      </section>

      <section className="card" aria-labelledby="partners-h" style={{ marginBlockStart: 16 }}>
        <div className="card-body" style={{ display: 'grid', gap: 10 }}>
          <div className="section-head"><h2 id="partners-h">همکار فروش</h2><span className="muted">فقط برای نتیجه پول می‌دهید</span></div>
          <p style={{ margin: 0 }}>
            به یک پیج، بلاگر یا مغازه همسایه پیوند اختصاصی بدهید. هر کس با پیوند او بیاید هدیه خرید اول می‌گیرد، و همکار درصدی از <strong>سود خالص</strong> خریدهای
            همان مشتریان (نه از فروش) را می‌گیرد؛ پس هیچ‌وقت بیشتر از سودی که آن خرید گذاشته هزینه نمی‌کنید.
          </p>
          {owner ? (
            <form action={partnerAction} className="form-grid">
              <label>نام همکار (مثلاً «پیج مد سارا»)<input name="name" required minLength={2} maxLength={80} /></label>
              <label>شماره همکار (اختیاری)<input name="phone" inputMode="tel" dir="ltr" /></label>
              <label>سهم همکار از سود خالص (٪)<input name="pct" inputMode="numeric" defaultValue="10" required /></label>
              <label>هدیه مشتری (تومان)<input name="amount" inputMode="numeric" defaultValue={String(v.suggested)} required /></label>
              <label>اعتبار هدیه (روز)<input name="days" inputMode="numeric" defaultValue="14" required /></label>
              <label>تا چند روز پس از آمدن مشتری سهم حساب شود<input name="cdays" inputMode="numeric" defaultValue="90" required /></label>
              <button type="submit" className="btn btn-primary">ساخت پیوند همکار</button>
            </form>
          ) : <p className="muted" style={{ margin: 0 }}>فقط مالک فروشگاه همکار تعریف می‌کند.</p>}
          {partners.map((p) => {
            const url = `${base}/g/${p.code}`;
            const owed = Math.max(p.commission - p.paid, 0);
            return (
              <article key={p.id} className={`card${sp.made === p.code ? ' just-made' : ''}`}>
                <div className="card-body" style={{ display: 'grid', gap: 8 }}>
                  <div className="section-head"><h3 style={{ margin: 0 }}>{p.name}</h3>
                    <span className="muted">{faInt(p.pct)}٪ سود · {faInt(p.commission_days)} روز · هدیه {toman(p.amount)}{p.active ? '' : ' · متوقف'}</span></div>
                  <p style={{ margin: 0 }}>
                    {p.people === 0 ? 'هنوز کسی با این پیوند نیامده است.'
                      : `${faInt(p.people)} نفر آمدند و ${faInt(p.buyers)} نفرشان خرید کردند؛ سود خالص خریدهایشان ${toman(p.net_profit)}. سهم همکار ${toman(p.commission)}، پرداخت‌شده ${toman(p.paid)}، مانده ${toman(owed)}.`}
                  </p>
                  {p.active && <>
                    <div className="muted">متن و پیوند برای همکار (برایش بفرستید):</div>
                    <p className="story-text">{partnerText(store, toman(p.amount), p.days, url)}</p>
                    <ShareButtons url={url} text={partnerText(store, toman(p.amount), p.days, '').trim()} />
                  </>}
                  {owner && owed > 0 && (
                    <form action={payoutAction} className="inline-form">
                      <input type="hidden" name="id" value={p.id} />
                      <input type="hidden" name="key" value={randomUUID()} />
                      <label>پرداخت به همکار (تومان)<input name="amount" inputMode="numeric" defaultValue={String(owed)} style={{ inlineSize: 120 }} /></label>
                      <input name="note" placeholder="توضیح (اختیاری)" maxLength={200} />
                      <button type="submit" className="btn">ثبت پرداخت</button>
                    </form>
                  )}
                  {owner && (
                    <form action={linkActiveAction}>
                      <input type="hidden" name="id" value={p.id} />
                      <input type="hidden" name="active" value={String(!p.active)} />
                      <button type="submit" className="btn">{p.active ? 'توقف این پیوند' : 'فعال کردن دوباره'}</button>
                    </form>
                  )}
                </div>
              </article>
            );
          })}
        </div>
      </section>
    </main>
  );
}
