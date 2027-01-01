import {RealGrowth} from '../real-growth';
import { mayPrepare } from '@/modules/team';
import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims, seesOwnerViews } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faDec, faInt } from '@/lib/format';
import { listCategories, listProducts, newArrivalsPreview, vipOfferResults, type ProductRow, type VipOfferRow } from '@/modules/products';
import { REASON_LABEL } from '@/modules/action-engine';
import { getBusinessProfile } from '@/modules/settings';
import { suggestedCategories } from '@/lib/industry-kits.mjs';
import { newArrivalsAction, productSaveAction, vipOfferAction } from '../actions';

export const dynamic = 'force-dynamic';

/** The fields of a product form; the same for adding and editing. */
function Fields({ p, categories, adding }: { p?: ProductRow; categories: string; adding: boolean }) {
  return (
    <>
      <label>نام کالا<input name="name" defaultValue={p?.name ?? ''} required minLength={2} maxLength={120} /></label>
      <label>کد کالا (اختیاری؛ خالی = خودکار)<input name="sku" defaultValue={p?.sku ?? ''} maxLength={40} dir="ltr" /></label>
      <label>دسته (اختیاری)<input name="category" defaultValue={p?.category ?? ''} list={categories} maxLength={80} /></label>
      <label>قیمت فروش (تومان)<input name="sale_price" defaultValue={p?.sale_price ?? ''} inputMode="numeric" required dir="ltr" /></label>
      <label>قیمت خرید یا تمام‌شده (تومان){!adding && p && p.on_hand > 0 && <span className="muted"> — موجودی دارد؛ تغییرش از «خرید» در حسابداری</span>}
        <input name="cost_price" defaultValue={p?.cost_price ?? ''} inputMode="numeric" required={adding} readOnly={!adding && !!p && p.on_hand > 0} dir="ltr" />
      </label>
      {adding && <label>موجودی الان (اختیاری)<input name="stock" inputMode="numeric" dir="ltr" /></label>}
      <label>نقطه سفارش (اختیاری: با این موجودی هشدار خرید بده)<input name="reorder_point" defaultValue={p?.reorder_point ?? ''} inputMode="numeric" dir="ltr" /></label>
      <label>موجودی هدف (اختیاری)<input name="target_stock" defaultValue={p?.target_stock ?? ''} inputMode="numeric" dir="ltr" /></label>
      {!adding && <label className="sell-check"><input type="checkbox" name="is_active" defaultChecked={p?.is_active ?? true} /> <span>فعال (در فروش و تحلیل‌ها)</span></label>}
    </>
  );
}

const OFFER_STATUS: Record<string, string> = {
  pending_approval: 'منتظر تأیید شما', approved: 'فعال', running: 'فعال', completed: 'پایان‌یافته', measured: 'سنجیده‌شده', cancelled: 'ارائه نشد', rejected: 'رد شد',
};
const toman = (n: number | null | undefined) => (n == null ? '—' : `${faInt(Math.round(n))} تومان`);

/** An offer's result in one sentence: did customers who got it bring more net profit than the control group? */
function offerVerdict(o: VipOfferRow): string {
  if (!o.starts_at) return o.status === 'pending_approval' ? 'منتظر تأیید شما' : 'اجرا نشد';
  if (o.ends_at && new Date(o.ends_at) > new Date()) return `در جریان؛ نتیجه پس از ${faDate(o.ends_at)}`;
  if (o.control < 10 || o.np_per_offered == null || o.np_per_control == null) return 'گروه مقایسه کوچک است؛ نتیجه قطعی نیست';
  const d = o.np_per_offered - o.np_per_control;
  return d > 0 ? `سود آورد: هر مشتری مشمول ${toman(d)} سود بیشتر از گروه مقایسه داد` : `سود نیاورد: هر مشتری مشمول ${toman(-d)} سود کمتر از گروه مقایسه داد؛ تکرارش نکنید`;
}

