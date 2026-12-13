import { mayPrepare } from '@/modules/team';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faToman, faTomanCompact } from '@/lib/format';
import { replacementCostAction } from '../actions';
import { Details, Finding, Findings } from '../finding';
import { insightCards } from '../insight-findings';
import { getOpenInsights } from '@/modules/insights';
import { getDiscountResponse, getFreeShipping, getLaggingPrices, getMarkdownPlans, getPriceChangeResults, getPriceRises, getProductPnl, SOURCE_FA, type FreeShippingRow } from '@/modules/pricing';

export const dynamic = 'force-dynamic';

const VERDICT = {
  discount_pays: { text: 'تخفیف سودآور است', tone: 'success' },
  no_profitable_discount: { text: 'تخفیف سود را بالا نمی‌برد', tone: 'neutral' },
  unknown: { text: 'داده کافی نیست', tone: 'neutral' },
} as const;
const PLAN = {
  plan: { text: 'برنامه تخفیف پله‌ای', tone: 'warning' },
  no_profitable_markdown: { text: 'تخفیف سودآور نیست', tone: 'neutral' },
  unknown_response: { text: 'واکنش به تخفیف نامعلوم', tone: 'neutral' },
} as const;
const SHIP: Record<FreeShippingRow['verdict'], { text: string; tone: string }> = {
  plausible: { text: 'شدنی', tone: 'success' },
  needs_many_to_top_up: { text: 'نیاز به همراهی زیاد', tone: 'warning' },
  never_pays: { text: 'سود نمی‌دهد', tone: 'neutral' },
  already_free: { text: 'ارسال الان رایگان است', tone: 'neutral' },
};

