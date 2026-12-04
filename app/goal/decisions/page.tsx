import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims, seesOwnerViews } from '@/lib/auth';
import { analyticsAsOf } from '@/lib/as-of';
import { withTenant } from '@/lib/db';
import { faInt, faDate } from '@/lib/format';
import { toman } from '@/lib/explain.mjs';
import { toLatinDigits } from '@/lib/digits.mjs';
import { getGoalRestock } from '@/modules/goals/restock';
import { choosePortfolio } from '@/lib/goal-portfolio.mjs';
import { getActiveGoal, getGoalPlan } from '@/modules/goals';
import { getContactSales } from '@/modules/goals/contact-sales';
import { goalDecisionContext } from '@/modules/goals/decision-review';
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
  const purchase = limit(query.purchase,0,1e13);
  const cash = limit(query.cash,Infinity,1e13);
  const margin = limit(query.margin,0,100);
  const {goal, path, inputs, ledger, effect, details, gap, scenario, restock} = await withTenant(claims, async db => {
    const h = Number(query.h);
    const goal = [3,6,12].includes(h) ? (await getGoalPlan(db,asOf,[h]))[0] : await getActiveGoal(db,asOf);
    const {path,scenario,gap,inputs} = await goalDecisionContext(db,goal,cash,margin);
    const ledger = await getContactSales(db,goal.month_start,asOf);
    const effect = await getHoldoutEffect(db,asOf,30);
    const details = await getPendingSuggestionDetails(db,inputs.offers.map(o=>o.id));
    const restock = await getGoalRestock(db,asOf,purchase,gap,goal.days_total-goal.days_elapsed);
    return {goal,path,inputs,ledger,effect,details,gap,scenario,restock};
  });
  const minutes = limit(query.minutes, inputs.minutes ?? 24, 1440);
  const review = Math.max(1,limit(query.review,2,1440));
  const budget = inputs.budget;
  const selected = choosePortfolio(inputs.offers,{gap,capacity:Math.floor(minutes/review),budget,minMargin:margin});
  return <main className="shell">
    <header className="topbar"><h1>انتخاب اقدام و سنجش نتیجه</h1><Link className="btn" href="/goal">هدف درآمد و سود</Link></header>
    <section className="card card-body"><h2>پیشنهادهای قابل بررسی امروز</h2>
      <p>{path?.remaining ? `برای هدف فروش دوره ${toman(path.remaining)} مانده است. ${scenario ? 'در سناریوی تداوم سرعت هفته قبل کسری پایان دوره '+toman(gap)+' است؛ انتخاب به پوشش این کسری اولویت می‌دهد.' : 'برای مقایسه سرعت داده کافی نیست؛ مانده هدف دوره مبنای انتخاب است.'} پس از پوشش فاصله، اولویت با سود برآوردی است.` : 'برای انتخاب بین پیشنهادها، سود برآوردی ملاک است؛ کسری درآمد فعالی برای دوره ثبت نشده است.'}</p>
      <form className="inline-form" method="get">
        <input type="hidden" name="h" value={goal.horizon}/>
        {purchase>0 && <input type="hidden" name="purchase" value={purchase}/>}
        <label>وقت امروز (دقیقه)<input name="minutes" inputMode="numeric" defaultValue={minutes}/></label>
        <label>وقت بررسی هر پیشنهاد (دقیقه)<input name="review" inputMode="numeric" defaultValue={review}/></label>
        <label>سقف هزینه این سناریو (تومان)<input name="cash" inputMode="numeric" defaultValue={Number.isFinite(budget)?budget:''} placeholder="اختیاری"/></label>
        <label>حداقل حاشیه سود برآوردی (درصد)<input name="margin" inputMode="numeric" defaultValue={margin}/></label>
        <button className="btn" type="submit">مقایسه ترکیب‌ها</button>
      </form>
      <p>۱۲ پیشنهاد برتر و بهترین پیشنهاد هر یک از حداکثر ۱۲ مشتری اول با هم بررسی می‌شوند. برای هر مشتری حداکثر یک اقدام و برای هر پیشنهاد کالایی یک واحد از موجودی منظور می‌شود. سقف هزینه از بودجه باقیمانده بازاریابی بیشتر نمی‌شود. زمان بررسی هر پیشنهاد فرض سناریو است. زمان خرید مشتری قطعی نیست و این برآوردها در فروش محقق‌شده دوره ثبت نمی‌شوند.</p>
      {selected.ids.length ? <><ul>{inputs.offers.filter(o=>selected.ids.includes(o.id)).map(o=><li key={o.id}>{o.title} · درآمد برآوردی {toman(o.revenue)} · هزینه برآوردی {toman(o.cost)}</li>)}</ul>
        <p>جمع برآوردها برای {faInt(selected.ids.length)} اقدام: درآمد {toman(selected.revenue)}، سود {toman(selected.profit)} و هزینه {toman(selected.cost)}.</p>
        <div className="table-wrap"><table className="sugg-table table-stack"><thead><tr><th>پیشنهاد</th><th>مشتری یا کالا</th><th>کانال و مشوق</th><th>سود برآوردی</th><th>تصمیم مالک</th><th>شواهد</th></tr></thead>
          <tbody>{details.filter(s=>selected.ids.includes(s.id)).map(s=><SuggestionRow key={s.id} s={s} canDecide={claims.seller_role==='owner'}/>)}</tbody></table></div></> : <p>هیچ ترکیب واجد شرایطی با این محدودیت‌ها پیدا نشد.</p>}
    </section>
    <section id="purchase-goal" className="card card-body"><h2>کدام کالا را زودتر سفارش بدهم؟</h2>
      <form method="get" action="#purchase-goal" className="inline-form">
        <input type="hidden" name="h" value={goal.horizon}/>
        {(['cash','margin','minutes','review'] as const).map(key=>typeof query[key]==='string' &&
          <input key={key} type="hidden" name={key} value={String(query[key])}/>)}
        <label>بودجه خرید کالا (تومان)<input name="purchase" inputMode="numeric" defaultValue={purchase||''}/></label>
        <button className="btn" type="submit">مقایسه گزینه‌های خرید</button>
      </form>
      {purchase>0 ? <>
        {restock.basket && <section><h3>سبد پیشنهادی با یک بودجه مشترک</h3>
          <ul>{restock.basket.items.map(item=><li key={item.id}>{item.name} · {faInt(item.units)} واحد</li>)}</ul>
          <p>هزینه کل {toman(restock.basket.cost)} · بودجه باقیمانده {toman(restock.basket.remaining)} · فروش احتمالی {toman(restock.basket.revenue)} · پوشش فاصله درآمد {toman(restock.basket.coverage)} · سود ناخالص احتمالی {toman(restock.basket.gross)}</p>
          <h4>اگر تقاضا {faInt(restock.basket.downside.demandDropPercent)}٪ کمتر شود</h4>
          <p>با خرید همین تعداد و قیمت فعلی، فروش احتمالی {toman(restock.basket.downside.revenue)}، پوشش فاصله درآمد {toman(restock.basket.downside.coverage)} و سود ناخالص اقلام فروخته‌شده {toman(restock.basket.downside.gross)} می‌شود. از پول این سفارش، {toman(restock.basket.downside.unsoldCost)} در کالای فروش‌نرفته تا پایان فرصت فروش می‌ماند.</p>
          <p>درصد افت تقاضا یک فرض برای مقایسه است.</p>
          <p>{restock.basket.exact ? 'همه ترکیب‌های قابل خرید بررسی شدند.' : 'برای این تعداد گزینه، دو روش چیدن سبد مقایسه شد؛ ممکن است ترکیب بهتری وجود داشته باشد.'} برآورد سبد فرض می‌کند تقاضای هر کالا مستقل است.</p>
        </section>}
        <h3>مقایسه با سفارش تک‌کالا</h3>
        <p>با بودجه خرید {toman(purchase)}، هر گزینه یک سفارش جداگانه است. ابتدا مبلغی که فروش احتمالی کالا از فاصله درآمد {toman(gap)} پوشش می‌دهد و سپس سود ناخالص کالا ملاک است.</p>
        {restock.alternatives.length ? <ol>{restock.alternatives.map(r=><li key={r.id}><strong>{r.name} · {faInt(r.units)} واحد</strong>
          <div>پول لازم {toman(r.cost)} · فروش احتمالی {toman(r.revenue)} · پوشش فاصله {toman(r.coverage)} · سود ناخالص {toman(r.gross)}</div>
          <div>بر اساس {r.source==='forecast'?'پیش‌بینی تقاضا':'سرعت فروش گذشته'}، با فرض تحویل پس از {faInt(r.lead)} روز و {faInt(r.days)} روز فرصت فروش بعد از تحویل.</div>
        </li>)}</ol> : <p>با این بودجه و فرصت فروش تا پایان دوره، کالای نیازمند خرید با بهای معلوم و سود مثبت پیدا نشد.</p>}
        <p>این برآورد با قیمت فروش فعلی و پس از کسر موجودی قابل فروش است. تخفیف، هزینه نگهداری و هزینه‌های عملیاتی می‌توانند سود واقعی را کاهش دهند. سفارش فقط پس از تصمیم شما ثبت می‌شود.</p>
      </> : <p>برای مقایسه سفارش بعدی، مبلغی بیشتر از صفر وارد کنید.</p>}
      <Link href="/forecast#buy-h">برنامه خرید این هفته و خرید جلوتر از نیاز</Link>
    </section>
    <section className="card card-body"><h2>فروش ثبت‌شده و اثر بازاریابی</h2>
      <p>از {faDate(goal.month_start)} تا {faDate(asOf)} هر فاکتور معتبر یک بار شمرده شده است. تماس شخصی در ۱۴ روز پیش از خرید و پیام ارسال‌شده در پنجره همان کمپین بررسی می‌شوند. خرید پس از تماس می‌تواند به دلایل دیگری هم رخ دهد.</p>
      <table><thead><tr><th>سابقه تماس پیش از فروش</th><th>فاکتور تکمیل‌شده</th><th>درآمد فروش تکمیل‌شده</th><th>تعداد مرجوعی</th><th>ارزش کالای مرجوعی</th><th>هزینه برآوردی برگشت</th></tr></thead><tbody>{ledger.map(row=><tr key={row.kind}><td>{groups[row.kind]}</td><td>{faInt(row.invoices)}</td><td>{toman(row.revenue)}</td><td>{faInt(row.returned)}</td><td>{toman(row.returned_value)}</td><td>{row.return_handling===null ? 'تعرفه ثبت نشده' : toman(row.return_handling)}</td></tr>)}</tbody></table>
      <p>مبنای دوره، تاریخ خرید و وضعیت فعلی فاکتور است. درآمد فقط فروش تکمیل‌شده را در بر می‌گیرد. ارزش مرجوعی بعد از تخفیف محاسبه می‌شود. هزینه برگشت با تعرفه فعلی فروشگاه برآورد می‌شود و فقط حمل برگشت و رسیدگی را پوشش می‌دهد.</p>
      {!ledger.length && <p>در این دوره فاکتور تکمیل‌شده یا مرجوعی ثبت نشده است.</p>}
      <p>{effect.status==='measured' && effect.total_incremental_net!=null ? `سود اضافه برآوردشده با گروه مقایسه در ارزیابی ۳۰ روزه: ${toman(effect.total_incremental_net)}.` : 'برای برآورد سود اضافه در ارزیابی ۳۰ روزه هنوز نتیجه قابل گزارش از گروه مقایسه وجود ندارد.'} <Link href="/uplift">مشاهده مبنای مقایسه</Link></p>
    </section>
  </main>;
}