/** The estimate behind a VIP offer: both sides, the total, and the % at which it pays for itself (GR-06, GR-09). */
function Quote({ q }: { q: NonNullable<VipOfferRow['quote']> }) {
  return (
    <ul className="muted" style={{ margin: 0, paddingInlineStart: 18 }}>
      <li>{faInt(q.messaged_customers)} مشتری ویژه پیامک می‌گیرند: اثر پیش‌بینی‌شده روی سود {toman(q.delta_messaged)} (با هزینه پیامک {toman(q.message_cost)}؛ اثر فرضی پیام {faInt(q.uplift.used_uplift_pp)} واحد درصد{q.uplift.source.startsWith('measured') ? '، سنجیده‌شده' : '، هنوز سنجیده نشده'}).</li>
      <li>{faInt(q.unmessaged_customers)} مشتری ویژه بدون رضایت پیامک، فقط سر صندوق تخفیف می‌گیرند: از آن‌جا که پیامی نمی‌گیرند، خریدشان بیشتر نمی‌شود و تخفیف فقط هزینه است: {toman(q.delta_unmessaged)}.</li>
      <li><strong>جمع: {toman(q.expected_delta_net_profit)}</strong>{q.break_even_pct != null ? ` · با این داده‌ها تخفیف تا حدود ${faDec(q.break_even_pct)}٪ سودآور است.` : ' · با این داده‌ها هیچ درصدی سودآور نیست.'}</li>
    </ul>
  );
}

/** A discount for every VIP customer (0125): the owner sets the size and approves; profit-gated on the whole offer. */
function VipOffer({ sp, offers, store, products }: { sp: { vip?: string; c?: string; why?: string; dup?: string }; offers: VipOfferRow[]; store: string; products: ProductRow[] }) {
  const just = offers.find((o) => o.campaign_id === sp.c);
  return (
    <details id="vip-offer" className="card" style={{ marginBlockEnd: 16 }} open={sp.vip ? true : undefined}>
      <summary className="card-body"><strong>تخفیف ویژه برای همه مشتریان ویژه</strong>
        <span className="muted"> · درصد و مدت را شما تعیین و تأیید می‌کنید</span></summary>
      <div className="card-body" style={{ paddingBlockStart: 0, display: 'grid', gap: 12 }}>
        {sp.vip === 'pending' && just && (
          <div className="notice" role="status">{sp.dup ? 'همین پیشنهاد قبلاً آماده شده بود و هنوز منتظر تأیید شماست' : 'پیشنهاد آماده شد و منتظر تأیید شماست'}: <Link href="/">تأیید در «امروز»</Link>
            {just.quote && <Quote q={just.quote} />}</div>
        )}
        {sp.vip === 'refused' && (
          <div className="notice danger-notice" role="alert">
            این تخفیف ارائه نشد: {sp.why === 'non_incremental_profit' || !sp.why ? 'طبق پیش‌بینی، هزینه تخفیف بیشتر از سود اضافه‌ای است که می‌آورد (قاعده: تخفیف فقط با سود اضافه مثبت).' : (REASON_LABEL[sp.why] ?? 'متن یا مخاطبان مشکل دارند.')}
            {just?.quote && <Quote q={just.quote} />}
          </div>
        )}
        <p className="muted" style={{ margin: 0 }}>
          همه مشتریان ویژه، چه رضایت پیامک داده باشند چه نه، سر صندوق تخفیف می‌گیرند. در «ثبت فروش» تخفیف خودکار روی کالاهای مشمول کم می‌شود؛
          در فاکتور کامل، صفحه مشتری درصد را نشان می‌دهد. به کسانی که رضایت داده‌اند پیامک هم فرستاده می‌شود.
          ۲۰٪ مشتریان ویژه (گروه مقایسه) تخفیف نمی‌گیرند تا معلوم شود تخفیف واقعاً چقدر سود آورده است.
          پیش از تأیید، سود و زیان پیش‌بینی‌شده نشان داده می‌شود؛ تخفیفی که سود خالص اضافه نیاورد ارائه نمی‌شود.
        </p>
        <form action={vipOfferAction} className="sell-form" style={{ maxInlineSize: 640 }}>
          <label>درصد تخفیف<input name="pct" inputMode="decimal" required dir="ltr" defaultValue="5" /></label>
          <label>مدت (روز، ۱ تا ۳۰)<input name="days" inputMode="numeric" required dir="ltr" defaultValue="7" /></label>
          <fieldset style={{ border: 0, padding: 0, margin: 0, display: 'grid', gap: 6 }}>
            <legend>روی کدام کالاها؟</legend>
            <label className="sell-check"><input type="radio" name="scope" value="all" defaultChecked /> <span>همه کالاها</span></label>
            <label className="sell-check"><input type="radio" name="scope" value="products" /> <span>فقط این کالاها:</span></label>
            <div style={{ maxBlockSize: 220, overflowY: 'auto', display: 'grid', gap: 4, paddingInlineStart: 24 }}>
              {products.map((p) => (
                <label key={p.id} className="sell-check"><input type="checkbox" name="productIds" value={p.id} /> <span>{p.name} <span className="muted">· {faInt(p.sale_price)} تومان</span></span></label>
              ))}
            </div>
          </fieldset>
          <label>متن پیامک برای کسانی که رضایت داده‌اند (قابل ویرایش)
            <textarea name="message" rows={3} maxLength={600} required
              defaultValue={`مشتری ویژه گرامی، به پاس همراهی شما، ${store} برایتان تخفیف ویژه در نظر گرفته است. هنگام خرید شماره همراهتان را بگویید.`} />
            <span className="muted">درصد و مدت را خودتان در متن بنویسید اگر خواستید؛ ادعای «فقط امروز» یا «تعداد محدود» بدون مبنای واقعی پذیرفته نمی‌شود.</span>
          </label>
          <button type="submit" className="btn btn-primary">محاسبه و آماده کردن برای تأیید</button>
        </form>
        {offers.length > 0 && (
          <div className="table-wrap"><table className="table-stack">
            <thead><tr><th scope="col">پیشنهاد</th><th scope="col">وضعیت</th><th scope="col">تا</th><th scope="col">مشمول / کنترل</th><th scope="col">استفاده</th><th scope="col">تخفیف داده‌شده</th><th scope="col">سود هر مشتری: مشمول / کنترل</th><th scope="col">نتیجه</th></tr></thead>
            <tbody>{offers.map((o) => (
              <tr key={o.campaign_id}>
                <td className="wrap">{o.name}</td>
                <td>{OFFER_STATUS[o.status] ?? o.status}</td>
                <td>{o.ends_at && o.starts_at ? faDate(o.ends_at) : '—'}</td>
                <td>{faInt(o.offered)} / {faInt(o.control)}</td>
                <td>{faInt(o.redemptions)}</td>
                <td>{toman(o.discount_given)}</td>
                <td>{o.starts_at ? `${toman(o.np_per_offered)} / ${toman(o.np_per_control)}` : '—'}</td>
                <td className="wrap">{offerVerdict(o)}</td>
              </tr>
            ))}</tbody>
          </table></div>
        )}
      </div>
    </details>
  );
}

