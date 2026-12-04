import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims, seesOwnerViews } from '@/lib/auth';
import { analyticsAsOf } from '@/lib/as-of';
import { withTenant } from '@/lib/db';
import { faInt, faDate } from '@/lib/format';
import { toman } from '@/lib/explain.mjs';
import { toLatinDigits } from '@/lib/digits.mjs';
import { choosePortfolio } from '@/lib/goal-portfolio.mjs';
import { revenuePath, revenueScenarios } from '@/lib/revenue-path.mjs';
import { getActiveGoal, getGoalPlan } from '@/modules/goals';
import { getContactSales } from '@/modules/goals/contact-sales';
import { getDecisionInputs } from '@/modules/goals/decision-review';
import { SuggestionRow } from '../../suggestions-section';
import { getPendingSuggestionDetails } from '@/modules/suggestions';
import { getHoldoutEffect } from '@/modules/uplift';

export const dynamic = 'force-dynamic';
const groups: Record<string,string> = {none:'بدون تماس ثبت‌شده در پنجره بررسی',personal:'پس از یک تماس شخصی',campaign:'پس از یک کمپین',overlap:'پس از چند اقدام؛ سهم هر اقدام نامشخص'};
function limit(value: string | string[] | undefined, fallback: number, max: number) {
  if (Array.isArray(value)) return 0;
  if (!value?.trim()) return fallback;
  const raw = toLatinDigits(value.trim()).replace(/[٬,]/g,'');
  return /^\d+$/.test(raw) && Number.isSafeInteger(Number(raw)) ? Math.min(Number(raw),max) : 0;
}

