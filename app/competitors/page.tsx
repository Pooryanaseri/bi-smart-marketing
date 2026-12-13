import { mayPrepare } from '@/modules/team';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { randomUUID } from 'node:crypto';
import { getGoalPlan } from '@/modules/goals';
import { goalGap } from '@/modules/goals/decision-review';
import { seesOwnerViews, getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDateTime, faDec, faInt, faSigned, faTomanCompact } from '@/lib/format';
import { competitorConnectorAction, competitorConnectorConfigAction, competitorSiteAction, recordCompetitorPriceAction, trackCompetitorAction } from '../actions';
import { ALERT_FA, AVAILABILITY_FA, getAlerts, getConnectors, getTracked, RECOMMENDATION_FA } from '@/modules/competitors';
import { Details, Finding, Findings } from '../finding';

// what the owner does with each recommendation, and why (in their words)
const REC_WHY: Record<string, string> = {
  price_review: 'رقیب ارزان‌تر است و هم‌قیمت شدن هنوز برای شما سود دارد.',
  bundle: 'هم‌قیمت شدن سود را کم می‌کند، ولی این کالا با کالای دیگری زیاد با هم خریده می‌شود.',
  service_perk: 'اگر هم‌قیمت شوید، هر فروش زیان می‌دهد؛ با خدمات (ارسال، ضمانت) رقابت کنید.',
};

export const dynamic = 'force-dynamic';

