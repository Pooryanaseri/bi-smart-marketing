import {CounterWork} from '../support/shop-road';
import {followUpTeam} from '@/modules/inquiries';
import Missed from '../sell/missed';
import { Suspense } from 'react';
import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims, type TenantClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { getTodayNeed } from '@/modules/goals';
import { getScoreboard } from '@/modules/team';
import { faInt } from '@/lib/format';
import { getCounterFacts, listSellProducts, listTillAddons, tillAddonResults } from '@/modules/quick-sale';
import { counterPitch, phoneShareLine } from '@/lib/counter-pitch.mjs';
import { toman } from '@/lib/explain.mjs';
import { quickProductAction } from '../actions';
import { QuickSaleForm } from './form';
import { baleEnabled, baleInviteLink } from '@/lib/bale.mjs';
import { myBaleSaleLink } from '@/modules/bale-sales';

export const dynamic = 'force-dynamic';

/** A sale from the phone (0117), for stores that sell in the shop or on Instagram without shop software. */
export default async function SellPage({ searchParams }: { searchParams: Promise<{ ok?: string; t?: string; new?: string; product?: string; consent?: string; inv?: string; vip?: string }> }) {
  const claims = await getSessionClaims('/sell');
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const q=await searchParams;
 const industry=await withTenant(claims,async db=>(await db.query("select coalesce(b.industry_key,s.industry,'other') k from public.sellers s left join public.business_profiles b on b.seller_id=s.id where s.id=app.current_seller_id()")).rows[0]?.k??'other');
  const asOf = analyticsAsOf();
  const { products, addons, facts, team } = await withTenant(claims, async (db) => ({
    team:await followUpTeam(db), facts: await getCounterFacts(db), products: await listSellProducts(db), addons: await listTillAddons(db),
  }));
  const ok = q.ok && /^[A-Z]-\d{6}$/.test(q.ok) ? q.ok : null;
  const pitch = counterPitch(facts);
  const share = phoneShareLine(facts.with_phone, facts.total);
  return (
    <main className="shell sell">
      <header className="topbar">
        <div><h1>ثبت فروش</h1><div className="muted">هر فروش، حضوری یا اینستاگرامی، در چند ثانیه؛ همان فاکتور حسابداری و موجودی</div></div>
        {claims.seller_role!=='staff' && <div className="topbar-actions"><Link href="/accounting?tab=sale" className="btn">فاکتور کامل</Link></div>}
      </header>

      {ok && (
        <p className="notice" role="status">
          فروش {ok} ثبت شد{q.t && /^\d+$/.test(q.t) ? `: ${faInt(Number(q.t))} تومان` : ''}.{q.new === '1' ? ' مشتری تازه هم ثبت شد.' : ''}
          {q.vip && /^\d+$/.test(q.vip) ? ` تخفیف مشتریان ویژه (تأییدشده مالک): ${faInt(Number(q.vip))} تومان خودکار کم شد.` : ''}
          {claims.seller_role!=='staff' && q.inv && /^[0-9a-f-]{36}$/.test(q.inv) && <> <Link href={`/accounting/invoices/${q.inv}`}>چاپ فاکتور</Link></>}
        </p>
      )}
      {ok && q.consent && /^[0-9a-f-]{36}$/.test(q.consent) && (
        <p className="notice" role="status">
          این مشتری قبلاً رضایت پیامکی نداده بود (یا لغو کرده بود). رضایت تازه را فقط مالک، با ذکر مدرک، در <Link href={`/customers/${q.consent}`}>صفحه مشتری</Link> ثبت می‌کند.
        </p>
      )}

      {claims.seller_role!=='support' && <><CounterWork claims={claims}/><Missed team={team} products={products} industry={industry}/><div id="purchase"/></>}
      {products.length === 0 ? (
        <p className="notice">هنوز کالایی تعریف نشده است. {owner ? <><a href="#first-product">افزودن اولین کالا</a> یا <Link href="/import">ورود فایل کالاها</Link></> : 'از مالک بخواهید کالاها را اضافه کند.'}</p>
      ) : (
        <QuickSaleForm key={ok ?? 'new'} products={products} addons={addons} preselect={q.product} defaultChannel="" pitch={pitch.say} />
      )}

      <details className="card sell-number">
        <summary className="card-body"><strong>شماره مشتری</strong>{share && <span className="muted"> · {share}</span>}</summary>
        <div className="card-body" style={{ paddingBlockStart: 0, display: 'grid', gap: 8 }}>
          <p>از {faInt(facts.total)} فاکتور در ۳۰ روز گذشته، {faInt(facts.linked)} مورد پرونده مشتری، {faInt(facts.with_phone)} مورد شماره معتبر و {faInt(facts.consented)} مورد شماره همراه با رضایت پیامک دارند. شمارش بر اساس فاکتور است.</p>
          {pitch.say
            ? <>
              <p style={{ margin: 0 }}>مشتری وقتی شماره می‌دهد که برای خودش فایده داشته باشد. آنچه این فروشگاه واقعاً می‌دهد:</p>
              <ul style={{ margin: 0 }}>{pitch.benefits.map((b) => <li key={b}>{b}</li>)}</ul>
              <p style={{ margin: 0 }}><Link href="/sell/counter" className="btn">برگه پیشخوان برای چاپ</Link></p>
            </>
            : <p style={{ margin: 0 }}>{owner
              ? <>هنوز چیزی برای مشتری در برابر شماره‌اش روشن نیست. با روشن کردن <Link href="/settings">رسید دیجیتال</Link> یا باشگاه مشتریان، مشتری دلیل دارد شماره بدهد.</>
              : 'هنوز چیزی برای مشتری در برابر شماره‌اش روشن نیست؛ از مالک بخواهید رسید دیجیتال یا باشگاه را روشن کند.'}</p>}
        </div>
      </details>

      <p className="muted" style={{ marginBlock: 4 }}><Link href="/sell/printer">رسیدهای چاپگر</Link> · رسیدهایی که نرم‌افزار فروش شما چاپ کرده، با یک لمس فاکتور می‌شوند.</p>

      {claims.seller_role!=='staff' && <Suspense fallback={null}><SaleReview claims={claims} asOf={asOf}/></Suspense>}

      {owner && (
        <details id="first-product" className="card sell-new" open={products.length === 0 || undefined}>
          <summary className="card-body"><strong>کالای تازه</strong></summary>
          <form action={quickProductAction} className="card-body sell-form" style={{ paddingBlockStart: 0 }}>
            <input type="hidden" name="key" value={randomUUID()} />
            <label>نام کالا<input name="name" required minLength={2} maxLength={120} /></label>
            <label>قیمت فروش (تومان)<input name="sale_price" inputMode="numeric" required dir="ltr" /></label>
            <label>قیمت خرید یا تمام‌شده (تومان)<input name="cost_price" inputMode="numeric" required dir="ltr" /></label>
            <label>موجودی الان (اختیاری)<input name="stock" inputMode="numeric" dir="ltr" /></label>
            <p className="muted" style={{ margin: 0 }}>قیمت خرید برای حساب سود واقعی لازم است؛ بدون آن هیچ پیشنهاد تخفیفی ساخته نمی‌شود.</p>
            <button type="submit" className="btn btn-primary">افزودن کالا</button>
          </form>
        </details>
      )}
    </main>
  );
}


