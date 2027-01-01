import {labels,rateLevel} from '@/modules/kpi/confidence';
import Link from 'next/link';
import { Details, Finding, Findings } from '../finding';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDateTime, faInt, faPct, faTomanCompact } from '@/lib/format';
import {
  ASKED, ASKED_FA, CHANNEL_FA, CHANNELS, getOfferSettings, getReport, inquiryPage, OUTCOME_FA, OUTCOMES, productChoices,
  STATUS_FA, type InquiryRow,
} from '@/modules/inquiries';
import { inquiryAction, inquiryConsentAction, inquiryOfferAction, inquiryUpdateAction, storefrontAction } from '../actions';
import { getStorefront } from '@/modules/storefront';
import { ShareButtons } from '../i/[code]/share-buttons';
import { FilterLink } from '../filter-link';

export const dynamic = 'force-dynamic';

const DAYS = [30, 90, 180];
// fixed messages by key: the page never shows text taken from the URL
const ERR: Record<string, string> = {
  channel: 'کانال استعلام را انتخاب کنید.', outcome: 'نتیجه را از فهرست انتخاب کنید.', product: 'بنویسید درباره کدام کالا پرسید.',
  price: 'قیمت اعلام‌شده باید عدد باشد.', phone: 'شماره همراه درست نیست (مثلاً ۰۹۱۲۳۴۵۶۷۸۹).',
  handle: 'نام کاربری اینستاگرام فقط حروف انگلیسی، عدد، نقطه و زیرخط است.', name: 'نام حداکثر ۸۰ نویسه است.', input: 'ورودی درست نیست.',
  bale: 'نام کاربری بله: حروف انگلیسی، عدد و زیرخط، ۵ تا ۳۲ نویسه، با حرف شروع شود.',
  offer_days: 'فاصله باید بین ۱ تا ۶۰ روز باشد.', offer_pct: 'درصد تخفیف باید بین ۱ تا ۵۰ باشد (برای روشن کردن پیشنهاد لازم است).',
};
const OK: Record<string, string> = {
  saved: 'ثبت شد.',
  pending: 'ثبت شد. اجازه پیامک پس از تأیید مالک فعال می‌شود.',
  offer: 'تنظیم پیشنهاد تخفیف ثبت شد.',
  storefront: 'تنظیم ویترین ثبت شد.',
};

function Who({ r,currentUser }: { r: InquiryRow;currentUser:string }) {
  return (
    <>
      {r.customer_id ? <Link href={`/customers/${r.customer_id}`}>{r.customer_name ?? r.phone ?? 'مشتری'}</Link> : r.customer_name || '—'}
      {r.responsible_id&&<small>مسئول · {r.responsible_id===currentUser?'شما':r.responsible_id.slice(0,6)}</small>}{r.requested_on&&!r.contact_handle&&!r.phone&&<b>یادآور حضوری</b>}{r.requested_on&&<div>موعد {faDate(r.requested_on)}</div>}
      {r.intake&&<small>{Object.values(r.intake).filter(Boolean).join(' · ')}</small>}
      {r.contact_handle && <div className="muted" style={{ fontSize: 12 }}><bdi dir="ltr">@{r.contact_handle}</bdi></div>}
    </>
  );
}

