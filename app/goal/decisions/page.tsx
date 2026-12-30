import {ownerApprovals} from '@/modules/support/reviews';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims, seesOwnerViews } from '@/lib/auth';
import { campaignNextStep } from '@/modules/action-engine';
import { analysisSource } from '@/lib/analysis-goals';
import { analyticsAsOf } from '@/lib/as-of';
import { withTenant } from '@/lib/db';
import { faInt, faDate } from '@/lib/format';
import { toman } from '@/lib/explain.mjs';
import { toLatinDigits } from '@/lib/digits.mjs';
import { getGoalRestock } from '@/modules/goals/restock';
import { choosePortfolio } from '@/lib/goal-portfolio.mjs';
import { getActiveGoal, getGoalPlan } from '@/modules/goals';
import { getCampaignLedger, getContactSales } from '@/modules/goals/contact-sales';
import { goalDecisionContext } from '@/modules/goals/decision-review';
import { FilterLink } from '../../filter-link';
import { SuggestionRow } from '../../suggestions-section';
import { getPendingSuggestionDetails } from '@/modules/suggestions';
import { describeMarketingEffect, getHoldoutEffect } from '@/modules/uplift';

export const dynamic = 'force-dynamic';
const groups: Record<string,string> = {none:'بدون تماس ثبت‌شده در پنجره بررسی',personal:'پس از یک تماس شخصی',campaign:'پس از یک کمپین',overlap:'پس از چند اقدام؛ سهم هر اقدام نامشخص'};
function limit(value: string | string[] | undefined, fallback: number, max: number) {
  if (Array.isArray(value)) return 0;
  if (!value?.trim()) return fallback;
  const raw = toLatinDigits(value.trim()).replace(/[٬,]/g,'');
  return /^\d+$/.test(raw) && Number.isSafeInteger(Number(raw)) ? Math.min(Number(raw),max) : 0;
}