/** How deep a discount pays per product, and a staged markdown for dead stock (migration 0080, GR-06). */
export default async function PricingPage() {
  const claims = await getSessionClaims('/pricing');
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const { resp, plans, ship, lag, rises, changes, pnl, insights } = await withTenant(claims, async (db) => ({
    resp: await getDiscountResponse(db, asOf), plans: await getMarkdownPlans(db, asOf), ship: await getFreeShipping(db, asOf),
    lag: await getLaggingPrices(db), rises: await getPriceRises(db, asOf),
    changes: claims.seller_role === 'owner' ? await getPriceChangeResults(db, asOf) : [],
    pnl: await getProductPnl(db, asOf, 90), insights: await getOpenInsights(db),
  }));
  const losing = pnl.filter((p) => p.verdict !== 'ok');
  const pnlNotes = pnl[0]?.evidence.notes ?? {};
  const owner = claims.seller_role === 'owner';
  const prep = await withTenant(claims, (db) => mayPrepare(db, claims.seller_role));   // 0186: purchase prices of today
  const pays = resp.filter((r) => r.verdict === 'discount_pays').length;
  const hold = plans[0]?.evidence.holding_cost_pct_month ?? null;
  // measured (not assumed) responses only; the profit of a depth is at the conservative end of the slope (0080)
  const payingDiscounts = resp.filter((r) => r.verdict === 'discount_pays' && r.source !== 'none' && (r.delta_np_per_week ?? 0) > 0)
    .sort((a, b) => (b.delta_np_per_week ?? 0) - (a.delta_np_per_week ?? 0)).slice(0, 3);
  const noDiscount = resp.filter((r) => r.verdict === 'no_profitable_discount' && r.source !== 'none');

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>قیمت و تخفیف</h1>
          <div className="muted">{faDate(asOf)} · فروش ۳۶۵ روز گذشته · فقط فاکتورهای معتبر</div>
        </div>
        <div className="topbar-actions"><Link href="/basket" className="btn">سبد خرید</Link></div>
      </header>

      <Findings id="find-h" empty="امروز کاری روی قیمت‌ها لازم نیست.">
        {[
          ...insightCards(insights, ['pricing', 'dead_stock', 'product_pnl'], owner, '/pricing'),
          ...payingDiscounts.map((r) => (
            <Finding key={`d-${r.product_id}`} tone="good" title={`${r.product_name}: تخفیف ${faDec(r.recommended_depth_pct)}٪ سود می‌دهد`}
              data={`${faInt(r.weeks)} هفته فروش، ${faInt(r.discounted_weeks)} هفته با تخفیف · هفته‌ای ${faDec(r.base_weekly_units)} عدد`}
              analysis="با بدبینانه‌ترین برآورد از واکنش مشتری‌ها، این تخفیف فروش را آن‌قدر بالا می‌برد که سود بیشتر شود."
              action={`در کمپین یا فروش ویژه این کالا تا ${faDec(r.recommended_depth_pct)}٪ تخفیف بدهید، نه بیشتر`}
              value={`حدود ${faTomanCompact((r.delta_np_per_week ?? 0) * 4.345)} در ماه`} />
          )),
          noDiscount.length > 0 && (
            <Finding key="no-disc" tone="warn" title={`${faInt(noDiscount.length)} کالا: سود تخفیف ثابت نشده`}
              data={noDiscount.slice(0, 4).map((r) => r.product_name).join('، ') + (noDiscount.length > 4 ? ' و …' : '')}
              analysis="در تخفیف‌های گذشته، با برآورد محتاطانه، فروش آن‌قدر بالا نرفته که کم شدن سود هر فروش جبران شود."
              action="به این کالاها تخفیف ندهید، مگر به‌صورت آزمون در کمپین با گروه مقایسه" />
          ),
        ]}
      </Findings>

      <Details id="lag-h" title="قیمت خرید امروز و قیمت‌های عقب‌مانده" extra={<><span className="muted">{lag.length ? `${faInt(lag.length)} کالا گران‌تر از میانگین بهای انبار خریده می‌شود${lag.some((l) => l.below_cost) ? ` · ${faInt(lag.filter((l) => l.below_cost).length)} کالا زیر قیمت خرید امروز` : ''}` : 'موردی نیست'}</span></>}>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
          <p className="muted" style={{ margin: 0 }}>
            با تورم، پر کردن دوباره قفسه گران‌تر از بهای میانگین انبار است. همه محاسبه‌های سود تخفیف و پیشنهادها حالا با بیشترِ این دو انجام می‌شود
            تا تخفیفی که با بهای قدیمی سودده به نظر می‌آید ولی با خرید بعدی زیان می‌دهد پیشنهاد نشود. قیمت خرید امروز از هر خرید ثبت‌شده در حسابداری
            خودکار برداشته می‌شود؛ اگر خریدها را اینجا ثبت نمی‌کنید یا تأمین‌کننده قیمت تازه داده، خودتان وارد کنید. قیمت فروش هرگز خودکار عوض نمی‌شود.
          </p>
          {prep && (
            <form action={replacementCostAction} className="inline-form">
              <label>کد کالا <input name="sku" dir="ltr" required maxLength={64} style={{ inlineSize: 140 }} /></label>
              <label>قیمت خرید امروز هر عدد (تومان؛ خالی = پاک کردن) <input name="cost" inputMode="numeric" style={{ inlineSize: 140 }} /></label>
              <button type="submit" className="btn">ثبت</button>
            </form>
          )}
          {lag.length > 0 && (
            <div className="table-wrap"><table className="table-stack">
              <thead><tr><th scope="col">کالا</th><th scope="col">قیمت فروش</th><th scope="col">بهای میانگین</th><th scope="col">قیمت خرید امروز</th>
                <th scope="col">حاشیه با بهای میانگین</th><th scope="col">حاشیه با قیمت امروز</th><th scope="col">قیمت برای همان حاشیه</th></tr></thead>
              <tbody>{lag.map((l) => (
                <tr key={l.product_id}>
                  <td>{l.product_name} <bdi dir="ltr" className="muted">{l.sku}</bdi>{l.below_cost && <> <span className="badge danger">زیر قیمت خرید</span></>}</td>
                  <td>{faToman(l.sale_price)}</td><td>{faToman(l.cost_price)}</td>
                  <td>{faToman(l.replacement_cost)}{l.replacement_cost_at && <div className="muted">{faDate(l.replacement_cost_at)}</div>}</td>
                  <td>{l.margin_now == null ? '—' : faPct(l.margin_now)}</td><td>{l.margin_at_replacement == null ? '—' : faPct(l.margin_at_replacement)}</td>
                  <td>{l.price_to_keep_margin == null ? '—' : faToman(l.price_to_keep_margin)}</td>
                </tr>
              ))}</tbody>
            </table></div>
          )}
        </div></div>
      </Details>

      <Details id="pnl-h" title="سود واقعی هر کالا" extra={<><span className="muted">{pnl.length ? `۹۰ روز گذشته · ${faInt(pnl.filter((p) => p.verdict === 'loss').length)} کالا زیان‌ده، ${faInt(pnl.filter((p) => p.verdict === 'thin').length)} کم‌سود` : 'فروشی ثبت نشده'}</span></>}>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
          <p className="muted" style={{ margin: 0 }}>
            سود خالص ثبت‌شده هر کالا (پس از تخفیف‌ها) منهای هزینه سفارش‌های مرجوعی، هزینه نگهداری موجودی امروز و فاصله قیمت خرید امروز با قیمتی که
            فروخته شده (اگر دوباره با قیمت امروز بخرید، همین فروش‌ها این‌قدر کمتر سود دارند). کمتر از ۵٪ فروش «کم‌سود» است. فقط فاکتورهای معتبر.
          </p>
          {(pnlNotes.return_cost || pnlNotes.holding_cost) && (
            <p className="notice" style={{ margin: 0 }}>
              {pnlNotes.return_cost && 'هزینه هر سفارش مرجوعی وارد نشده و صفر حساب شده. '}
              {pnlNotes.holding_cost && 'هزینه نگهداری موجودی وارد نشده و صفر حساب شده. '}
              <Link href="/settings">ورود در تنظیمات</Link>
            </p>
          )}
          {losing.length === 0 ? <p className="muted" style={{ margin: 0 }}>{pnl.length ? 'همه کالاها پس از همه هزینه‌ها سود دارند.' : 'هنوز فروشی برای سنجش نیست.'}</p> : (
            <div className="table-wrap"><table className="table-stack">
              <thead><tr><th scope="col">کالا</th><th scope="col">فروش</th><th scope="col">سود ثبت‌شده</th><th scope="col">مرجوعی</th><th scope="col">نگهداری</th><th scope="col">گرانی خرید امروز</th><th scope="col">سود پس از همه</th></tr></thead>
              <tbody>{losing.slice(0, 30).map((p) => (
                <tr key={p.product_id}>
                  <td>{p.product_name} <bdi dir="ltr" className="muted">{p.sku}</bdi> <span className={`badge ${p.verdict === 'loss' ? 'danger' : 'warning'}`}>{p.verdict === 'loss' ? 'زیان‌ده' : 'کم‌سود'}</span></td>
                  <td>{faTomanCompact(p.revenue)}<div className="muted">{faInt(p.units)} عدد</div></td>
                  <td>{faTomanCompact(p.net_profit)}{p.discounts > 0 && <div className="muted">تخفیف {faTomanCompact(p.discounts)}</div>}</td>
                  <td>{p.return_costs > 0 ? `−${faTomanCompact(p.return_costs)}` : '—'}{p.returned_units > 0 && <div className="muted">{faInt(p.returned_units)} عدد برگشتی</div>}</td>
                  <td>{p.holding_cost > 0 ? `−${faTomanCompact(p.holding_cost)}` : '—'}</td>
                  <td>{p.replacement_gap > 0 ? `−${faTomanCompact(p.replacement_gap)}` : '—'}</td>
                  <td><strong>{faTomanCompact(p.profit_after_all)}</strong>{p.margin_after_all != null && <div className="muted">{faPct(p.margin_after_all)} فروش</div>}</td>
                </tr>
              ))}</tbody>
            </table></div>
          )}
        </div></div>
      </Details>

      <Details id="rise-h" title="افزایش قیمت" extra={<><span className="muted">{(() => {
        const proven = rises.filter((r) => r.reason === 'raise_pays' || r.reason === 'below_cost').length;
        return rises.length ? `${faInt(rises.length)} کالا بررسی شد · ${proven ? `${faInt(proven)} با شواهد کافی` : 'هیچ‌کدام با شواهد کافی نیست'}` : 'موردی نیست';
      })()}</span></>}>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
          <p className="muted" style={{ margin: 0 }}>
            از واکنش واقعی فروش هر کالا به قیمت (همان مدل تخفیف، برعکس) و با قیمت خرید امروز حساب می‌شود. اگر تخفیف‌ها فروش را بیشتر نکرده‌اند،
            این ثابت نمی‌کند گران‌تر کردن بی‌هزینه است؛ پس اول فقط ۵٪ آزمایشی پیشنهاد می‌شود و نتیجه‌اش در جدول پایین سنجیده می‌شود. هرگز بالاتر از میانه
            قیمت رقبایی که ثبت کرده‌اید نیست. «بدترین حالت» سود هفتگی با حساس‌ترین برآورد بازه ۹۵٪ است؛ اگر در بدترین حالت سود ثابت نشود، «اثبات‌نشده» است و به‌عنوان پیشنهاد به شما داده
            نمی‌شود. قیمت هرگز خودکار عوض نمی‌شود.
          </p>
          {rises.length > 0 && (
            <div className="table-wrap"><table className="table-stack">
              <thead><tr><th scope="col">کالا</th><th scope="col">قیمت فعلی</th><th scope="col">پیشنهاد</th><th scope="col">سود خالص هفتگی بیشتر</th><th scope="col">بدترین حالت</th><th scope="col">پایه</th></tr></thead>
              <tbody>{rises.map((r) => (
                <tr key={r.product_id}>
                  <td>{r.product_name} <bdi dir="ltr" className="muted">{r.sku}</bdi>{r.reason === 'below_cost' && <> <span className="badge danger">زیر قیمت خرید</span></>}{r.reason === 'uncertain' && <> <span className="badge neutral">اثبات‌نشده</span></>}</td>
                  <td>{faToman(r.price)}</td>
                  <td>{r.proposed_price ? <>{faToman(r.proposed_price)} <span className="muted">(+{faDec(r.step_pct)}٪)</span></> : 'آزمایش +۵٪'}</td>
                  <td>{r.delta_np_per_week == null ? '—' : faTomanCompact(r.delta_np_per_week)}</td>
                  <td>{r.worst_case_np_per_week == null ? '—' : faTomanCompact(r.worst_case_np_per_week)}</td>
                  <td className="muted">{r.source === 'product' ? 'فروش همین کالا' : r.source === 'category' ? 'فروش دسته' : 'بدون سنجش'}{r.competitor_median ? ` · میانه رقبا ${faTomanCompact(r.competitor_median)}` : ''}</td>
                </tr>
              ))}</tbody>
            </table></div>
          )}
        </div></div>
      </Details>

      {owner && (
        <Details id="pchg-h" title="نتیجه تغییر قیمت‌ها" extra={<><span className="muted">۲۸ روز پیش و پس از هر تغییر، در برابر بقیه کالاها</span></>}>
          {changes.length === 0 ? <p className="notice">هنوز تغییر قیمتی که ۲۸ روز از آن گذشته باشد ثبت نشده است.</p> : (
            <div className="card"><div className="table-wrap"><table className="table-stack">
              <thead><tr><th scope="col">کالا</th><th scope="col">تغییر</th><th scope="col">فروش روزانه (پیش ← پس)</th><th scope="col">اثر بر فروش جدا از روند فروشگاه</th><th scope="col">اثر بر سود روزانه</th><th scope="col">نتیجه</th></tr></thead>
              <tbody>{changes.map((c) => (
                <tr key={`${c.product_id}-${c.changed_at}`}>
                  <td>{c.product_name} <bdi dir="ltr" className="muted">{c.sku}</bdi></td>
                  <td>{faToman(c.old_price)} ← {faToman(c.new_price)}<div className="muted">{faDate(c.changed_at)}</div></td>
                  <td>{faDec(c.units_per_day_before)} ← {faDec(c.units_per_day_after)}</td>
                  <td>{c.units_effect_pct == null ? '—' : `${faDec(c.units_effect_pct)}٪`}</td>
                  <td>{faTomanCompact(c.profit_effect_per_day)}</td>
                  <td><span className={`badge ${c.verdict === 'more_profit' ? 'success' : c.verdict === 'less_profit' ? 'danger' : 'neutral'}`}>
                    {c.verdict === 'more_profit' ? 'سود بیشتر' : c.verdict === 'less_profit' ? 'سود کمتر' : 'فروش کم برای قضاوت'}</span></td>
                </tr>
              ))}</tbody>
            </table></div></div>
          )}
        </Details>
      )}

      <Details id="depth-h" title="چقدر تخفیف سود می‌دهد؟" extra={<><span className="muted">{faInt(pays)} کالا از {faInt(resp.length)} با تخفیف سود بیشتری می‌دهد</span></>}>
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th>کالا</th><th className="num">فروش هفتگی بی‌تخفیف</th><th>بر اساس</th><th className="num">تخفیف پیشنهادی</th>
            <th className="num">سود اضافه در هفته</th><th>نتیجه</th></tr></thead>
          <tbody>
            {resp.length === 0 && <tr><td colSpan={6} className="muted">هنوز فروشی در این بازه نیست.</td></tr>}
            {resp.map((r) => (
              <tr key={r.product_id}>
                <td className="wrap">
                  <div>{r.product_name}</div><div className="muted">{r.sku} · {faInt(r.weeks)} هفته فروش، {faInt(r.discounted_weeks)} هفته با تخفیف</div>
                  {r.evidence.depths.length > 0 && (
                    <details className="evidence"><summary>محاسبه هر عمق تخفیف</summary>
                      <ul>{r.evidence.depths.map((d) => (
                        <li key={d.depth_pct}>{faInt(d.depth_pct)}٪: حدود {faDec(d.units_per_week)} عدد در هفته، تغییر سود هفتگی {faTomanCompact(d.delta_net_profit_per_week)}</li>
                      ))}</ul>
                    </details>
                  )}
                </td>
                <td className="num">{faDec(r.base_weekly_units)}</td>
                <td>{SOURCE_FA[r.source]}</td>
                <td className="num">{r.recommended_depth_pct ? `${faInt(r.recommended_depth_pct)}٪` : '—'}</td>
                <td className="num">{r.delta_np_per_week ? faTomanCompact(r.delta_np_per_week) : '—'}</td>
                <td><span className={`badge ${VERDICT[r.verdict].tone}`}>{VERDICT[r.verdict].text}</span></td>
              </tr>
            ))}
          </tbody>
        </table></div></div>
        <p className="muted">
          برای هر کالا، فروش هفتگی در هفته‌های با تخفیف و بی‌تخفیف مقایسه می‌شود (اگر کالا هفته کافی ندارد، رفتار دسته‌بندی‌اش).
          چون تخفیف‌های گذشته تصادفی نبوده‌اند، محاسبه با حد پایین بازه اطمینان انجام می‌شود: فقط وقتی تخفیفی پیشنهاد می‌شود که حتی با محتاطانه‌ترین برآورد، سود خالص هفتگی بیشتر شود (هرگز زیر قیمت تمام‌شده و بیشتر از سقف تخفیف فروشگاه).
          «تخفیف سود را بالا نمی‌برد» یعنی شواهدی نیست که تخفیف فروش را آن‌قدر بالا ببرد که کاهش حاشیه را جبران کند.
        </p>
      </Details>

      <Details id="md-h" title="کالاهای راکد: تخفیف پله‌ای" extra={<><span className="muted">هزینه نگهداری: {hold == null ? <Link href="/settings#cost-h">وارد نشده</Link> : `${faDec(hold)}٪ در ماه`}</span></>}>
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th>کالا</th><th className="num">موجودی</th><th>برنامه</th><th className="num">فروش مورد انتظار</th><th className="num">سود اضافه</th><th>نتیجه</th></tr></thead>
          <tbody>
            {plans.length === 0 && <tr><td colSpan={6} className="muted">کالای راکدی نیست.</td></tr>}
            {plans.map((p) => (
              <tr key={p.product_id}>
                <td className="wrap"><div>{p.product_name}</div><div className="muted">{p.sku} · {SOURCE_FA[p.source]}</div></td>
                <td className="num">{faInt(p.on_hand)}</td>
                <td className="wrap">{p.stages.length === 0 ? '—' : (
                  <ol style={{ margin: 0, paddingInlineStart: 18 }}>{p.stages.map((s) => (
                    <li key={s.stage}>{faInt(s.days)} روز با {faInt(s.depth_pct)}٪ تخفیف: حدود {faDec(s.expected_units)} عدد، سود اضافه {faTomanCompact(s.delta_net_profit)}</li>
                  ))}</ol>
                )}</td>
                <td className="num">{faDec(p.expected_units)} از {faInt(p.on_hand)} ({faPct(p.on_hand ? p.expected_units / p.on_hand : 0)})</td>
                <td className="num">{p.expected_delta_np ? faTomanCompact(p.expected_delta_np) : '—'}</td>
                <td><span className={`badge ${PLAN[p.verdict].tone}`}>{PLAN[p.verdict].text}</span></td>
              </tr>
            ))}
          </tbody>
        </table></div></div>
        <p className="muted">
          هر پله دو هفته است و فقط وقتی برنامه‌ریزی می‌شود که سود خالص را نسبت به نگه داشتن قیمت بالا ببرد: حاشیه فروش‌های آن پله، به‌اضافه هزینه نگهداری که برای این کالاها تا پایان دوره ۱۲ هفته‌ای پرداخت نمی‌شود.
          اگر پله‌ای فروش کافی نیاورد، پله بعدی عمیق‌تر است. این فقط پیشنهاد است: هر تخفیف همچنان با تأیید شما در کمپین یا پیشنهادهای هوشمند اجرا می‌شود.
          {hold == null && ' هزینه نگهداری موجودی را در تنظیمات وارد کنید تا در محاسبه بیاید.'}
        </p>
      </Details>

      <Details id="ship-h" title="مرز ارسال رایگان" extra={<><span className="muted">{ship[0] ? `${faInt(ship[0].orders)} سفارش ۱۸۰ روز اخیر · ${faInt(ship[0].orders_paying_fee)} سفارش هزینه ارسال پرداخته · حاشیه ${faPct(ship[0].margin)}` : ''}</span></>}>
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th className="num">رایگان از</th><th className="num">بالای آن</th><th className="num">ارسال ازدست‌رفته در ماه</th>
            <th className="num">نزدیک</th><th className="num">حداقل همراهی</th><th className="num">اگر نیمی همراهی کنند</th><th>نتیجه</th></tr></thead>
          <tbody>
            {ship.length === 0 && <tr><td colSpan={7} className="muted">هنوز سفارشی در این بازه نیست.</td></tr>}
            {ship.map((r) => (
              <tr key={r.threshold}>
                <td className="num">{faToman(r.threshold)}</td>
                <td className="num">{faInt(r.orders_above)}</td>
                <td className="num">{faTomanCompact(r.fees_lost)}</td>
                <td className="num">{faInt(r.orders_near)}{r.avg_gap !== null && <div className="muted" style={{ fontSize: 12 }}>به‌طور میانگین {faTomanCompact(r.avg_gap)} کمتر</div>}</td>
                <td className="num">{r.breakeven_share === null || r.breakeven_share > 1 ? 'حتی همه کافی نیست' : `دست‌کم ${faPct(r.breakeven_share)}`}</td>
                <td className="num">{faTomanCompact(r.delta_at_50)}</td>
                <td><span className={`badge ${SHIP[r.verdict].tone}`}>{SHIP[r.verdict].text}</span></td>
              </tr>
            ))}
          </tbody>
        </table></div></div>
        <p className="muted">
          ارسال رایگان از یک مبلغ دو اثر دارد: سفارش‌هایی که همین الان بالای آن مبلغ‌اند دیگر هزینه ارسال نمی‌دهند (هزینه پیک را فروشگاه در هر حال
          می‌پردازد)، و بخشی از سفارش‌های نزدیک (تا ۲۰٪ پایین‌تر) کالای بیشتری برمی‌دارند تا به مرز برسند و حاشیه سود همان اضافه سود تازه است.
          چند نفر سبدشان را بالا می‌برند را پیش از آزمودن نمی‌شود دانست، پس عددی فرض نشده: «حداقل همراهی» سهمی از سفارش‌های نزدیک است که از آن
          به بعد سود می‌دهد؛ «اگر نیمی همراهی کنند» نتیجه ماهانه در آن حالت است.
          «شدنی» یعنی کافی است یک‌چهارم یا کمتر بالا ببرند. سفارش‌های تازه‌ای که ارسال رایگان می‌آورد حساب نشده است (سمت محتاطانه). اگر مرزی
          را امتحان کردید، چند هفته بعد همین جدول و میانگین سبد را با قبل مقایسه کنید.
        </p>
      </Details>
    </main>
  );
}