/** Competitor prices (PDF §17): manual tracking, alerts with a margin-aware recommendation; connectors only after legal review. */
export default async function CompetitorsPage({searchParams}: {searchParams: Promise<{h?:string; margin?:string}>}) {
  const claims = await getSessionClaims('/competitors');
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const query = await searchParams;
  const horizon = Number(query.h);
  const minMargin = Math.max(0,Math.min(100,Number(query.margin)||0));
  const owner = claims.seller_role === 'owner';
  const prep = await withTenant(claims, (db) => mayPrepare(db, claims.seller_role));   // 0186: adds competitor sites
  const d = await withTenant(claims, async (db) => ({
    goal: seesOwnerViews(claims) && [3,6,12].includes(horizon) ? (await getGoalPlan(db,asOf,[horizon]))[0] : null,
    tracked: await getTracked(db), alerts: await getAlerts(db, asOf), connectors: await getConnectors(db),
    products: (await db.query('SELECT id, sku, name FROM public.products WHERE is_active ORDER BY sku')).rows,
  }));
  const gap = d.goal ? goalGap(d.goal).gap : 0;
  const active = d.alerts.filter((a) => a.alert !== 'none');
  const sites = d.connectors.filter((c) => c.adapter === 'web_page');
  const crawler = process.env.COMPETITOR_CRAWLER_ENABLED === 'true';

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>قیمت رقبا</h1>
          <div className="muted">قیمت رقیب از صفحه سایت‌هایی که نام می‌برید یا ثبت دستی، و هشدار با پیشنهاد سودمحور · قیمت شما هرگز خودکار تغییر نمی‌کند</div>
        </div>
        <div className="topbar-actions"><Link href="/basket" className="btn">سبد و بسته</Link></div>
      </header>

      <Findings id="find-h" empty={d.alerts.length ? 'قیمت رقبا تغییری نکرده که کاری لازم باشد.' : 'هنوز قیمت رقیبی ثبت نشده است.'}>
        {active.filter((a) => a.alert !== 'stale' && REC_WHY[a.recommendation]).slice(0, 5).map((a) => (
          <Finding key={a.tracking_id} tone={a.recommendation === 'service_perk' ? 'bad' : 'warn'} title={`${a.product_name}: ${ALERT_FA[a.alert]}`}
            data={`قیمت شما ${faTomanCompact(a.our_price)} · ${a.competitor_name} ${faTomanCompact(a.competitor_price)}${a.gap_pct == null ? '' : ` (${faDec(a.gap_pct)}٪ فاصله)`} · ${faDateTime(a.checked_at)}`}
            analysis={REC_WHY[a.recommendation]} action={RECOMMENDATION_FA[a.recommendation]}
            value={a.margin_if_matched == null ? undefined : `سود هر عدد اگر هم‌قیمت شوید: ${faTomanCompact(a.margin_if_matched)}`} />
        ))}
      </Findings>

      {gap>0 && <section className="card card-body"><h2>اثر قیمت بر پوشش کسری درآمد</h2>
        <p>کسری مبنای تصمیم {faTomanCompact(gap)} است. تعداد زیر فرض می‌کند کل کسری از فروش یک کالا پوشش داده شود. تقاضا و موجودی لازم باید جداگانه بررسی شوند.</p>
        <ul>{active.filter(a=>a.alert==='competitor_lower' && a.our_price>0 && a.competitor_price>0).map(a=>
          <li key={a.tracking_id}>{a.product_name} · با قیمت فعلی {faInt(Math.ceil(gap/Number(a.our_price)))} واحد.
            {Number(a.cost_price)>0 && Number(a.margin_if_matched)>0 && 100*Number(a.margin_if_matched)>=minMargin*Number(a.competitor_price)
              ? ' با قیمت '+a.competitor_name+'، '+faInt(Math.ceil(gap/Number(a.competitor_price)))+' واحد لازم است.'
              : ' بهای خرید یا حاشیه سود، هم‌قیمت شدن با رقیب را توجیه نمی‌کند.'}</li>)}</ul>
        {!active.some(a=>a.alert==='competitor_lower' && a.our_price>0 && a.competitor_price>0) && <p>برای مقایسه، قیمت پایین‌تر و به‌روز رقیب لازم است.</p>}
      </section>}
      <Details id="al-h" title="هشدارها" extra={<><span className="muted">{active.length ? `${faInt(active.length)} مورد` : 'هشداری نیست'}</span></>}>
        {d.alerts.length === 0 ? <p className="notice">هنوز قیمت رقیبی ثبت نشده است.</p> : (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>کالا</th><th>رقیب</th><th className="num">قیمت ما</th><th className="num">قیمت رقیب</th><th className="num">فاصله</th>
              <th className="num">حاشیه اگر هم‌قیمت شویم</th><th>هشدار</th><th>پیشنهاد</th></tr></thead>
            <tbody>{d.alerts.map((a) => (
              <tr key={a.tracking_id}><td>{a.product_name} <bdi dir="ltr" className="muted">{a.sku}</bdi></td><td>{a.competitor_name}</td>
                <td className="num">{faTomanCompact(a.our_price)}</td>
                <td className="num">{faTomanCompact(a.competitor_price)}{a.change_pct != null && Number(a.change_pct) !== 0 ? <span className="muted"> ({faSigned(a.change_pct, '٪')})</span> : null}</td>
                <td className="num">{a.gap_pct == null ? '—' : `${faDec(a.gap_pct)}٪`}</td>
                <td className="num">{faTomanCompact(a.margin_if_matched)}</td>
                <td>{a.alert === 'none' ? '—' : <strong>{ALERT_FA[a.alert]}</strong>}{a.availability === 'out_of_stock' ? ' · رقیب ناموجود' : ''}</td>
                <td>{RECOMMENDATION_FA[a.recommendation] ?? a.recommendation}</td></tr>
            ))}</tbody>
          </table></div></div>
        )}
        <p className="muted">فاصله = (قیمت ما − قیمت رقیب) ÷ قیمت ما. اگر هم‌قیمت شدن سود هر واحد را صفر یا منفی کند، پیشنهاد مزیت خدماتی است نه تخفیف؛ اگر کالا بسته معنادار دارد، بسته. هر تغییر قیمت تصمیم مالک است.</p>
      </Details>

      <Details id="site-h" title="سایت‌های رقیب" extra={<><span className="muted">{sites.length ? `${faInt(sites.length)} سایت` : 'هنوز سایتی نام نبرده‌اید'}{!crawler && ' · بررسی خودکار روی سرور خاموش است'}</span></>}>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
          <p className="muted" style={{ margin: 0 }}>
            سایت رقیب را یک بار نام ببرید؛ بعد هر کالایی که لینک صفحه‌اش را از همان سایت در «کالاهای ردیابی‌شده» بگذارید، روزی یک بار خودکار بررسی می‌شود.
            قیمت فقط از داده ساختاریافته صفحه خوانده می‌شود (همان که موتورهای جستجو می‌خوانند)؛ اگر صفحه آن را نداشته باشد، خطا نشان داده می‌شود و حدس زده نمی‌شود.
            ورود به حساب یا دور زدن محدودیت سایت انجام نمی‌شود و هر سایت حداکثر ۶ درخواست در دقیقه می‌گیرد. قیمت ریالی به تومان تبدیل می‌شود.
          </p>
          {sites.length > 0 && (
            <ul className="today-list">{sites.map((c) => (
              <li key={c.source}><b>{c.config?.note ?? c.config?.host}</b> · <bdi dir="ltr">{c.config?.host}</bdi> · {c.enabled ? 'روشن' : 'خاموش'}
                {c.last_success_at && <> · آخرین موفقیت {faDateTime(c.last_success_at)}</>}
                {c.last_error && <div className="muted">آخرین خطا: {c.last_error}</div>}</li>
            ))}</ul>
          )}
          {prep && (
            <form action={competitorSiteAction} style={{ display: 'grid', gap: 8, maxInlineSize: 560 }}>
              <div className="inline-form">
                <input name="name" placeholder="نام رقیب" aria-label="نام رقیب" required />
                <input name="address" placeholder="shop.example.ir" aria-label="نشانی سایت" dir="ltr" required />
              </div>
              <input name="attestation" aria-label="چرا مجاز است" placeholder="چرا خواندن صفحه‌های عمومی این سایت مجاز است (قوانین سایت را خواندم، روزی یک بار)" required minLength={20} />
              <div><button type="submit" className="btn btn-primary">افزودن سایت</button></div>
            </form>
          )}
        </div></div>
      </Details>

      <Details id="tr-h" title="کالاهای ردیابی‌شده">
        {d.tracked.length === 0 && <p className="notice">هنوز کالایی برای ردیابی قیمت رقیب ثبت نشده است؛ از فرم زیر شروع کنید.</p>}
        {d.tracked.length > 0 && (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>کالا</th><th>رقیب</th><th>منبع</th><th className="num">قیمت فعلی</th><th>وضعیت کالا نزد رقیب</th><th>آخرین بررسی</th><th>ثبت قیمت جدید</th></tr></thead>
            <tbody>{d.tracked.map((t) => (
              <tr key={t.id}><td>{t.product_name}</td><td>{t.competitor_name}{t.source_url ? <> · <a href={t.source_url} target="_blank" rel="noopener noreferrer nofollow">لینک</a></> : null}</td>
                <td>{t.source === 'manual' ? 'دستی' : sites.find((x) => x.source === t.source) ? `خودکار از ${sites.find((x) => x.source === t.source)?.config.host}` : t.source}{t.error_count > 0 && <div className="muted">{faInt(t.error_count)} خطا</div>}</td><td className="num">{t.current_price ? faTomanCompact(t.current_price) : '—'}</td>
                <td>{AVAILABILITY_FA[t.availability]}</td><td>{t.checked_at ? faDateTime(t.checked_at) : '—'}</td>
                <td>{t.source === 'manual' && (
                  <form action={recordCompetitorPriceAction} className="inline-form">
                    <input type="hidden" name="trackingId" value={t.id} />
                    <input type="hidden" name="key" value={randomUUID()} />
                    <input name="price" inputMode="numeric" placeholder="قیمت (تومان)" aria-label="قیمت رقیب" required />
                    <select name="availability" aria-label="موجودی رقیب" defaultValue="in_stock">
                      <option value="in_stock">موجود</option><option value="out_of_stock">ناموجود</option><option value="unknown">نامعلوم</option>
                    </select>
                    <button type="submit" className="btn">ثبت</button>
                  </form>)}</td></tr>
            ))}</tbody>
          </table></div></div>
        )}
        <div className="card" style={{ marginBlockStart: 12 }}><div className="card-body">
          <form action={trackCompetitorAction} className="inline-form">
            <input type="hidden" name="key" value={randomUUID()} />
            <select name="productId" aria-label="کالا" required>{d.products.map((p) => <option key={p.id} value={p.id}>{p.name} ({'\u2066'}{p.sku}{'\u2069'})</option>)}</select>
            <input name="competitorName" placeholder="نام رقیب" aria-label="نام رقیب" required />
            <input name="sourceUrl" placeholder="لینک صفحه کالا نزد رقیب (https، اختیاری)" aria-label="لینک" dir="ltr" />
            <input name="price" inputMode="numeric" placeholder="قیمت فعلی (تومان، اختیاری)" aria-label="قیمت فعلی" />
            <button type="submit" className="btn btn-primary">افزودن رقیب</button>
          </form>
          <p className="muted" style={{ marginBlockEnd: 0 }}>اگر لینک از سایتی باشد که بالا نام برده‌اید، قیمت خودکار بررسی می‌شود؛ وگرنه دستی ثبت کنید. فقط نام، لینک و قیمت ذخیره می‌شود.</p>
        </div></div>
      </Details>

      {/* automatic checks need a competitor with an official JSON API, which shops selling on Instagram rarely have:
          folded away unless a connection is on (the kill switch then stays in sight) */}
      <details className="advanced" open={d.connectors.some((c) => c.enabled && c.adapter !== 'web_page') || undefined}>
        <summary><h2 id="conn-h">پیشرفته: اتصال خودکار به API رقبا</h2></summary>
        <div className="section-head">
          <span className="muted">فقط اگر رقیبی API رسمی دارد؛ ثبت دستی قیمت در بالا برای بیشتر فروشگاه‌ها کافی است.</span>
          <form action={competitorConnectorAction}><input type="hidden" name="op" value="kill" /><button type="submit" className="btn">خاموش کردن همه (کلید قطع اضطراری)</button></form></div>
        <p className="notice">اتصال خودکار فقط با API رسمی یا منبع مجاز و پس از بررسی قانونی: رعایت قوانین استفاده و محدودیت درخواست، بدون دور زدن احراز هویت. وقتی API گرفتید: (۱) کلید را در محیط Worker با نامی مثل <bdi dir="ltr">COMPETITOR_SHOP_KEY</bdi> بگذارید (هرگز اینجا) و از اپراتور پلتفرم بخواهید آن را به فروشگاه شما و میزبان API متصل کند، (۲) تنظیمات را ثبت کنید، (۳) با <bdi dir="ltr">npm run competitor:test-connector</bdi> آزمایش کنید، (۴) با تأییدیه قانونی روشن کنید. Ghost Shopper پیاده نشده است.</p>
        {d.connectors.some((c) => c.adapter !== 'web_page') && (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>منبع</th><th>وضعیت</th><th>آداپتور و نشانی</th><th>تأییدیه قانونی</th><th className="num">در صف</th><th>سلامت</th></tr></thead>
            <tbody>{d.connectors.filter((c) => c.adapter !== 'web_page').map((c) => (
              <tr key={c.source}><td><bdi dir="ltr">{c.source}</bdi></td><td>{c.enabled ? 'روشن' : 'خاموش'}</td>
                <td className="wrap">{c.adapter === 'fixture' ? 'آزمایشی (فایل محلی)' : c.config?.url_template ? <><bdi dir="ltr">{c.config.url_template}</bdi> · هر {faInt(c.refresh_hours)} ساعت</> : 'تنظیم نشده'}</td>
                <td className="wrap">{c.legal_attestation ? `${c.legal_attestation} (${faDateTime(c.legal_attested_at)})` : '—'}</td>
                <td className="num">{faInt(c.queued)}</td>
                <td>{c.circuit_open_until && new Date(c.circuit_open_until) > new Date() ? `قطع موقت تا ${faDateTime(c.circuit_open_until)}`
                  : c.consecutive_failures ? `${faInt(c.consecutive_failures)} خطای پیاپی` : c.last_success_at ? `آخرین موفقیت ${faDateTime(c.last_success_at)}` : '—'}</td></tr>
            ))}</tbody>
          </table></div></div>
        )}
        {owner && (
          <div className="card" style={{ marginBlockStart: 12 }}><div className="card-body">
            <form action={competitorConnectorConfigAction} style={{ display: 'grid', gap: 8 }}>
              <div className="inline-form">
                <input name="source" placeholder="نام منبع (لاتین)" aria-label="نام منبع" dir="ltr" required />
                <select name="adapter" aria-label="آداپتور" defaultValue="http_json"><option value="http_json">API رسمی (JSON)</option><option value="fixture">آزمایشی (فایل محلی)</option></select>
                <input name="refreshHours" inputMode="numeric" defaultValue="24" aria-label="فاصله بررسی (ساعت)" />
              </div>
              <textarea name="config" dir="ltr" rows={6} aria-label="تنظیمات JSON"
                defaultValue={JSON.stringify({ url_template: 'https://api.example.ir/v1/products/{identifier}/price', auth: { type: 'header', name: 'X-Api-Key', secret_env: 'COMPETITOR_SHOP_KEY' }, price_path: 'data.price', availability_path: 'data.stock', currency: 'IRT' }, null, 2)} />
              <div><button type="submit" className="btn">ثبت تنظیمات (اتصال خاموش می‌شود تا دوباره تأیید کنید)</button></div>
            </form>
            <form action={competitorConnectorAction} className="inline-form" style={{ marginBlockStart: 12 }}>
              <input name="source" placeholder="نام منبع (لاتین)" aria-label="نام منبع" dir="ltr" required />
              <input name="attestation" placeholder="تأییدیه قانونی: کدام API یا قانون استفاده بررسی شد، محدودیت درخواست" aria-label="تأییدیه قانونی" />
              <button type="submit" name="op" value="enable" className="btn">روشن کردن</button>
              <button type="submit" name="op" value="disable" className="btn">خاموش کردن</button>
            </form>
          </div></div>
        )}
      </details>
    </main>
  );
}
