import Link from 'next/link';
import { Suspense } from 'react';
import { Details, Finding, Findings } from '../finding';
import { Help } from '../help';
import { redirect } from 'next/navigation';
import { randomUUID } from 'node:crypto';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import { decideBundleAction, proposeBundleAction } from '../actions';
import {
  BUNDLE_STATUS_FA, getBundleCandidates, getBundleOffers, getBundlePerformance, getBasketPairs, getCategoryRules,
} from '@/modules/recommender/bundles';

export const dynamic = 'force-dynamic';

const pv = (x: number | string) => (Number(x) < 0.0001 ? 'کمتر از ۰٫۰۰۰۱' : faDec(Number(x).toFixed(4)));

/** Advanced market basket and bundles (PDF §7): significance, stability, availability; bundles priced under GR-06, decided by the owner (GR-07). */
export default async function BasketPage() {
  const claims = await getSessionClaims('/basket');
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const owner = claims.seller_role === 'owner';
  // the statistics (all pairs, significance, bundles) are the slow part when no nightly copy exists: started first, on
  // their own connection, and streamed into their three sections; the rest of the page is on screen meanwhile
  // (the pairs and the bundle candidates on two connections at the same time: the slower of the two, not their sum)
  const heavy = Promise.all([withTenant(claims, (db) => getBasketPairs(db, asOf)), withTenant(claims, (db) => getBundleCandidates(db, asOf))])
    .then(([basket, cands]) => ({ basket, cands }));
  heavy.catch(() => undefined);                                  // awaited (and its error shown) by the sections below
  const d = await withTenant(claims, async (db) => ({
    cats: await getCategoryRules(db, asOf), offers: await getBundleOffers(db), perf: await getBundlePerformance(db, asOf),
    windowDays: Number((await db.query(`SELECT coalesce((SELECT s.mb_window_days FROM public.analytics_settings s), 180) AS w`)).rows[0].w),
    resp: (await db.query('SELECT * FROM public.category_discount_response($1::date)', [asOf])).rows as Resp[],
  }));
  const live = new Set(d.offers.filter((o) => ['proposed', 'approved'].includes(o.status)).map((o) => `${o.antecedent_product_id}|${o.consequent_product_id}`));
  const perf = new Map(d.perf.map((p) => [p.bundle_id, p]));
  const noDiscountCats = d.resp.filter((r) => r.verdict === 'unresponsive');
  const waiting = (id: string, title: string) => (
    <Details id={id} title={title} open><p className="muted" role="status">در حال سنجیدن هم‌خریدها… (بار اول هر روز چند ثانیه طول می‌کشد)</p></Details>
  );

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>سبد خرید و بسته</h1>
          <div className="muted">{faDate(asOf)} · پنجره {faInt(d.windowDays)} روز · فقط فاکتورهای معتبر</div>
        </div>
        <div className="topbar-actions"><Link href="/forecast" className="btn">پیش‌بینی فروش</Link></div>
      </header>

      <Suspense fallback={<p className="muted" role="status">در حال سنجیدن هم‌خریدها…</p>}>
        <BasketFindings heavy={heavy} noDiscountCats={noDiscountCats} />
      </Suspense>

      <Suspense fallback={waiting('sig-h', 'کدام هم‌خریدها واقعی‌اند؟')}>
        <SignificanceSection heavy={heavy} />
      </Suspense>

      <Details id="cat-h" title="هم‌خرید دسته‌ها">
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th>دسته‌ها</th><th className="num">هم‌خرید</th><th className="num">ضریب هم‌خرید</th><th className="num">q</th><th>نتیجه</th></tr></thead>
          <tbody>{!d.cats.some((c) => c.antecedent_category_id < c.consequent_category_id) && <tr><td colSpan={5} className="muted">هنوز هم‌خرید دسته‌ای ثبت نشده است.</td></tr>}{d.cats.filter((c) => c.antecedent_category_id < c.consequent_category_id).map((c) => (
            <tr key={`${c.antecedent_category_id}${c.consequent_category_id}`}><td>{c.antecedent_name} + {c.consequent_name}</td>
              <td className="num">{faInt(c.pair_count)}</td><td className="num">{faDec(c.lift)}</td><td className="num">{pv(c.q_value)}</td>
              <td>{c.significant ? <strong>معنادار</strong> : '—'}</td></tr>
          ))}</tbody>
        </table></div></div>
      </Details>

      <Details id="resp-h" title="واکنش فروش دسته‌ها به تخفیف" extra={<><span className="muted">۵۲ هفته اخیر · مشاهده‌ای، نه آزمایش</span></>}>
        <div className="card"><div className="table-wrap"><table className="table-stack">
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
      </Details>

      <Suspense fallback={waiting('cand-h', 'بسته‌های پیشنهادی')}>
        <CandidatesSection heavy={heavy} live={live} />
      </Suspense>

      <Details id="offers-h" title="بسته‌های ثبت‌شده">
        {d.offers.length === 0 ? <p className="notice">هنوز بسته‌ای ثبت نشده است.</p> : (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>بسته</th><th className="num">تخفیف</th><th>وضعیت</th><th>اثر (قبل ← بعد)</th><th>اقدام</th></tr></thead>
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
        <p className="muted">اثر = سهم سفارش‌های کالای اول که کالای دوم هم داشتند، بعد از تأیید در برابر همان مدت پیش از آن. مقایسه قبل و بعد است، نه اثر واقعی (گروه مقایسه ندارد) و فصل و کمپین‌ها هم آن را جابه‌جا می‌کنند.</p>
      </Details>
    </main>
  );
}

type Resp = {
  category_id: string; category_name: string; weeks: number; discounted_weeks: number; avg_discount_pct: string;
  slope_lo: string; slope_hi: string; units_change_per_10pp: string; verdict: 'responsive' | 'unresponsive' | 'unknown' };
type Heavy = Promise<{ basket: Awaited<ReturnType<typeof getBasketPairs>>; cands: Awaited<ReturnType<typeof getBundleCandidates>> }>;

/** What the significant pairs mean for the shop (and which categories a discount does not move). */
async function BasketFindings({ heavy, noDiscountCats }: { heavy: Heavy; noDiscountCats: Resp[] }) {
  const { basket } = await heavy;
  // only pairs that pass the test (5+ together, q ≤ 0.05, lower bound of lift above 1) and hold in both halves of the window
  const real = basket.pairs.filter((r) => r.significant && r.stable).sort((a, b) => b.pair_count - a.pair_count).slice(0, 3);
  return (
  <Findings id="find-h" empty="هنوز هم‌خریدی که تصادفی نباشد دیده نشده است.">
    {[
      ...real.map((r) => (
        <Finding key={`${r.antecedent_product_id}${r.consequent_product_id}`} tone="good" title={`${r.antecedent_name} و ${r.consequent_name} با هم خریده می‌شوند`}
          data={`${faInt(r.pair_count)} بار در یک سبد · ${faDec(r.lift)} برابر بیشتر از حالت تصادفی`}
          analysis="آزمون آماری نشان می‌دهد تصادفی نیست و در هر دو نیمه دوره دیده شده است."
          action={`${r.consequent_name} را کنار ${r.antecedent_name} بچینید؛ پیشنهاد به خریداران ${r.antecedent_name} خودکار ساخته می‌شود`} />
      )),
      noDiscountCats.length > 0 && (
        <Finding key="cats" tone="warn" title="تخفیف فروش این دسته‌ها را بالا نمی‌برد"
          data={noDiscountCats.map((c) => c.category_name).join('، ')}
          analysis="در ۵۲ هفته اخیر، هفته‌های با تخفیف بیشتر فروش بیشتری نداشتند."
          action="به این دسته‌ها تخفیف ندهید؛ پیشنهادهای تخفیف خودکار هم برایشان ساخته نمی‌شود" />
      ),
    ]}
  </Findings>
  );
}

/** The strongest unordered pairs with their test (one row per pair with 2+ co-purchases, strongest first). */
async function SignificanceSection({ heavy }: { heavy: Heavy }) {
  const { basket } = await heavy;
  const pairs = basket.pairs;
  const sig = basket.significant;
  const tested = basket.evidence?.test?.match(/over (\d+) pairs/)?.[1];
  return (
  <Details id="sig-h" title="کدام هم‌خریدها واقعی‌اند؟" extra={<><span><Help term="lift" /> <Help term="q" /></span>
      <span className="muted">{faInt(sig)} جفت معنادار از {tested ? faInt(Number(tested)) : '—'} جفت آزموده</span></>}>
    <div className="card"><div className="table-wrap"><table className="table-stack">
      <thead><tr><th>جفت کالا</th><th className="num">هم‌خرید</th><th className="num">ضریب هم‌خرید</th><th className="num">بازه ۹۵٪</th><th className="num">احتمال تصادف (q)</th>
        <th className="num">ضریب هم‌خرید: نیمه قدیم / جدید</th><th>نتیجه</th></tr></thead>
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
  </Details>
  );
}

/** Bundles priced under GR-06, proposed to the owner (GR-07). */
async function CandidatesSection({ heavy, live }: { heavy: Heavy; live: Set<string> }) {
  const d = await heavy;
  return (
  <Details id="cand-h" title="بسته‌های پیشنهادی" extra={<><span className="muted">تخفیف روی کالای دوم</span></>}>
    {d.cands.length === 0 ? <p className="notice">جفت معنادار و موجودی برای بسته نیست.</p> : d.cands.map((c) => (
      <div key={`${c.antecedent_product_id}${c.consequent_product_id}`} className="card" style={{ marginBlockEnd: 12 }}><div className="card-body">
        <div className="section-head"><h3>{c.antecedent_name} + {c.consequent_name}</h3>
          <span className="muted">احتمال خرید دومی همراه اولی {faPct(c.confidence)} · ضریب هم‌خرید {faDec(c.lift)}{c.consequent_dead_stock ? ' · کالای دوم راکد است' : ''}</span></div>
        <div className="table-wrap"><table className="table-stack">
          <thead><tr><th className="num">تخفیف</th><th className="num">مبلغ تخفیف</th><th className="num">افزایش لازم برای سود (نقطه سربه‌سر)</th><th className="num">سود اضافه هر سفارش اول با سقف {faDec(Number(c.uplift_cap) * 100)} واحد درصد</th></tr></thead>
          <tbody>{c.ladder.map((s: { discount_pct: number; discount_toman: number; breakeven_uplift_pp: number | null; delta_net_profit_per_a_order_at_cap: number; profitable_at_cap: boolean }) => (
            <tr key={s.discount_pct}><td className="num">{faInt(s.discount_pct)}٪</td><td className="num">{faTomanCompact(s.discount_toman)}</td>
              <td className="num">{s.breakeven_uplift_pp == null ? 'هرگز (تخفیف بیش از سود)' : `${faDec(s.breakeven_uplift_pp)} واحد درصد`}</td>
              <td className="num">{s.profitable_at_cap ? faTomanCompact(s.delta_net_profit_per_a_order_at_cap) : `زیان ${faTomanCompact(Math.abs(s.delta_net_profit_per_a_order_at_cap))}`}</td></tr>
          ))}</tbody>
        </table></div>
        <p>{c.recommendation === 'discount_bundle'
          ? `پیشنهاد: ارزان‌ترین تخفیف سودآور، ${faInt(c.recommended_discount_pct)}٪. فقط اگر بسته خرید کالای دوم را دست‌کم ${faDec(c.ladder.find((s: { discount_pct: number }) => Number(s.discount_pct) === Number(c.recommended_discount_pct))?.breakeven_uplift_pp)} واحد درصد بالا ببرد سود دارد؛ این افزایش هنوز اندازه‌گیری نشده و سقف مجاز فرض است، نه وعده.`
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
  </Details>
  );
}
