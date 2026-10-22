import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import { getDiscountResponse, getMarkdownPlans, SOURCE_FA } from '@/modules/pricing';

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

/** How deep a discount pays per product, and a staged markdown for dead stock (migration 0080, GR-06). */
export default async function PricingPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const { resp, plans } = await withTenant(claims, async (db) => ({ resp: await getDiscountResponse(db, asOf), plans: await getMarkdownPlans(db, asOf) }));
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
    </main>
  );
}