export default async function Decisions({searchParams}: {searchParams: Promise<Record<string,string|string[]|undefined>>}) {
  const claims = await getSessionClaims('/goal');
  if (!claims || !seesOwnerViews(claims)) redirect('/');
  const approvals=claims.seller_role==='owner'?await withTenant(claims,ownerApprovals):{direct:false,campaigns:[],suggestions:[]};
  const directApproval=approvals.direct;
  const asOf = analyticsAsOf(), query = await searchParams;
  const source = analysisSource(query.source);
  const purchase = limit(query.purchase,0,1e13);
  const cash = limit(query.cash,Infinity,1e13);
  const margin = limit(query.margin,0,100);
  const shared = limit(query.shared,Infinity,1e13);
  const {goal, path, inputs, ledger, effect, details, gap, scenario, restock, selected, minutes, review, purchaseCash, purchaseGap, campaignLedger} = await withTenant(claims, async db => {
    const h = Number(query.h);
    const goal = [3,6,12].includes(h) ? (await getGoalPlan(db,asOf,[h]))[0] : await getActiveGoal(db,asOf);
    const {path,scenario,gap,inputs} = await goalDecisionContext(db,goal,Math.min(cash,shared),margin,source?.kinds);
    const ledger = await getContactSales(db,goal.month_start,asOf);
    const effect = await getHoldoutEffect(db,asOf,30);
    const details = await getPendingSuggestionDetails(db,inputs.offers.map(o=>o.id));
    const minutes = limit(query.minutes, inputs.minutes ?? 24, 1440);
    const review = Math.max(1,limit(query.review,2,1440));
    const budget = inputs.budget;
    const selected = choosePortfolio(inputs.offers,{gap,capacity:Math.floor(minutes/review),budget,minMargin:margin});
    const purchaseCash = Math.min(purchase,Math.max(0,shared-selected.cost));
    const purchaseGap = Number.isFinite(shared) ? Math.max(0,gap-selected.revenue) : gap;
    const restock = await getGoalRestock(db,asOf,purchaseCash,purchaseGap,goal.days_total-goal.days_elapsed);
    const campaignLedger = await getCampaignLedger(db,goal.month_start,asOf);
    return {goal,path,inputs,ledger,effect,details,gap,scenario,restock,selected,minutes,review,purchaseCash,purchaseGap,campaignLedger};
  });
  const allParams = new URLSearchParams({h: String(goal.horizon)});
  for (const key of ['cash','margin','minutes','review','shared','purchase']) {
    const value = query[key];
    if (typeof value === 'string') allParams.set(key, value);
  }
  return <main className="shell">
    <header className="topbar"><h1>انتخاب اقدام و سنجش نتیجه</h1><Link className="btn" href="/goal">هدف درآمد و سود</Link></header>
    <section className="card card-body"><h2>پیشنهادهای قابل بررسی امروز</h2>
      {source && <p>مبنای انتخاب: {source.label} · <FilterLink href={'/goal/decisions?'+allParams}>مقایسه همه اقدامات</FilterLink></p>}
      <p>{path?.remaining ? `برای هدف فروش دوره ${toman(path.remaining)} مانده است. ${scenario ? 'در سناریوی تداوم سرعت هفته قبل کسری پایان دوره '+toman(gap)+' است؛ انتخاب به پوشش این کسری اولویت می‌دهد.' : 'برای مقایسه سرعت داده کافی نیست؛ مانده هدف دوره مبنای انتخاب است.'} پس از پوشش فاصله، اولویت با سود برآوردی است.` : 'برای انتخاب بین پیشنهادها، سود برآوردی ملاک است؛ کسری درآمد فعالی برای دوره ثبت نشده است.'}</p>
      <form className="inline-form" method="get">
        {source && <input type="hidden" name="source" value={String(query.source)}/>}
        <input type="hidden" name="h" value={goal.horizon}/>
        {purchase>0 && <input type="hidden" name="purchase" value={purchase}/>}
        <label>سقف مشترک بازاریابی و خرید (تومان، اختیاری)<input name="shared" inputMode="numeric" defaultValue={Number.isFinite(shared)?shared:''}/></label>
        <label>وقت امروز (دقیقه)<input name="minutes" inputMode="numeric" defaultValue={minutes}/></label>
        <label>وقت بررسی هر پیشنهاد (دقیقه)<input name="review" inputMode="numeric" defaultValue={review}/></label>
        <label>سقف هزینه این سناریو (تومان)<input name="cash" inputMode="numeric" defaultValue={Number.isFinite(cash)?cash:''} placeholder="اختیاری"/></label>
        <label>حداقل حاشیه سود برآوردی (درصد)<input name="margin" inputMode="numeric" defaultValue={margin}/></label>
        <button className="btn" type="submit">مقایسه ترکیب‌ها</button>
      </form>
      <p>فهرست از پیشنهادهای پیامکیِ فعال برای مشتریان دارای رضایت و شمارهٔ قابل استفاده، خارج از گروه مقایسهٔ سراسری، انتخاب می‌شود. تا ۱۶ پیشنهاد، همهٔ گزینه‌ها بررسی می‌شوند. برای فهرست بزرگ‌تر، ۱۲ پیشنهاد برتر و بهترین پیشنهاد هر یک از حداکثر ۱۲ مشتری اول با هم بررسی می‌شوند. برای هر مشتری حداکثر یک اقدام و برای هر پیشنهاد کالایی یک واحد از موجودی منظور می‌شود. سقف هزینه از بودجه باقیمانده بازاریابی بیشتر نمی‌شود. زمان بررسی هر پیشنهاد فرض سناریو است. زمان خرید مشتری قطعی نیست و این برآوردها در فروش محقق‌شده دوره ثبت نمی‌شوند.</p>
      {selected.ids.length ? <><p><strong>چرا این ترکیب پیشنهاد شد؟</strong> {gap > 0
        ? `با وقت و بودجه تعیین‌شده، بیشترین پوشش برآوردی در میان ترکیب‌های بررسی‌شده ${toman(Math.min(gap,selected.revenue))} از فاصله درآمد است. در پوشش برابر، سود بیشتر و سپس هزینه کمتر ملاک است.`
        : 'در این سناریو کسری درآمدی برای پوشش وجود ندارد. از ترکیب‌های بررسی‌شده در محدوده وقت و بودجه، سود برآوردی بیشتر و سپس هزینه کمتر ملاک است.'}</p><ul>{inputs.offers.filter(o=>selected.ids.includes(o.id)).map(o=><li key={o.id}>{o.title} · درآمد برآوردی {toman(o.revenue)} · هزینه برآوردی {toman(o.cost)}</li>)}</ul>
        <p>جمع برآوردها برای {faInt(selected.ids.length)} اقدام: درآمد {toman(selected.revenue)}، سود {toman(selected.profit)} و هزینه {toman(selected.cost)}.</p>
        <div className="table-wrap"><table className="sugg-table table-stack"><thead><tr><th>پیشنهاد</th><th>مشتری یا کالا</th><th>کانال و مشوق</th><th>سود برآوردی</th><th>تصمیم مالک</th><th>شواهد</th></tr></thead>
          <tbody>{details.filter(s=>selected.ids.includes(s.id)).map(s=><SuggestionRow key={s.id} s={s} canDecide={directApproval||approvals.suggestions.includes(s.id)}/>)}</tbody></table></div></> : <p>{inputs.messagingEnabled ? 'هیچ ترکیب واجد شرایطی با این محدودیت‌ها پیدا نشد.' : 'ارسال پیام بازاریابی برای فروشگاه خاموش است. درآمدی از این مسیر در برنامه امروز منظور نشده است.'}</p>}
    </section>
    <section id="purchase-goal" className="card card-body"><h2>کدام کالا را زودتر سفارش بدهم؟</h2>
      <form method="get" action="#purchase-goal" className="inline-form">
        {source && <input type="hidden" name="source" value={String(query.source)}/>}
        <input type="hidden" name="h" value={goal.horizon}/>
        {(['cash','margin','minutes','review','shared'] as const).map(key=>typeof query[key]==='string' &&
          <input key={key} type="hidden" name={key} value={String(query[key])}/>)}
        <label>بودجه خرید کالا (تومان)<input name="purchase" inputMode="numeric" defaultValue={purchase||''}/></label>
        <button className="btn" type="submit">مقایسه گزینه‌های خرید</button>
      </form>
      {Number.isFinite(shared) && <p>از سقف مشترک {toman(shared)} ابتدا {toman(selected.cost)} برای اقدامات انتخابی کنار گذاشته شده است. بودجه قابل استفاده برای سفارش {toman(purchaseCash)} است. با فرض تحقق درآمد برآوردی اقدامات، کسری مبنای مقایسه سفارش {toman(purchaseGap)} است.</p>}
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
        <p>با بودجه خرید {toman(purchaseCash)}، هر گزینه یک سفارش جداگانه است. ابتدا مبلغی که فروش احتمالی کالا از فاصله درآمد {toman(purchaseGap)} پوشش می‌دهد و سپس سود ناخالص کالا ملاک است.</p>
        {restock.alternatives.length ? <ol>{restock.alternatives.map(r=><li key={r.id}><strong>{r.name} · {faInt(r.units)} واحد</strong>
          <div>پول لازم {toman(r.cost)} · فروش احتمالی {toman(r.revenue)} · پوشش فاصله {toman(r.coverage)} · سود ناخالص {toman(r.gross)}</div>
          <div>بر اساس {r.source==='forecast'?'پیش‌بینی تقاضا':'سرعت فروش گذشته'}، با فرض تحویل پس از {faInt(r.lead)} روز و {faInt(r.days)} روز فرصت فروش بعد از تحویل.</div>
        </li>)}</ol> : <p>با این بودجه و فرصت فروش تا پایان دوره، کالای نیازمند خرید با بهای معلوم و سود مثبت پیدا نشد.</p>}
        <p>این برآورد با قیمت فروش فعلی و پس از کسر موجودی قابل فروش است. تخفیف، هزینه نگهداری و هزینه‌های عملیاتی می‌توانند سود واقعی را کاهش دهند. سفارش فقط پس از تصمیم شما ثبت می‌شود.</p>
      </> : <p>برای مقایسه سفارش بعدی، مبلغی بیشتر از صفر وارد کنید.</p>}
      <Link href="/forecast#buy-h">برنامه خرید این هفته و خرید جلوتر از نیاز</Link>
      {gap>0 && <p><Link href={'/competitors?h='+goal.horizon+'&margin='+margin}>مقایسه قیمت رقبا با توجه به کسری درآمد و حداقل حاشیه سود</Link></p>}
    </section>
    <section id="goal-results" className="card card-body"><h2>فروش ثبت‌شده و اثر بازاریابی</h2>
      <p>از {faDate(goal.month_start)} تا {faDate(asOf)} هر فاکتور معتبر یک بار شمرده شده است. تماس شخصی در ۱۴ روز پیش از خرید و پیام ارسال‌شده در پنجره همان کمپین بررسی می‌شوند. خرید پس از تماس می‌تواند به دلایل دیگری هم رخ دهد.</p>
      <table><thead><tr><th>سابقه تماس پیش از فروش</th><th>فاکتور تکمیل‌شده</th><th>درآمد فروش تکمیل‌شده</th><th>تعداد مرجوعی</th><th>ارزش کالای مرجوعی</th><th>هزینه برآوردی برگشت</th></tr></thead><tbody>{ledger.map(row=><tr key={row.kind}><td>{groups[row.kind]}</td><td>{faInt(row.invoices)}</td><td>{toman(row.revenue)}</td><td>{faInt(row.returned)}</td><td>{toman(row.returned_value)}</td><td>{row.return_handling===null ? 'تعرفه ثبت نشده' : toman(row.return_handling)}</td></tr>)}</tbody></table>
      <p>مبنای دوره، تاریخ خرید و وضعیت فعلی فاکتور است. درآمد فقط فروش تکمیل‌شده را در بر می‌گیرد. ارزش مرجوعی بعد از تخفیف محاسبه می‌شود. هزینه برگشت با تعرفه فعلی فروشگاه برآورد می‌شود و فقط حمل برگشت و رسیدگی را پوشش می‌دهد.</p>
      {campaignLedger.length>0 && <details><summary>نتیجه ۲۰ کمپین اخیرِ ساخته‌شده از پیشنهادهای اجرایی</summary>
        <table><thead><tr><th>کمپین</th><th>درآمد افزایشی کالا با گروه مقایسه</th><th>سود برآوردی پیشنهادها هنگام انتخاب</th><th>هزینه پیام و کیف پول در سنجش</th><th>سود اضافه برآوردشده با گروه مقایسه</th><th>قدم بعدی شما</th></tr></thead>
          <tbody>{campaignLedger.map(c=><tr key={c.id}><td>{c.name}</td><td>{c.goods===null ? 'هنوز قابل گزارش نیست' : <>{toman(c.goods)} · بازه تقریبی ۹۵٪ از {toman(c.low)} تا {toman(c.high)}</>}</td><td>{toman(c.planned)}</td><td>{c.cost===null?'ثبت کامل نشده':toman(c.cost)}</td>
            <td>{c.net!==null?toman(c.net):c.outcome==='insufficient_sample'?'نمونه ناکافی':'هنوز قابل گزارش نیست'}</td><td>{campaignNextStep(c.outcome,c.net)}</td></tr>)}</tbody></table>
        <p>درآمد افزایشی از اختلاف میانگین فروش کالای دو گروه پس از تخفیف و مرجوعی در بازه کمپین برآورد می‌شود. این مبلغ در فروش ثبت‌شده دوره دوباره جمع نمی‌شود. هر کمپین یک بار نمایش داده می‌شود. در صورت اشتراک مخاطبان، جمع سود کمپین‌ها می‌تواند سهم یک خرید را چند بار حساب کند.</p>
      </details>}
      {!ledger.length && <p>در این دوره فاکتور تکمیل‌شده یا مرجوعی ثبت نشده است.</p>}
      <p>{describeMarketingEffect(effect)} <Link href="/uplift#hold-h">مشاهده مبنای مقایسه</Link></p>
    </section>
  </main>;
}
