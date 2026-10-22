import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faToman, faTomanCompact } from '@/lib/format';
import { getDiscountResponse, getFreeShipping, getMarkdownPlans, SOURCE_FA, type FreeShippingRow } from '@/modules/pricing';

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
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const { resp, plans, ship } = await withTenant(claims, async (db) => ({
    resp: await getDiscountResponse(db, asOf), plans: await getMarkdownPlans(db, asOf), ship: await getFreeShipping(db, asOf),
  }));
  const pays = resp.filter((r) => r.verdict === 'discount_pays').length;
  const hold = plans[0]?.evidence.holding_cost_pct_month ?? null;

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>قیمت و تخفیف</h1>
          <div className="muted">{faDate(asOf)} · فروش ۳۶۵ روز گذشته · فقط فاکتورهای معتبر</div>
        </div>
        <div className="topbar-actions"><Link href="/basket" className="btn">سبد خرید</Link><Link href="/" className="btn">داشبورد</Link></div>
      </header>

      <section className="section" aria-labelledby="depth-h">
        <div className="section-head"><h2 id="depth-h">چقدر تخفیف سود می‌دهد؟</h2>
          <span className="muted">{faInt(pays)} کالا از {faInt(resp.length)} با تخفیف سود بیشتری می‌دهد</span></div>
        <div className="card"><div className="table-wrap"><table>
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
      </section>

      <section className="section" aria-labelledby="md-h">
        <div className="section-head"><h2 id="md-h">کالاهای راکد: تخفیف پله‌ای</h2>
          <span className="muted">هزینه نگهداری: {hold == null ? <Link href="/settings#cost-h">وارد نشده</Link> : `${faDec(hold)}٪ در ماه`}</span></div>
        <div className="card"><div className="table-wrap"><table>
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
      </section>

      <section className="section" aria-labelledby="ship-h">
        <div className="section-head"><h2 id="ship-h">آستانه ارسال رایگان</h2>
          <span className="muted">{ship[0] ? `${faInt(ship[0].orders)} سفارش ۱۸۰ روز اخیر · ${faInt(ship[0].orders_paying_fee)} سفارش هزینه ارسال پرداخته · حاشیه ${faPct(ship[0].margin)}` : ''}</span></div>
        <div className="card"><div className="table-wrap"><table>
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
          می‌پردازد)، و بخشی از سفارش‌های نزدیک (تا ۲۰٪ پایین‌تر) کالای بیشتری برمی‌دارند تا به آستانه برسند و حاشیه سود همان اضافه سود تازه است.
          چند نفر سبدشان را بالا می‌برند را پیش از آزمودن نمی‌شود دانست، پس عددی فرض نشده: «حداقل همراهی» سهمی از سفارش‌های نزدیک است که از آن
          به بعد سود می‌دهد؛ «اگر نیمی همراهی کنند» نتیجه ماهانه در آن حالت است.
          «شدنی» یعنی کافی است یک‌چهارم یا کمتر بالا ببرند. سفارش‌های تازه‌ای که ارسال رایگان می‌آورد حساب نشده است (سمت محتاطانه). اگر آستانه‌ای
          را امتحان کردید، چند هفته بعد همین جدول و میانگین سبد را با قبل مقایسه کنید.
        </p>
      </section>
    </main>
  );
}