/** Products (0123): the list with stock and recent sales; the owner adds and edits. Staff see it without costs. */
export default async function ProductsPage({ searchParams }: { searchParams: Promise<{ q?: string; all?: string; saved?: string; arrivals?: string; why?: string; vip?: string; c?: string; dup?: string }> }) {
  const claims = await getSessionClaims('/products');
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  // 0186: the owner, or a supporter the owner allowed: prepares products and the VIP offer (the owner approves)
  const prep = await withTenant(claims, (db) => mayPrepare(db, claims.seller_role));
  const seesCost = seesOwnerViews(claims);   // 0183: the supporter reads purchase prices; only the owner edits
  const sp = await searchParams;
  const q = sp.q?.trim().slice(0, 80) || null;
  const all = sp.all === '1';
  const { rows, categories, arrivals, store, offers, profile } = await withTenant(claims, async (db) => ({
    profile: await getBusinessProfile(db),
    rows: await listProducts(db, q, all), categories: await listCategories(db), arrivals: await newArrivalsPreview(db),
    store: (await db.query('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name as string,
    offers: prep ? await vipOfferResults(db) : [] as VipOfferRow[],
  }));
  // what is in stock is what can be bought: those are ticked and named in the text (up to 3)
  const picked = arrivals.products.filter((p) => p.on_hand > 0).slice(0, 3);
  const low = rows.filter((p) => p.is_active && p.reorder_point != null && p.on_hand <= p.reorder_point).length;
  const noCost = seesCost ? rows.filter((p) => p.is_active && !(Number(p.cost_price) > 0)).length : 0;

  return (
    <main className="shell">
      <header className="topbar">
        <div><h1>کالاها</h1><div className="muted">{faInt(rows.length)} کالا{q ? ` برای «${q}»` : ''}{low ? ` · ${faInt(low)} کالا به نقطه سفارش رسیده` : ''}</div></div>
        <div className="topbar-actions"><Link href="/accounting?tab=purchase" className="btn">ثبت خرید (جنس رسیده)</Link><Link href="/import" className="btn">ورود از فایل</Link></div>
      </header>
      <RealGrowth claims={claims} mode="products" />

      {sp.saved && <p className="notice" role="status">کالا ذخیره شد.</p>}
      {noCost > 0 && <p className="notice danger-notice">{faInt(noCost)} کالای فعال قیمت خرید ندارد؛ بدون آن سود و هیچ پیشنهاد تخفیفی حساب نمی‌شود.</p>}

      {sp.arrivals === 'pending' && (
        <p className="notice" role="status">{sp.dup ? 'همین پیام کالاهای تازه قبلاً آماده شده بود و هنوز منتظر تأیید مالک است.' : 'پیام کالاهای تازه آماده شد و منتظر تأیید مالک است.'} {owner ? <Link href="/">تأیید و ارسال در «امروز»</Link> : 'مالک فروشگاه در «امروز» آن را می‌بیند.'}</p>
      )}
      {sp.arrivals === 'refused' && <p className="notice danger-notice" role="alert">پیام آماده نشد: {REASON_LABEL[sp.why ?? ''] ?? 'متن یا مخاطبان مشکل دارند.'}</p>}

      {arrivals.products.length > 0 && (
        <details className="card" style={{ marginBlockEnd: 16 }} open={sp.arrivals ? true : undefined}>
          <summary className="card-body"><strong>خبر کالاهای تازه به مشتریان ویژه</strong>
            <span className="muted"> · {faInt(arrivals.products.length)} کالای ۳۰ روز اخیر · {faInt(arrivals.vip_reachable)} مشتری ویژه با رضایت پیامک</span></summary>
          <form action={newArrivalsAction} className="card-body sell-form" style={{ paddingBlockStart: 0, maxInlineSize: 640 }}>
            <p className="muted" style={{ margin: 0 }}>
              مشتریان ویژه پیش از دیگران از کالاهای تازه خبردار می‌شوند. پیام فقط بعد از تأیید مالک فرستاده می‌شود؛ فقط به کسانی که رضایت پیامک داده‌اند؛
              با رعایت سقف پیام روزانه و ساعت سکوت؛ و ۲۰٪ مشتریان ویژه (گروه مقایسه) پیام نمی‌گیرند تا اثر واقعی آن روی فروش سنجیده شود.
              ادعای «محدود» یا «فقط امروز» بدون مبنای واقعی پذیرفته نمی‌شود.
            </p>
            <fieldset style={{ border: 0, padding: 0, margin: 0, display: 'grid', gap: 6 }}>
              <legend>کدام کالاها؟ (حداکثر ۱۰)</legend>
              {arrivals.products.map((p) => (
                <label key={p.id} className="sell-check">
                  <input type="checkbox" name="productIds" value={p.id} defaultChecked={picked.some((x) => x.id === p.id)} />
                  <span>{p.name} <span className="muted">· موجودی {faInt(p.on_hand)} · {faDate(p.created_at)}</span></span>
                </label>
              ))}
            </fieldset>
            <label>متن پیام (قابل ویرایش)
              <textarea name="message" rows={4} maxLength={600} required
                defaultValue={`مشتری ویژه گرامی، کالاهای تازه ${store} رسید: ${(picked.length ? picked : arrivals.products.slice(0, 1)).map((p) => p.name).join('، ')}. پیش از دیگران به شما خبر می‌دهیم.`} />
              <span className="muted">اگر کالاها را عوض کردید، نامشان را در متن هم درست کنید.</span>
            </label>
            {arrivals.vip_reachable === 0 && <p className="notice" style={{ margin: 0 }}>هنوز مشتری ویژه‌ای با رضایت پیامک نیست؛ پیام آماده می‌شود ولی کسی آن را نمی‌گیرد.</p>}
            <button type="submit" className="btn btn-primary">آماده کردن پیام برای تأیید مالک</button>
          </form>
        </details>
      )}

      {prep && <VipOffer sp={sp} offers={offers} store={store} products={rows.filter((p) => p.is_active && p.on_hand > 0).slice(0, 200)} />}

      {/* the store's categories, then its kind's usual ones it does not have yet (industry-kits.mjs) */}
      <datalist id="cats">{[...categories, ...suggestedCategories(profile?.industry_key, categories)].map((c) => <option key={c} value={c} />)}</datalist>

      {prep && (
        <details className="card" open={rows.length === 0 && !q || undefined} style={{ marginBlockEnd: 16 }}>
          <summary className="card-body"><strong>+ کالای تازه</strong></summary>
          <form action={productSaveAction} className="card-body sell-form" style={{ paddingBlockStart: 0 }}>
            <input type="hidden" name="key" value={randomUUID()} />
            <Fields categories="cats" adding />
            <button type="submit" className="btn btn-primary">افزودن کالا</button>
          </form>
        </details>
      )}

      <form method="get" role="search" className="search-bar">
        <div className="search-row">
          <input type="search" name="q" defaultValue={q ?? ''} placeholder="جست‌وجوی نام یا کد کالا" aria-label="جست‌وجوی کالا" />
          <button type="submit" className="btn">جست‌وجو</button>
        </div>
        <label className="sell-check"><input type="checkbox" name="all" value="1" defaultChecked={all} /> <span>کالاهای غیرفعال را هم نشان بده</span></label>
      </form>

      {rows.length === 0 ? <p className="notice">{q ? 'کالایی پیدا نشد.' : 'هنوز کالایی تعریف نشده است.'}</p> : (
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th scope="col">کالا</th><th scope="col">موجودی</th><th scope="col">قیمت فروش</th><th scope="col">فروش ۳۰ روز</th>{seesCost && <th scope="col">قیمت خرید</th>}<th scope="col">آخرین فروش</th></tr></thead>
          <tbody>{rows.map((p) => {
            const lowStock = p.is_active && p.reorder_point != null && p.on_hand <= p.reorder_point;
            return (
              <tr key={p.id} className={p.is_active ? undefined : 'muted'}>
                <td className="wrap">
                  {prep ? (
                    <details open={sp.saved === p.id || undefined}>
                      <summary><strong>{p.name}</strong> <span className="muted" dir="ltr">{p.sku}</span>{p.category && <span className="muted"> · {p.category}</span>}{!p.is_active && <span className="badge neutral"> غیرفعال</span>}</summary>
                      <form action={productSaveAction} className="sell-form" style={{ marginBlockStart: 8 }}>
                        <input type="hidden" name="productId" value={p.id} />
                        {q && <input type="hidden" name="q" value={q} />}
                        <Fields p={p} categories="cats" adding={false} />
                        <button type="submit" className="btn btn-primary">ذخیره</button>
                      </form>
                    </details>
                  ) : <><strong>{p.name}</strong> <span className="muted" dir="ltr">{p.sku}</span></>}
                </td>
                <td>{faInt(p.on_hand)}{lowStock && <span className="badge warning"> کم</span>}</td>
                <td>{faInt(p.sale_price)}</td>
                <td>{faInt(p.sold_30d)}</td>
                {seesCost && <td>{Number(p.cost_price) > 0 ? faInt(p.cost_price) : <span className="badge warning">ندارد</span>}</td>}
                <td>{p.last_sold_at ? faDate(p.last_sold_at) : '—'}</td>
              </tr>
            );
          })}</tbody>
        </table></div></div>
      )}
      <p className="muted">جنسی که رسید: «ثبت خرید» در حسابداری؛ موجودی و قیمت خرید (میانگین) خودکار به‌روز می‌شود. تغییر قیمت فروش در سابقه ممیزی می‌ماند.</p>
    </main>
  );
}