/** People who asked about a product and did not buy: record, follow up, measure (migration 0087). */
export default async function InquiriesPage({ searchParams }: { searchParams: Promise<{ manual?:string; history?:string; consent?:string; mine?:string; days?: string; err?: string; ok?: string }> }) {
  const claims = await getSessionClaims('/inquiries');
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const sp = await searchParams;
  const days = DAYS.includes(Number(sp.days)) ? Number(sp.days) : 90;
  const asOf = analyticsAsOf();
  const mine=sp.mine==='1';
  const { choices, history, queue, consent, report, offer, shop } = await withTenant(claims, async (db) => ({
    choices: await productChoices(db), history:await inquiryPage(db,'history',Number(sp.history)),queue:await inquiryPage(db,'manual',Number(sp.manual),mine),consent:owner?await inquiryPage(db,'consent',Number(sp.consent)):null, report: await getReport(db, asOf, days), offer: await getOfferSettings(db),
    shop: await getStorefront(db),
  }));
  const shopUrl = shop.code ? `${(process.env.APP_BASE_URL ?? '').replace(/\/$/, '')}/s/${shop.code}` : null;
  const rows=history.rows, pending=consent?.rows??[], manual=queue.rows;
  const nav=(kind:'manual'|'history'|'consent',info:typeof queue|null,anchor:string)=>{
    if(!info||info.pages<=1)return null;
    const url=(n:number)=>'/inquiries?days='+days+'&mine='+Number(mine)+'&'+kind+'='+n+'#'+anchor;
    return <nav className="inline-form">{info.current>1&&<FilterLink href={url(info.current-1)}>قبلی</FilterLink>} صفحه {faInt(info.current)} از {faInt(info.pages)} {info.current<info.pages&&<FilterLink href={url(info.current+1)}>بعدی</FilterLink>}</nav>
  };
  const err = ERR[sp.err ?? ''] ?? null;
  const ok = OK[sp.ok ?? ''] ?? null;
  const lost = report.products.filter((p) => p.out_of_stock > 0).sort((a, b) => b.out_of_stock - a.out_of_stock);
  const pricey = report.products.filter((p) => p.too_expensive > 0).sort((a, b) => b.too_expensive - a.too_expensive);

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>استعلام‌ها</h1>
          <div className="inline-form">{claims.seller_role!=='staff'&&<Link href="/settings/coach-copy">کارگاه پیامک برای مربی و تیم مجاز</Link>}
          {owner && <Link href="/acquisition/hub">اولویت پیگیری تا اولین خرید</Link>}</div>
          <div className="muted">کسانی که از موجودی یا قیمت پرسیدند؛ ثبت، پیگیری و سنجش تبدیل به مشتری</div>
        </div>
      </header>

      {owner && <Link className="btn" href="/acquisition/plan#responses">صف پاسخ و آزمایش جذب مشتری</Link>}
      <nav className="inline-form" aria-label="دسترسی سریع استعلام">{claims.seller_role==='support'?<a className="btn" href="#new-h">ثبت استعلام</a>:<Link className="btn" href="/sell#missed">ثبت سریع عدم خرید</Link>}<a className="btn" href="#manual-h">صف پیگیری · {faInt(queue.total)}</a><a className="btn" href="#conversion-data">گزارش تبدیل</a></nav>
      <details className="details-block">
        <summary>بررسی موجودی و قیمت · {faInt(lost.length)} کالا با گزارش کمبود و {faInt(pricey.length)} کالا با اعتراض به قیمت</summary>
      <Findings id="find-h" empty="از استعلام‌ها نکته‌ای که کاری لازم داشته باشد پیدا نشد.">
        {[
          // three or more asks before a product counts as lost demand: one or two can be chance
          ...lost.filter((p) => p.out_of_stock >= 3).slice(0, 3).map((p) => (
            <Finding key={`o-${p.product}`} tone="bad" title={`${p.product}: پرسیدند و نبود`}
              data={`${faInt(p.out_of_stock)} استعلام در ${faInt(days)} روز اخیر که کالا موجود نبود`}
              analysis="احتمال تکرار درخواست یا خرید جایگزین وجود دارد."
              action="قبل از سفارش، تعداد متقاضیان یکتا، جایگزین‌ها، قیمت روز و نقدینگی را بررسی کنید."
              value={p.price_now ? `حدود ${faTomanCompact(p.out_of_stock * p.price_now)} ارزش اسمی درخواست‌ها با قیمت فعلی` : undefined} />
          )),
          ...pricey.filter((p) => p.too_expensive >= 3).slice(0, 3).map((p) => (
            <Finding key={`e-${p.product}`} tone="warn" title={`${p.product}: به نظر مشتری‌ها گران است`}
              data={`${faInt(p.too_expensive)} مورد از ${faInt(p.asked)} استعلام، اعتراض به قیمت داشتند`}
              analysis="اعتراض به قیمت تکرار شده است؛ ولی تا قیمت رقبا را ندانید، معلوم نیست مشکل از قیمت است."
              action="قیمت این کالا را در «قیمت رقبا» ثبت و مقایسه کنید" link="/competitors" />
          )),
        ]}
      </Findings>
      </details>

      <details className="details-block" open={sp.ok==='storefront'}><summary>تنظیمات ویترین آنلاین · {shop.enabled?'فعال':'خاموش'}</summary>
      <section className="section" aria-labelledby="shop-h">
        <div className="section-head"><h2 id="shop-h">🛍️ ویترین آنلاین</h2>
          {shop.enabled && <span className="muted">۳۰ روز: {faInt(shop.requests30)} درخواست، {faInt(shop.converted30)} خرید</span>}</div>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <p style={{ margin: 0 }}>یک صفحه از کالاهای فعال با قیمت و «موجود / ناموجود» (بدون تعداد) برای بیو اینستاگرام یا بله. هر «می‌خواهم» یک استعلام همین صفحه می‌شود: پیگیری، خبر رسیدن کالای ناموجود و سنجش خرید، مثل بقیه استعلام‌ها.</p>
          {shop.enabled && shopUrl && (
            <>
              <div>پیوند ویترین: <a href={shopUrl} dir="ltr" target="_blank" rel="noopener noreferrer">{shopUrl}</a></div>
              <ShareButtons url={shopUrl} text="کالاها و قیمت‌های ما:" />
            </>
          )}
          {owner ? (
            <form action={storefrontAction} className="inline-form">
              <label className="sell-check"><input type="checkbox" name="enabled" defaultChecked={shop.enabled} /> <span>ویترین روشن باشد</span></label>
              <label>نام کاربری بله (اختیاری)<input name="bale" dir="ltr" defaultValue={shop.bale ?? ''} placeholder="my_shop" style={{ inlineSize: 140 }} /></label>
              <button type="submit" className="btn btn-primary">ذخیره</button>
            </form>
          ) : !shop.enabled && <p className="muted" style={{ margin: 0 }}>ویترین را مالک فروشگاه روشن می‌کند.</p>}
        </div></div>
      </section>
      </details>

      <section className="section" aria-labelledby="new-h">
        <div className="section-head"><h2 id="new-h">ثبت استعلام</h2></div>
        <div className="card"><div className="card-body">
          {err && <p className="notice danger-notice" role="alert">{err}</p>}
          {ok && <p className="notice" role="status">{ok}</p>}
          <details open={!!err||claims.seller_role==='support'}><summary>ثبت با جزئیات کانال، قیمت یا خرید حضوری</summary>
          <form action={inquiryAction} className="stack-form">
            <fieldset className="inline-form" style={{ border: 0, padding: 0 }}>
              <legend className="muted">کانال</legend>
              {CHANNELS.map((c) => (
                <label key={c}><input type="radio" name="channel" value={c} defaultChecked={c === 'in_store'} /> {CHANNEL_FA[c]}</label>
              ))}
            </fieldset>
            <label>کالا
              <input name="product" list="inq-products" required maxLength={120} placeholder="کد یا نام کالا" autoComplete="off" />
              <datalist id="inq-products">{choices.map((c) => <option key={c} value={c} />)}</datalist>
            </label>
            <div className="inline-form">
              <label>درباره
                <select name="asked" defaultValue="availability">{ASKED.map((a) => <option key={a} value={a}>{ASKED_FA[a]}</option>)}</select>
              </label>
              <label>نتیجه
                <select name="outcome" defaultValue="thinking">{OUTCOMES.map((o) => <option key={o} value={o}>{OUTCOME_FA[o]}</option>)}</select>
              </label>
              <label>قیمت اعلام‌شده (تومان)<input name="quoted_price" inputMode="numeric" /></label>
            </div>
            <div className="inline-form">
              <label>شماره همراه<input name="phone" inputMode="tel" autoComplete="off" placeholder="اختیاری" /></label>
              <label>نام<input name="name" maxLength={80} autoComplete="off" placeholder="اختیاری" /></label>
              <label>اینستاگرام<input name="handle" dir="ltr" maxLength={31} autoComplete="off" placeholder="@username" /></label>
            </div>
            <label>یادداشت<input name="note" maxLength={200} placeholder="مثلاً سایز ۳۸ می‌خواست" /></label>
            <label><input type="checkbox" name="sms_permission" /> خودش گفت برای خبر موجودی یا پیگیری پیامک بفرستیم</label>
            <button type="submit" className="btn btn-primary">ثبت</button>
          </form>
          <p className="muted">
            با شماره همراه، فرد به مشتری فروشگاه وصل یا به‌عنوان مشتری بالقوه ثبت می‌شود. پرسیدن قیمت رضایت پیامک نیست: فقط اگر خودش اجازه داد
            علامت بزنید؛ {owner ? 'چون مالک هستید، رضایت همین حالا با این استعلام به‌عنوان مدرک ثبت می‌شود.' : 'رضایت پس از تأیید مالک فعال می‌شود.'}
          </p></details>
        </div></div>
      </section>

      {owner && pending.length > 0 && (
        <section className="section" aria-labelledby="consent-h">{nav('consent',consent,'consent-h')}
          <div className="section-head"><h2 id="consent-h">اجازه پیامک در انتظار تأیید</h2><span className="muted">{faInt(consent?.total??0)} مورد</span></div>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>زمان</th><th>فرد</th><th>کالا</th><th>کانال</th><th /></tr></thead>
            <tbody>{pending.map((r) => (
              <tr key={r.id}>
                <td>{faDateTime(r.created_at)}</td><td><Who r={r} currentUser={claims.sub} /></td><td className="wrap">{r.product}</td><td>{CHANNEL_FA[r.channel]}</td>
                <td>
                  {/* one form per decision: the choice travels in a field of its own, never in the clicked button */}
                  <div className="inline-form" style={{ flexWrap: 'nowrap' }}>
                    <form action={inquiryConsentAction}>
                      <input type="hidden" name="id" value={r.id} /><input type="hidden" name="decision" value="confirm" />
                      <button type="submit" className="btn btn-primary">تأیید</button>
                    </form>
                    <form action={inquiryConsentAction}>
                      <input type="hidden" name="id" value={r.id} /><input type="hidden" name="decision" value="decline" />
                      <button type="submit" className="btn">رد</button>
                    </form>
                  </div>
                </td>
              </tr>
            ))}</tbody>
          </table></div></div>
        </section>
      )}

      <section className="section" aria-labelledby="manual-h">
        <div className="section-head"><h2 id="manual-h">پیگیری دستی</h2>
          <span className="muted">فقط با اجازه تماس بگیرید. درخواست بدون راه تماس و موعد، فقط در تحلیل تقاضا و سوابق می‌آید.</span></div>
          <div className="inline-form"><FilterLink href={'/inquiries?days='+days+'&mine='+(mine?'0':'1')+'#manual-h'}>{mine?'نمایش کل صف':'فقط پیگیری‌های من'}</FilterLink> {mine?'صف من':'کل صف'} · {faInt(queue.total)}</div>{nav('manual',queue,'manual-h')}
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th>زمان</th><th>فرد</th><th>کالا</th><th>کانال</th><th>نتیجه</th><th /></tr></thead>
          <tbody>
            {manual.length === 0 && <tr><td colSpan={6} className="muted">موردی برای پیگیری دستی نیست.</td></tr>}
            {manual.map((r) => (
              <tr key={r.id}>
                <td>{faDateTime(r.created_at)}</td><td><Who r={r} currentUser={claims.sub} /></td>
                <td className="wrap">{r.product}{r.note && <div className="muted" style={{ fontSize: 12 }}>{r.note}</div>}</td>
                <td>{CHANNEL_FA[r.channel]}</td><td>{OUTCOME_FA[r.outcome]}</td>
                <td>
                  <form action={inquiryUpdateAction}>
                    <input type="hidden" name="id" value={r.id} /><input type="hidden" name="followed_up" value="1" />
                    <input type="hidden" name="anchor" value="manual-h" />
                    <button type="submit" className="btn">پیگیری شد</button>
                  </form>
                </td>
              </tr>
            ))}
          </tbody>
        </table></div></div>
        <p className="muted">پیام خودکار فقط برای کسی می‌رود که شماره و رضایت پیامک دارد: «موجود شد» وقتی کالای ناموجود واقعاً موجود شود، و یک پیام تشکر و راهنما ۲ تا ۷ روز بعد اگر هنوز فکر می‌کند. برای «گران بود» پیام و تخفیف خودکار نمی‌رود.</p>
      </section>

      <Details id="offer-h" title="پیشنهاد تخفیف به استعلام‌های بی‌نتیجه" extra={<><span className="muted">{offer?.enabled && offer.discountPct !== null ? `روشن: ${faInt(offer.discountPct)}٪، ${faInt(offer.afterDays)} روز پس از استعلام` : 'خاموش'}</span></>}>
        <div className="card"><div className="card-body">
          {owner && offer ? (
            <form action={inquiryOfferAction} className="stack-form">
              <label><input type="checkbox" name="enabled" defaultChecked={offer.enabled} /> روشن باشد</label>
              <div className="inline-form">
                <label>چند روز پس از استعلام<input name="after_days" inputMode="numeric" defaultValue={faInt(offer.afterDays)} required /></label>
                <label>درصد تخفیف<input name="discount_pct" inputMode="numeric" defaultValue={offer.discountPct === null ? '' : faInt(offer.discountPct)} /></label>
              </div>
              <button type="submit" className="btn">ثبت</button>
            </form>
          ) : <p className="muted" style={{ marginBlock: 0 }}>فقط مالک فروشگاه پیشنهاد تخفیف را تنظیم می‌کند.</p>}
          <p className="muted">
            به کسی که درباره کالایی موجود پرسید و تا این تعداد روز نخرید، یک بار پیامک تخفیف پیشنهاد می‌شود (فقط با رضایت پیامک). درصد را شما
            تعیین می‌کنید{offer ? ` و از سقف تخفیف فروشگاه (${faInt(offer.maxDiscountPct)}٪) بیشتر نمی‌شود` : ''}. هر پیشنهاد فقط وقتی ساخته
            می‌شود که سود اضافه داشته باشد: بخشی از این افراد بدون تخفیف هم می‌خریدند و آن‌ها هم تخفیف می‌گیرند. اگر سود نداشته باشد،
            «بدون اقدام» با عدد و دلیلش در پیشنهادها می‌آید. هر پیشنهاد و کمپینش پیش از ارسال منتظر تأیید شماست. پیام تخفیف مهلت واقعی ۷ روز دارد.
          </p>
        </div></div>
      </Details>

      <Details open={sp.days!=null} id="rep-h" title="تبدیل به مشتری" extra={<><nav className="seg-control" aria-label="بازه">
            {DAYS.map((d) => (
              <FilterLink key={d} href={`/inquiries?days=${d}#rep-h`} className={`btn${d === days ? ' btn-primary' : ''}`} aria-current={d === days ? 'page' : undefined}>{faInt(d)} روز</FilterLink>
            ))}
          </nav></>}>
        <div className="card"><div className="card-body">
          {report.mature==null?<p id="conversion-data">گزارش خرید مستند پس از به‌روزرسانی پایگاه داده توسط مدیر در دسترس است.</p>:<>
          <p id="conversion-data" style={{ marginBlock: 0 }}>
            {faInt(report.inquiries)} درخواست تا پیش از {faDate(asOf)} · {faInt(report.inquiries-report.mature)} در انتظار تکمیل ۱۴ روز
            <br/>پوشش تطبیق در درخواست‌های با فرصت کامل · {faInt(report.eligible)} از {faInt(report.mature)} {report.mature>0&&faPct(report.eligible/report.mature)}<br/>از درخواست‌های قابل تطبیق، {faInt(report.converted)} مورد طی ۱۴ روز به خرید مستند رسید ({report.eligible?faPct(report.converted/report.eligible):'نرخ قابل محاسبه نیست'}).
            <br/>{(()=>{const e=rateLevel(report.converted,report.eligible,report.mature?report.eligible/report.mature:0);
              return <>اعتبار نرخ تبدیل · {labels[e.level]}{e.lo!=null&&<> · بازه تقریبی ۹۵٪ از {faPct(e.lo)} تا {faPct(e.hi)}</>}</>})()}
            <br/>{faInt(report.buyers)} خریدار یکتا · {faInt(report.orders)} فاکتور متمایز در تطبیق‌ها
            <br/>همان کالا {faInt(report.same_item)} · سایر کالاها {faInt(report.alternative)} · کالای بدون شناسه {faInt(report.converted-report.same_item-report.alternative)}
            <br/>خرید دیرهنگام مرتبط {faInt(report.late)} · خرید اعلامی بدون تطبیق {faInt(report.declared)} · خارج از نرخ ۱۴روزه
            <br/>هر فاکتور فقط یک بار شمرده می‌شود. نرخ‌ها فقط برای درخواست‌های دارای شناسه مشتری با فرصت کامل هستند. خرید بعدی لزوماً خرید کالای درخواستی نیست.
          </p>
          {report.by.length > 0 && (
            <div className="table-wrap" style={{ marginBlockStart: 12 }}><table className="table-stack">
              <thead><tr><th>گروه</th><th className="num">استعلام</th><th className="num">درخواست منتهی به خرید</th><th className="num">نرخ (بازه ۹۵٪)</th></tr></thead>
              <tbody>{report.by.map((b) => (
                <tr key={`${b.dimension}:${b.key}`}>
                  <td>{b.dimension === 'channel' ? CHANNEL_FA[b.key as keyof typeof CHANNEL_FA] : `نتیجه: ${OUTCOME_FA[b.key as keyof typeof OUTCOME_FA]}`}</td>
                  <td className="num">{faInt(b.inquiries)}</td><td className="num">{faInt(b.converted)}</td>
                  <td className="num">{b.inquiries===0?'—':<>{faPct(b.rate)}<div className="muted" style={{ fontSize: 12 }}>{faPct(b.lo)} تا {faPct(b.hi)}</div></>}</td>
                </tr>
              ))}</tbody>
            </table></div>
          )}
          </>}
        </div></div>
      </Details>

      <Details id="lost-h" title="درخواست کالای ناموجود و اعتراض به قیمت">
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th>کالا</th><th className="num">استعلام</th><th className="num">ناموجود بود</th><th className="num">گران بود</th>
            <th className="num">قیمت اعلام‌شده (میانگین)</th><th className="num">قیمت فعلی</th></tr></thead>
          <tbody>
            {lost.length + pricey.length === 0 && <tr><td colSpan={6} className="muted">موردی نیست.</td></tr>}
            {[...new Map([...lost, ...pricey].map((p) => [p.product_id ?? p.product, p])).values()].map((p) => (
              <tr key={p.product_id ?? p.product}>
                <td className="wrap">{p.product}</td><td className="num">{faInt(p.asked)}</td>
                <td className="num">{faInt(p.out_of_stock)}</td><td className="num">{faInt(p.too_expensive)}</td>
                <td className="num">{p.avg_quoted === null ? '—' : faTomanCompact(p.avg_quoted)}</td>
                <td className="num">{p.price_now === null ? '—' : faTomanCompact(p.price_now)}</td>
              </tr>
            ))}
          </tbody>
        </table></div></div>
        <p className="muted">هر استعلام ناموجود لزوماً به خرید منتهی نمی‌شد. پیش از سفارش، درخواست‌های تکراری و خرید جایگزین را بررسی کنید. اعتراض به قیمت به‌تنهایی برای تصمیم تخفیف کافی نیست.</p>
      </Details>

      <Details id="list-h" open={!!sp.history} title="همه استعلام‌ها و تقاضای ناشناس">{nav('history',history,'list-h')}
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th>زمان</th><th>فرد</th><th>کالا</th><th>کانال</th><th>وضعیت</th><th>نتیجه</th></tr></thead>
          <tbody>
            {rows.length === 0 && <tr><td colSpan={6} className="muted">هنوز استعلامی ثبت نشده است.</td></tr>}
            {rows.map((r) => (
              <tr key={r.id}>
                <td>{faDateTime(r.created_at)}</td><td><Who r={r} currentUser={claims.sub} /></td>
                <td className="wrap">{r.product}<div className="muted" style={{ fontSize: 12 }}>{ASKED_FA[r.asked as keyof typeof ASKED_FA]}{r.quoted_price !== null && ` · ${faTomanCompact(r.quoted_price)}`}</div></td>
                <td>{CHANNEL_FA[r.channel]}</td><td>{STATUS_FA[r.status]}</td>
                <td>
                  <form action={inquiryUpdateAction} className="inline-form" style={{ flexWrap: 'nowrap' }}>
                    <input type="hidden" name="id" value={r.id} /><input type="hidden" name="anchor" value="list-h" />
                    <select name="outcome" defaultValue={r.outcome} aria-label="نتیجه">{OUTCOMES.map((o) => <option key={o} value={o}>{OUTCOME_FA[o]}</option>)}</select>
                    <button type="submit" className="btn">ثبت</button>
                  </form>
                </td>
              </tr>
            ))}
          </tbody>
        </table></div></div>
        <p className="muted">
          خرید اعلامی در سابقه می‌ماند. برای نرخ تبدیل، خرید تکمیل‌شده پس از درخواست ملاک است. با تعیین موعد پیگیری، زمان باز بودن درخواست می‌تواند بیشتر شود.
        </p>
      </Details>
    </main>
  );
}