async function SaleReview({claims, asOf}: {claims: TenantClaims; asOf: string}) {
  const {need, mine, results} = await withTenant(claims, async db => ({
    need: await getTodayNeed(db, asOf),
    mine: (await getScoreboard(db, asOf, asOf)).find(row => row.is_me) ?? null,
    results: await tillAddonResults(db),
  }));
  // 0163: the member's own link to the store's bot, to record sales by message (only when Bale is on)
  const bale = baleEnabled() ? await myBaleSaleLink(claims).catch(() => null) : null;
  const baleLink = bale && !bale.linked ? baleInviteLink(bale.code) : null;

  return <>
      {(need || mine) && (
        <p className="notice my-share" role="status">
          {mine && mine.invoices > 0 ? <>امروز شما <strong>{toman(mine.net_profit)}</strong> سود در {faInt(mine.invoices)} فاکتور ثبت کرده‌اید</> : 'امروز هنوز فروشی ثبت نکرده‌اید'}
          {need && need.need > 0 ? <>؛ سود لازم امروز فروشگاه برای هدف ماه: {toman(need.need)}{mine && mine.invoices > 0 ? ` (سهم شما ${faInt(Math.min(999, Math.round((mine.net_profit / need.need) * 100)))}٪)` : ''}.</>
            : need ? '؛ هدف این ماه فروشگاه رسیده است 👏' : '.'}
        </p>
      )}

      {bale && (
        <details className="card sell-bale" id="bale">
          <summary className="card-body"><strong>ثبت فروش از بله</strong> <span className="muted">{bale.linked ? '· وصل است' : '· بدون باز کردن اپ'}</span></summary>
          <div className="card-body" style={{ paddingBlockStart: 0, display: 'grid', gap: 8 }}>
            {bale.linked
              ? <p style={{ margin: 0 }}>✅ بله شما وصل است. فروش را در گفت‌وگو با ربات در یک جمله بنویسید، مثلاً «۲ شال نخی نقد»؛ پیش‌نویس می‌آید و با «ثبت» فاکتور ساخته می‌شود. «امروز» فروش امروز را می‌گوید؛ «لغو» اتصال را قطع می‌کند.</p>
              : <>
                <p style={{ margin: 0 }}>فروش را در بله، در یک جمله، بنویسید؛ پیش‌نویس می‌آید و با «ثبت» همین فاکتور ساخته می‌شود، به نام خود شما. شب‌هایی که فروشی ثبت نشده، یک یادآوری هم می‌آید.</p>
                {baleLink && <p style={{ margin: 0 }}><a className="btn btn-primary" href={baleLink} target="_blank" rel="noopener noreferrer">وصل کردن بله من</a> <span className="muted">پیوند را باز کنید و «شروع» را بزنید.</span></p>}
              </>}
          </div>
        </details>
      )}

      {results.shown > 0 && (
        <p className="muted" style={{ marginBlock: 12 }}>
          سؤال طلایی صندوق، ۳۰ روز اخیر: {faInt(results.shown)} بار پیشنهاد شد و {faInt(results.accepted)} بار مشتری برداشت
          {results.accepted > 0 ? `؛ سود خالص این اقلام ${toman(results.net_profit)}` : ''}.
        </p>
      )}

  </>;
}