export default async function Decisions({searchParams}: {searchParams: Promise<Record<string,string|string[]|undefined>>}) {
  const claims = await getSessionClaims();
  if (!claims || !seesOwnerViews(claims)) redirect('/');
  const asOf = analyticsAsOf(), query = await searchParams;
  const {goal, path, inputs, ledger, effect, details, gap, scenario} = await withTenant(claims, async db => {
    const h = Number(query.h);
    const goal = [3,6,12].includes(h) ? (await getGoalPlan(db,asOf,[h]))[0] : await getActiveGoal(db,asOf);
    const path = revenuePath(goal.revenue, goal.days_elapsed, goal.days_total);
    const scenario = revenueScenarios(goal.revenue,goal.days_elapsed,goal.days_total);
    const gap = scenario?.recent.gap ?? path?.remaining ?? 0;
    const inputs = await getDecisionInputs(db,gap);
    const ledger = await getContactSales(db,goal.month_start,asOf);
    const effect = await getHoldoutEffect(db,asOf,30);
    const details = await getPendingSuggestionDetails(db,inputs.offers.map(o=>o.id));
    return {goal,path,inputs,ledger,effect,details,gap,scenario};
  });
  const minutes = limit(query.minutes, inputs.minutes ?? 24, 1440);
  const review = Math.max(1,limit(query.review,2,1440));
  const budget = Math.min(inputs.remaining ?? Infinity,limit(query.cash,Infinity,1e13));
  const margin = limit(query.margin,0,100);
  const selected = choosePortfolio(inputs.offers,{gap,capacity:Math.floor(minutes/review),budget,minMargin:margin});
  return <main className="shell">
    <header className="topbar"><h1>انتخاب اقدام و سنجش نتیجه</h1><Link className="btn" href="/goal">هدف درآمد و سود</Link></header>
    <section className="card card-body"><h2>پیشنهادهای قابل بررسی امروز</h2>
      <p>{path?.remaining ? `برای هدف فروش دوره ${toman(path.remaining)} مانده است. ${scenario ? 'در سناریوی تداوم سرعت هفته قبل کسری پایان دوره '+toman(gap)+' است؛ انتخاب به پوشش این کسری اولویت می‌دهد.' : 'برای مقایسه سرعت داده کافی نیست؛ مانده هدف دوره مبنای انتخاب است.'} پس از پوشش فاصله، اولویت با سود برآوردی است.` : 'برای انتخاب بین پیشنهادها، سود برآوردی ملاک است؛ کسری درآمد فعالی برای دوره ثبت نشده است.'}</p>
      <form className="inline-form" method="get">
        <input type="hidden" name="h" value={goal.horizon}/>
        <label>وقت امروز (دقیقه)<input name="minutes" inputMode="numeric" defaultValue={minutes}/></label>
        <label>وقت بررسی هر پیشنهاد (دقیقه)<input name="review" inputMode="numeric" defaultValue={review}/></label>
        <label>سقف هزینه این سناریو (تومان)<input name="cash" inputMode="numeric" defaultValue={Number.isFinite(budget)?budget:''} placeholder="اختیاری"/></label>
        <label>حداقل حاشیه سود برآوردی (درصد)<input name="margin" inputMode="numeric" defaultValue={margin}/></label>
        <button className="btn" type="submit">مقایسه ترکیب‌ها</button>
      </form>
      <p>تا ۱۲ پیشنهاد در انتظار تأیید بررسی می‌شود. برای هر مشتری حداکثر یک اقدام و برای هر پیشنهاد کالایی یک واحد از موجودی منظور می‌شود. سقف هزینه از بودجه باقیمانده بازاریابی بیشتر نمی‌شود. زمان بررسی هر پیشنهاد فرض سناریو است. زمان خرید مشتری قطعی نیست و این برآوردها در فروش محقق‌شده دوره ثبت نمی‌شوند.</p>
      {selected.ids.length ? <><ul>{inputs.offers.filter(o=>selected.ids.includes(o.id)).map(o=><li key={o.id}>{o.title} · درآمد برآوردی {toman(o.revenue)} · هزینه برآوردی {toman(o.cost)}</li>)}</ul>
        <p>جمع برآوردها برای {faInt(selected.ids.length)} اقدام: درآمد {toman(selected.revenue)}، سود {toman(selected.profit)} و هزینه {toman(selected.cost)}.</p>
        <div className="table-wrap"><table className="sugg-table table-stack"><thead><tr><th>پیشنهاد</th><th>مشتری یا کالا</th><th>کانال و مشوق</th><th>سود برآوردی</th><th>تصمیم مالک</th><th>شواهد</th></tr></thead>
          <tbody>{details.filter(s=>selected.ids.includes(s.id)).map(s=><SuggestionRow key={s.id} s={s} canDecide={claims.seller_role==='owner'}/>)}</tbody></table></div></> : <p>هیچ ترکیب واجد شرایطی با این محدودیت‌ها پیدا نشد.</p>}
    </section>
    <section className="card card-body"><h2>فروش ثبت‌شده و اثر بازاریابی</h2>
      <p>از {faDate(goal.month_start)} تا {faDate(asOf)} هر فاکتور معتبر یک بار شمرده شده است. تماس شخصی در ۱۴ روز پیش از خرید و پیام ارسال‌شده در پنجره همان کمپین بررسی می‌شوند. خرید پس از تماس می‌تواند به دلایل دیگری هم رخ دهد.</p>
      <table><thead><tr><th>سابقه تماس پیش از فروش</th><th>فاکتور</th><th>درآمد ثبت‌شده</th></tr></thead><tbody>{ledger.map(row=><tr key={row.kind}><td>{groups[row.kind]}</td><td>{faInt(row.invoices)}</td><td>{toman(row.revenue)}</td></tr>)}</tbody></table>
      {!ledger.length && <p>در این دوره فاکتور تکمیل‌شده‌ای ثبت نشده است.</p>}
      <p>{effect.status==='measured' && effect.total_incremental_net!=null ? `سود اضافه برآوردشده با گروه مقایسه در ارزیابی ۳۰ روزه: ${toman(effect.total_incremental_net)}.` : 'برای برآورد سود اضافه در ارزیابی ۳۰ روزه هنوز نتیجه قابل گزارش از گروه مقایسه وجود ندارد.'} <Link href="/uplift">مشاهده مبنای مقایسه</Link></p>
    </section>
  </main>;
}
