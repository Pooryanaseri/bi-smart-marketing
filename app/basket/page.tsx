import Link from 'next/link';
import { Help } from '../help';
import { redirect } from 'next/navigation';
import { randomUUID } from 'node:crypto';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import { decideBundleAction, proposeBundleAction } from '../actions';
import {
  BUNDLE_STATUS_FA, getBundleCandidates, getBundleOffers, getBundlePerformance, getCategoryRules, getSignificantRules,
} from '@/modules/recommender/bundles';

export const dynamic = 'force-dynamic';

const pv = (x: number | string) => (Number(x) < 0.0001 ? 'کمتر از ۰٫۰۰۰۱' : faDec(Number(x).toFixed(4)));

/** Advanced market basket and bundles (PDF §7): significance, stability, availability; bundles priced under GR-06, decided by the owner (GR-07). */
export default async function BasketPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const owner = claims.seller_role === 'owner';
  const d = await withTenant(claims, async (db) => ({
    rules: await getSignificantRules(db, asOf), cats: await getCategoryRules(db, asOf), cands: await getBundleCandidates(db, asOf),
    offers: await getBundleOffers(db), perf: await getBundlePerformance(db, asOf),
    resp: (await db.query('SELECT * FROM public.category_discount_response($1::date)', [asOf])).rows as {
      category_id: string; category_name: string; weeks: number; discounted_weeks: number; avg_discount_pct: string;
      slope_lo: string; slope_hi: string; units_change_per_10pp: string; verdict: 'responsive' | 'unresponsive' | 'unknown' }[],
  }));
  // one row per unordered pair with at least the minimum co-purchases, strongest first
  const seen = new Set<string>();
  const pairs = d.rules.filter((r) => r.pair_count >= 2).filter((r) => {
    const k = [r.antecedent_product_id, r.consequent_product_id].sort().join();
    if (seen.has(k)) return false; seen.add(k); return true;
  }).sort((a, b) => Number(a.q_value) - Number(b.q_value) || Number(b.lift) - Number(a.lift)).slice(0, 15);
  const live = new Set(d.offers.filter((o) => ['proposed', 'approved'].includes(o.status)).map((o) => `${o.antecedent_product_id}|${o.consequent_product_id}`));
  const perf = new Map(d.perf.map((p) => [p.bundle_id, p]));
  const sig = d.rules.filter((r) => r.significant).length / 2;
  const tested = d.rules[0]?.evidence?.test?.match(/over (\d+) pairs/)?.[1];

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>سبد خرید و باندل</h1>
          <div className="muted">{faDate(asOf)} · پنجره {faInt(d.rules[0]?.evidence?.window_days ?? 180)} روز · فقط فاکتورهای معتبر</div>
        </div>
        <div className="topbar-actions"><Link href="/forecast" className="btn">پیش‌بینی فروش</Link><Link href="/" className="btn">داشبورد</Link></div>
      </header>

      <section className="section" aria-labelledby="sig-h">
        <div className="section-head"><h2 id="sig-h">کدام هم‌خریدها واقعی‌اند؟</h2><span><Help term="lift" /> <Help term="q" /></span>
          <span className="muted">{faInt(sig)} جفت معنادار از {tested ? faInt(Number(tested)) : '—'} جفت آزموده</span></div>
        <div className="card"><div className="table-wrap"><table>
          <thead><tr><th>جفت کالا</th><th className="num">هم‌خرید</th><th className="num">Lift</th><th className="num">بازه ۹۵٪</th><th className="num">احتمال تصادف (q)</th>
            <th className="num">Lift نیمه قدیم / جدید</th><th>نتیجه</th></tr></thead>
          <tbody>{pairs.length === 0 && <tr><td colSpan={7} className="muted">هنوز جفت کالایی با هم‌خرید کافی برای آزمون نیست.</td></tr>}{pairs.map((r) => (
            <tr key={`${r.antecedent_product_id}${r.consequent_product_id}`}>
              <td>{r.antecedent_name} + {r.consequent_name}</td><td className="num">{faInt(r.pair_count)}</td><td className="num">{faDec(r.lift)}</td>
              <td className="num">{faDec(r.lift_lo)} تا {faDec(r.lift_hi)}</td><td className="num">{pv(r.q_value)}</td>
              <td className="num">{faDec(r.lift_older)} / {faDec(r.lift_recent)}{r.stable ? '' : ' ⚠'}</td>
              <td>{r.significant ? <strong>معنادار</strong> : r.pair_count < 5 ? 'نمونه کم' : 'احتمالاً تصادفی'}</td>
            </tr>
          ))}</tbody>
        </table></div></div>
        <p className="muted">آزمون دقیق فیشر (یک‌طرفه)؛ q با تصحیح Benjamini-Hochberg روی همه جفت‌های آزموده، تا از بین ده‌ها جفت، تصادف به‌جای رابطه گرفته نشود. «معنادار» = دست‌کم ۵ هم‌خرید، q حداکثر ۰٫۰۵ و حد پایین بازه Lift بالای ۱. ⚠ یعنی رابطه در یکی از دو نیمه پنجره دیده نشده (ناپایدار). پیشنهاد فقط وقتی ساخته می‌شود که کالای دوم فعال و موجود باشد.</p>
      </section>

      <section className="section" aria-labelledby="cat-h">
        <div className="section-head"><h2 id="cat-h">هم‌خرید دسته‌ها</h2></div>
        <div className="card"><div className="table-wrap"><table>
          <thead><tr><th>دسته‌ها</th><th className="num">هم‌خرید</th><th className="num">Lift</th><th className="num">q</th><th>نتیجه</th></tr></thead>
          <tbody>{!d.cats.some((c) => c.antecedent_category_id < c.consequent_category_id) && <tr><td colSpan={5} className="muted">هنوز هم‌خرید دسته‌ای ثبت نشده است.</td></tr>}{d.cats.filter((c) => c.antecedent_category_id < c.consequent_category_id).map((c) => (
            <tr key={`${c.antecedent_category_id}${c.consequent_category_id}`}><td>{c.antecedent_name} + {c.consequent_name}</td>
              <td className="num">{faInt(c.pair_count)}</td><td className="num">{faDec(c.lift)}</td><td className="num">{pv(c.q_value)}</td>
              <td>{c.significant ? <strong>معنادار</strong> : '—'}</td></tr>
          ))}</tbody>
        </table></div></div>
      </section>

      <section className="section" aria-labelledby="resp-h">
        <div className="section-head"><h2 id="resp-h">واکنش فروش دسته‌ها به تخفیف</h2><span className="muted">۵۲ هفته اخیر · مشاهده‌ای، نه آزمایش</span></div>
        <div className="card"><div className="table-wrap"><table>
          <thead><tr><th>دسته</th><th className="num">هفته (با تخفیف)</th><th className="num">میانگین تخفیف</th><th className="num">تغییر فروش با ۱۰ واحد تخفیف بیشتر</th><th>نتیجه</th></tr></thead>
          <tbody>{d.resp.length === 0 && <tr><td colSpan={5} className="muted">هنوز فروش دسته‌بندی‌شده‌ای نیست.</td></tr>}
            {d.resp.map((r) => (
              <tr key={r.category_id}><td>{r.category_name}</td><td className="num">{faInt(r.weeks)} ({faInt(r.discounted_weeks)})</td>
                <td className="num">{faDec(r.avg_discount_pct)}٪</td>
                <td className="num">{r.units_change_per_10pp == null ? '—' : `${faDec(Number(r.units_change_per_10pp) * 100)}٪`}</td>
                <td>{r.verdict === 'unresponsive' ? <strong>تخفیف فروش را بالا نمی‌برد</strong> : r.verdict === 'responsive' ? 'تخفیف فروش را بالا می‌برد' : 'هنوز معلوم نیست'}</td></tr>
            ))}</tbody>
        </table></div></div>
        <p className="muted">برای هر دسته، رابطه فروش هفتگی با عمق تخفیف همان هفته با بازه اطمینان ۹۵٪ سنجیده می‌شود. چون تخفیف‌ها تصادفی نبوده‌اند، این عدد فقط برای خودداری از تخفیف به کار می‌رود: برای مشتریانی که دسته اصلی‌شان «تخفیف فروش را بالا نمی‌برد» است، پله تخفیف هدفمند پیشنهاد نمی‌شود؛ هیچ‌وقت برای تخفیف بزرگ‌تر استفاده نمی‌شود.</p>
      </section>

      <section className="section" aria-labelledby="cand-h">
        <div className="section-head"><h2 id="cand-h">باندل‌های پیشنهادی</h2><span className="muted">تخفیف روی کالای دوم</span></div>
        {d.cands.length === 0 ? <p className="notice">جفت معنادار و موجودی برای باندل نیست.</p> : d.cands.map((c) => (
          <div key={`${c.antecedent_product_id}${c.consequent_product_id}`} className="card" style={{ marginBlockEnd: 12 }}><div className="card-body">
            <div className="section-head"><h3>{c.antecedent_name} + {c.consequent_name}</h3>
              <span className="muted">احتمال خرید دومی همراه اولی {faPct(c.confidence)} · Lift {faDec(c.lift)}{c.consequent_dead_stock ? ' · کالای دوم راکد است' : ''}</span></div>
            <div className="table-wrap"><table>
              <thead><tr><th className="num">تخفیف</th><th className="num">مبلغ تخفیف</th><th className="num">افزایش لازم برای سود (نقطه سربه‌سر)</th><th className="num">سود خالص افزایشی هر سفارش اول با سقف {faDec(Number(c.uplift_cap) * 100)} واحد درصد</th></tr></thead>
              <tbody>{c.ladder.map((s: { discount_pct: number; discount_toman: number; breakeven_uplift_pp: number | null; delta_net_profit_per_a_order_at_cap: number; profitable_at_cap: boolean }) => (
                <tr key={s.discount_pct}><td className="num">{faInt(s.discount_pct)}٪</td><td className="num">{faTomanCompact(s.discount_toman)}</td>
                  <td className="num">{s.breakeven_uplift_pp == null ? 'هرگز (تخفیف بیش از سود)' : `${faDec(s.breakeven_uplift_pp)} واحد درصد`}</td>
                  <td className="num">{s.profitable_at_cap ? faTomanCompact(s.delta_net_profit_per_a_order_at_cap) : `زیان ${faTomanCompact(Math.abs(s.delta_net_profit_per_a_order_at_cap))}`}</td></tr>
              ))}</tbody>
            </table></div>
            <p>{c.recommendation === 'discount_bundle'
              ? `پیشنهاد: ارزان‌ترین تخفیف سودآور، ${faInt(c.recommended_discount_pct)}٪. فقط اگر باندل خرید کالای دوم را دست‌کم ${faDec(c.ladder.find((s: { discount_pct: number }) => Number(s.discount_pct) === Number(c.recommended_discount_pct))?.breakeven_uplift_pp)} واحد درصد بالا ببرد سود دارد؛ این افزایش هنوز اندازه‌گیری نشده و سقف مجاز فرض است، نه وعده.`
              : 'پیشنهاد: دو کالا را کنار هم نمایش بده، بدون تخفیف؛ هیچ تخفیفی با سقف افزایش اثبات‌نشده سودآور نیست.'}</p>
            {live.has(`${c.antecedent_product_id}|${c.consequent_product_id}`) ? <p className="muted">برای این جفت پیشنهاد فعال ثبت شده است.</p> : (
              <form action={proposeBundleAction} className="inline-form">
                <input type="hidden" name="antecedent" value={c.antecedent_product_id} />
                <input type="hidden" name="consequent" value={c.consequent_product_id} />
                <input type="hidden" name="key" value={randomUUID()} />
                <select name="discountPct" defaultValue={String(Number(c.recommended_discount_pct))} aria-label="تخفیف">
                  <option value="0">بدون تخفیف (نمایش کنار هم)</option>
                  {c.ladder.filter((s: { profitable_at_cap: boolean }) => s.profitable_at_cap).map((s: { discount_pct: number }) => (
                    <option key={s.discount_pct} value={String(Number(s.discount_pct))}>{faInt(s.discount_pct)}٪</option>))}
                </select>
                <button type="submit" className="btn">پیشنهاد به مالک</button>
              </form>
            )}
          </div></div>
        ))}
      </section>

      <section className="section" aria-labelledby="offers-h">
        <div className="section-head"><h2 id="offers-h">باندل‌های ثبت‌شده</h2></div>
        {d.offers.length === 0 ? <p className="notice">هنوز باندلی ثبت نشده است.</p> : (
          <div className="card"><div className="table-wrap"><table>
            <thead><tr><th>باندل</th><th className="num">تخفیف</th><th>وضعیت</th><th>اثر (قبل ← بعد)</th><th>اقدام</th></tr></thead>
            <tbody>{d.offers.map((o) => {
              const p = perf.get(o.id);
              return (
                <tr key={o.id}><td>{o.antecedent_name} + {o.consequent_name}</td><td className="num">{faInt(o.discount_pct)}٪</td>
                  <td>{BUNDLE_STATUS_FA[o.status] ?? o.status}{o.decision_note ? ` · ${o.decision_note}` : ''}</td>
                  <td>{p && p.rate_after != null ? `${p.rate_before == null ? '—' : faPct(p.rate_before)} ← ${faPct(p.rate_after)} (${faInt(p.a_orders_after)} سفارش)` : '—'}</td>
                  <td>{owner && o.status === 'proposed' && (
                    <form action={decideBundleAction} className="inline-form">
                      <input type="hidden" name="bundleId" value={o.id} />
                      <input name="note" placeholder="دلیل (برای رد لازم)" aria-label="دلیل" />
                      <button type="submit" name="decision" value="approve" className="btn btn-primary">تأیید</button>
                      <button type="submit" name="decision" value="reject" className="btn">رد</button>
                    </form>)}
                    {owner && o.status === 'approved' && (
                      <form action={decideBundleAction} className="inline-form">
                        <input type="hidden" name="bundleId" value={o.id} />
                        <input name="note" placeholder="دلیل پایان" aria-label="دلیل پایان" required />
                        <button type="submit" name="decision" value="retire" className="btn">پایان</button>
                      </form>)}
                    {!owner && o.status === 'proposed' && <span className="muted">در انتظار مالک</span>}
                  </td></tr>
              );
            })}</tbody>
          </table></div></div>
        )}
        <p className="muted">اثر = سهم سفارش‌های کالای اول که کالای دوم هم داشتند، بعد از تأیید در برابر همان مدت پیش از آن. مقایسه قبل و بعد است، نه اثر افزایشی (گروه کنترل ندارد) و فصل و کمپین‌ها هم آن را جابه‌جا می‌کنند.</p>
      </section>
    </main>
  );
}
