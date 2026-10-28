import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { toman } from '@/lib/explain.mjs';
import { faDate, faDec, faInt, faPct, faToman } from '@/lib/format';
import { getQuote, getWholesale, suggestedTiers, type Quote } from '@/modules/wholesale';
import { PrintButton } from '../accounting/invoices/[id]/print-button';
import { wholesaleSettingsAction } from '../actions';

export const dynamic = 'force-dynamic';

const UUID = /^[0-9a-f-]{36}$/i;
const ROWS = 6;
const arr = (v: string | string[] | undefined) => (v == null ? [] : Array.isArray(v) ? v : [v]);
const latin = (v: string) => v.replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d))).replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)));

/**
 * «قیمت عمده» (0149): fixed volume tiers for wholesale buyers instead of haggling, none under the store's floor margin;
 * the price list per tier and a printable pro-forma priced by the order's total units. The owner sets the tiers; staff
 * see the list and make pro-formas. Nothing is recorded: the sale is entered as usual.
 */
export default async function WholesalePage({ searchParams }: { searchParams: Promise<{ p?: string | string[]; n?: string | string[]; err?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const sp = await searchParams;
  const ids = arr(sp.p), qtys = arr(sp.n);
  const lines = ids.map((id, k) => ({ product_id: id, qty: Number(latin(String(qtys[k] ?? '').trim())) }))
    .filter((l) => UUID.test(l.product_id) && Number.isInteger(l.qty) && l.qty >= 1 && l.qty <= 100000).slice(0, 50);
  const asOf = analyticsAsOf();
  const { w, quote } = await withTenant(claims, async (db) => {
    const w = await getWholesale(db, asOf);
    const quote: Quote | null = w.settings && lines.length ? await getQuote(db, lines) : null;
    return { w, quote };
  });
  const { settings, list, evidence: ev } = w;
  const tiers = settings?.tiers ?? suggestedTiers(ev.median_units);
  const products = [...new Map(list.map((r) => [r.product_id, r])).values()];
  const byProduct = products.map((p) => ({ p, rows: list.filter((r) => r.product_id === p.product_id) }));

  return (
    <main className="shell">
      <header className="topbar no-print">
        <div>
          <h1>قیمت عمده</h1>
          <div className="muted">قیمت ثابت برای خرید بیشتر به‌جای چانه‌زدن سر صندوق؛ هیچ پله‌ای زیر حداقل سود شما نمی‌رود.</div>
        </div>
        {quote && <div className="topbar-actions"><PrintButton /></div>}
      </header>

      <section aria-labelledby="ev-h" className="no-print" style={{ display: 'grid', gap: 8 }}>
        <div className="section-head"><h2 id="ev-h" style={{ margin: 0 }}>خریدارهای عمده شما</h2></div>
        {ev.orders === 0 ? (
          <p className="muted" style={{ margin: 0 }}>در ۱۸۰ روز گذشته خریدی از مشتری‌هایی که «عمده‌خر» تشخیص داده شده‌اند ثبت نشده است ({faInt(ev.wholesalers)} عمده‌خر شناخته‌شده). پله‌ها برای وقتی است که همکار یا مغازه‌دار از شما زیاد می‌خرد.</p>
        ) : (
          <p style={{ margin: 0 }}>
            {faInt(ev.buyers)} عمده‌خر در ۱۸۰ روز {faInt(ev.orders)} خرید کرده‌اند، هر خرید معمولاً {faDec(ev.median_units ?? 0)} عدد؛ فروش {toman(ev.revenue)} و سود خالص {toman(ev.net_profit)}.
            {' '}تخفیف دستی که به آن‌ها داده شده: {toman(ev.hand_discount)}{ev.hand_discount_share != null && <> ({faPct(ev.hand_discount_share)} از فروش)</>}.
            {' '}<span className="muted">پله ثابت جای این تخفیف‌های دستی را می‌گیرد و هر کدام با حداقل سود سنجیده می‌شود.</span>
          </p>
        )}
      </section>

      {owner && (
        <section aria-labelledby="set-h" className="no-print" style={{ display: 'grid', gap: 8, marginBlockStart: 16 }}>
          <div className="section-head"><h2 id="set-h" style={{ margin: 0 }}>پله‌ها</h2></div>
          {sp.err === 'tier' && <p className="notice" role="alert" style={{ margin: 0 }}>پله‌ها درست نیست: هر پله از ۲ عدد به بالا، تخفیف بین ۰٫۵ تا ۵۰ درصد، و هر پله تعداد و تخفیف بیشتری از پله قبل. حداقل سود بین ۰ تا ۳۰۰ درصد.</p>}
          {!settings && <p className="muted" style={{ margin: 0 }}>هنوز پله‌ای تعیین نکرده‌اید؛ این‌ها پیشنهاد اولیه است (پله اول نزدیک تعدادی که عمده‌خرها معمولاً می‌خرند). تا ذخیره نکنید قیمتی ساخته نمی‌شود.</p>}
          <form action={wholesaleSettingsAction} className="card"><div className="card-body" style={{ display: 'grid', gap: 10, maxInlineSize: 520 }}>
            <label>حداقل سود روی قیمت خرید (درصد)
              <input name="margin" inputMode="decimal" required defaultValue={String(settings?.min_margin_pct ?? 15)} style={{ inlineSize: 120 }} />
              <span className="muted"> قیمت هیچ پله‌ای کمتر از قیمت خرید (بیشترِ بهای میانگین و قیمت خرید امروز) به‌علاوه این درصد نمی‌شود.</span>
            </label>
            {Array.from({ length: 5 }, (_, k) => (
              <div key={k} className="inline-form">
                <label>از <input name={`u${k}`} inputMode="numeric" defaultValue={tiers[k] ? String(tiers[k].min_units) : ''} style={{ inlineSize: 80 }} aria-label={`پله ${k + 1}: از چند عدد`} /> عدد</label>
                <label>تخفیف <input name={`d${k}`} inputMode="decimal" defaultValue={tiers[k] ? String(tiers[k].discount_pct) : ''} style={{ inlineSize: 70 }} aria-label={`پله ${k + 1}: درصد تخفیف`} /> درصد</label>
              </div>
            ))}
            <button type="submit" className="btn btn-primary">ذخیره پله‌ها</button>
          </div></form>
        </section>
      )}

      {settings && quote && (
        <article className="card" style={{ marginBlockStart: 16 }} aria-labelledby="pf-h"><div className="card-body" style={{ display: 'grid', gap: 10 }}>
          <header>
            {w.store && <div><strong>{w.store}</strong></div>}
            <h2 id="pf-h" style={{ margin: 0 }}>پیش‌فاکتور عمده</h2>
            <div className="muted">{faDate(asOf)} · خریدار: ........................ · {faInt(quote.units)} عدد
              {quote.tier ? ` · پله ${faInt(quote.tier)} (از ${faInt(quote.min_units ?? 0)} عدد، ${faDec(quote.discount_pct ?? 0)}٪)` : ' · کمتر از پله اول: قیمت تکی'}</div>
          </header>
          <div className="table-wrap"><table className="table-stack">
            <thead><tr><th scope="col">کالا</th><th scope="col">تعداد</th><th scope="col">قیمت تکی</th><th scope="col">قیمت عمده</th><th scope="col">مبلغ</th></tr></thead>
            <tbody>{quote.lines.map((l) => (
              <tr key={l.product_id}>
                <td>{l.name} <bdi dir="ltr" className="muted">{l.sku}</bdi></td>
                <td>{faInt(l.qty)}</td><td>{faToman(l.retail)}</td>
                <td>{faToman(l.price)}{l.floored && <span className="muted no-print"> (حداقل سود)</span>}</td>
                <td>{faToman(l.amount)}</td>
              </tr>
            ))}</tbody>
          </table></div>
          <div><strong>جمع: {faToman(quote.total)}</strong>{quote.retail_total > quote.total && <span className="muted"> · به قیمت تکی {faToman(quote.retail_total)}</span>}</div>
          {quote.next && <div>با {faInt(quote.next.more_units)} عدد بیشتر، پله بعد ({faDec(quote.next.discount_pct)}٪) اعمال می‌شود.</div>}
          {quote.missing > 0 && <div className="notice no-print">{faInt(quote.missing)} قلم پیدا نشد یا فعال نیست و حساب نشد.</div>}
          <div className="muted no-print">سود خالص این پیش‌فاکتور با قیمت خرید امروز: {toman(quote.profit)}. این پیش‌فاکتور ثبت نمی‌شود؛ اگر خرید شد، فروش را مثل همیشه ثبت کنید.</div>
          <div className="muted">این قیمت‌ها پله‌های ثابت فروشگاه برای خرید عمده است.</div>
        </div></article>
      )}

      {settings && (
        <section aria-labelledby="q-h" className="no-print" style={{ display: 'grid', gap: 8, marginBlockStart: 16 }}>
          <div className="section-head"><h2 id="q-h" style={{ margin: 0 }}>پیش‌فاکتور بساز</h2></div>
          <form method="get" action="/wholesale#pf-h" className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            {Array.from({ length: ROWS }, (_, k) => (
              <div key={k} className="inline-form">
                <select name="p" defaultValue={lines[k]?.product_id ?? ''} aria-label={`کالای ردیف ${k + 1}`}>
                  <option value="">— کالا —</option>
                  {products.map((p) => <option key={p.product_id} value={p.product_id}>{p.name} ({faToman(p.sale_price)})</option>)}
                </select>
                <input name="n" inputMode="numeric" defaultValue={lines[k] ? String(lines[k].qty) : ''} placeholder="تعداد" style={{ inlineSize: 80 }} aria-label={`تعداد ردیف ${k + 1}`} />
              </div>
            ))}
            <button type="submit" className="btn btn-primary">حساب کن</button>
          </div></form>
        </section>
      )}

      {settings && (
        <section aria-labelledby="list-h" className="no-print" style={{ display: 'grid', gap: 8, marginBlockStart: 16 }}>
          <div className="section-head"><h2 id="list-h" style={{ margin: 0 }}>فهرست قیمت عمده</h2></div>
          <p className="muted" style={{ margin: 0 }}>
            حداقل سود {faDec(settings.min_margin_pct)}٪ روی قیمت خرید. «حداقل سود» یعنی تخفیف آن پله کامل اعمال نشده تا قیمت زیر حداقل سود نرود.
            کالاهایی که قیمت فروششان بالاتر از قیمت خرید نیست در فهرست نیستند (<Link href="/pricing#lag-h">قیمت و تخفیف</Link>).
          </p>
          {byProduct.length === 0 ? <p className="muted">کالای فعالی نیست.</p> : (
            <div className="table-wrap"><table className="table-stack">
              <thead><tr><th scope="col">کالا</th><th scope="col">قیمت تکی</th>
                {settings.tiers.map((t, k) => <th key={k} scope="col">از {faInt(t.min_units)} عدد ({faDec(t.discount_pct)}٪)</th>)}</tr></thead>
              <tbody>{byProduct.slice(0, 200).map(({ p, rows }) => (
                <tr key={p.product_id}>
                  <td>{p.name} <bdi dir="ltr" className="muted">{p.sku}</bdi></td>
                  <td>{faToman(p.sale_price)}</td>
                  {rows.map((r) => (
                    <td key={r.tier}>{faToman(r.price)}<div className="muted">سود {faToman(r.unit_profit)}{r.floored ? ' · حداقل سود' : ''}</div></td>
                  ))}
                </tr>
              ))}</tbody>
            </table></div>
          )}
        </section>
      )}
    </main>
  );
}
