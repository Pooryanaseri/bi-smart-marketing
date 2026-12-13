import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims, seesOwnerViews } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { toman } from '@/lib/explain.mjs';
import { faDate, faInt } from '@/lib/format';
import { pct } from '@/lib/goal.mjs';
import { getLeaks, getPurchaseSavings, LEAK_FA } from '@/modules/leaks';

export const dynamic = 'force-dynamic';

/** «نشتی سود» (0147), owner only: what leaked in 30 days, how each number is computed, examples, where to fix it. */
export default async function LeaksPage() {
  const claims = await getSessionClaims('/leaks');
  if (!claims) redirect('/');
  if (!seesOwnerViews(claims)) redirect('/');   // 0183: the supporter reads it too
  const asOf = analyticsAsOf();
  const { r, buy } = await withTenant(claims, async (db) => ({ r: await getLeaks(db, asOf), buy: await getPurchaseSavings(db, asOf) }));
  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>نشتی سود</h1>
          <div className="muted">پولی که بی‌صدا از دست می‌رود · {faDate(r.from)} تا {faDate(r.as_of)} · هیچ چیز خودکار عوض نمی‌شود</div>
        </div>
      </header>
      <p className="notice" style={{ marginBlockEnd: 12 }}>
        {r.total > 0 ? <>در ۳۰ روز اخیر حدود <strong>{toman(r.total)}</strong> سود از این راه‌ها از دست رفته است.</> : 'در ۳۰ روز اخیر نشتی سودی پیدا نشد.'}
      </p>
      <div style={{ display: 'grid', gap: 12 }}>
        {r.leaks.map((l) => (
          <article key={l.key} className="card"><div className="card-body goal-lever">
            <strong>{LEAK_FA[l.key].title}</strong>
            <span>{(l as { owner_only?: boolean }).owner_only ? <span className="muted">از حسابداری است و فقط مالک می‌بیند</span> : l.amount > 0 ? <>حدود <strong>{toman(l.amount)}</strong>{l.key === 'credit' && l.cash ? <> هزینه انتظار؛ {toman(l.cash)} نقد پیش مشتری‌ها مانده</> : ''}</> : 'چیزی پیدا نشد'}</span>
            {l.examples.length > 0 && (
              <ul className="muted" style={{ margin: 0, paddingInlineStart: 18 }}>
                {l.examples.map((e, k) => <li key={k}>{example(l.key, e)}</li>)}
              </ul>
            )}
            {l.amount > 0 && <Link href={l.link}>{LEAK_FA[l.key].fix}</Link>}
          </div></article>
        ))}
      </div>
      {/* 0196: the cost side the goal counts — the same product bought dearer than another supplier sold it */}
      <section className="card" aria-labelledby="costs-h" style={{ marginBlockStart: 12 }}><div className="card-body goal-lever">
        <strong id="costs-h">خرید ارزان‌تر</strong>
        <span>{buy.products > 0 ? <>{faInt(buy.products)} کالا آخرین بار گران‌تر از قیمتی خریده شده که تأمین‌کننده دیگری در ۱۸۰ روز اخیر داده بود: با همین مقدار فروش حدود <strong>{toman(buy.monthly)}</strong> در ماه.</> : 'در ۱۸۰ روز اخیر کالایی پیدا نشد که تأمین‌کننده دیگری ارزان‌تر داده باشد.'}</span>
        {buy.items.length > 0 && (
          <ul className="muted" style={{ margin: 0, paddingInlineStart: 18 }}>
            {buy.items.slice(0, 10).map((x, k) => (
              <li key={k}>{x.product}: {x.best_supplier != null
                ? <>آخرین خرید از {x.last_supplier} {toman(x.last_cost ?? 0)}؛ {x.best_supplier} در {faDate(x.best_date ?? '')} {toman(x.best_cost ?? 0)} داده بود · ماهی {faInt(Math.round(x.units_month))} فروش → {toman(x.monthly)}</>
                : <>ماهی {toman(x.monthly)}</>}</li>
            ))}
          </ul>
        )}
        {buy.owner_only_details && buy.products > 0 && <span className="muted">نام تأمین‌کننده‌ها و قیمت‌ها از حسابداری است و فقط مالک می‌بیند.</span>}
        <span className="muted">از خریدهای ثبت‌شده در حسابداری. در «هدف سود» نیمی از آن فرض شده؛ این کالاها در «قیمت‌هایی که بالا نرفته‌اند» و ابزار قیمت دوباره شمرده نمی‌شوند.</span>
      </div></section>
      <p className="muted" style={{ marginBlockStart: 12 }}>فقط از فاکتورهای معتبر. قیمت خرید تازه همان «قیمت خرید امروز» است که در صفحه قیمت وارد می‌کنید.</p>
    </main>
  );
}

function example(key: string, e: Record<string, unknown>): string {
  const n = (v: unknown) => Number(v ?? 0);
  switch (key) {
    case 'stale_prices': return `${e.product}: فروش ${toman(n(e.price))}، خرید تازه ${toman(n(e.new_cost))}، ${faInt(n(e.units))} فروش → ${toman(n(e.amount))}${e.below_cost ? ' (زیر قیمت خرید!)' : ''}${e.price_to_keep_margin ? ` · قیمت برای حفظ حاشیه: ${toman(n(e.price_to_keep_margin))}` : ''}`;
    case 'loss_lines': return `${e.product}: ${faInt(n(e.units))} عدد با زیان ${toman(n(e.amount))}`;
    case 'manual_discounts': return `${e.member}: ${toman(n(e.discount))} تخفیف (${pct(n(e.share) * 100)} فروشش)، بیش از معمول: ${toman(n(e.excess))}`;
    case 'credit': return `${e.customer}: ${toman(n(e.receivable))} از ${faInt(n(e.days))} روز پیش`;
    default: return '';
  }
}
