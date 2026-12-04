import { revenuePath, revenueScenarios } from '@/lib/revenue-path.mjs';
import { FilterLink } from '../filter-link';
import { pct } from '@/lib/goal.mjs';
import { toman } from '@/lib/explain.mjs';
import type { GoalStatus } from '@/modules/goals';
import { revenueGoalAction } from './revenue-action';

export function RevenueProgress({ s, edit, owner }: { s: GoalStatus; edit?: boolean; owner: boolean }) {
  const { actual, target, collected } = s.revenue;
  const path = revenuePath(s.revenue, s.days_elapsed, s.days_total);
  const scenarios = edit && revenueScenarios(s.revenue, s.days_elapsed, s.days_total);
  return <>
    <p>فروش ثبت‌شده <strong>{toman(actual)}</strong>{target !== null && <> از {toman(target)} هدف دوره · {pct(actual * 100 / target)} تحقق</>}</p>
    {target !== null && <progress aria-label="پیشرفت هدف درآمد" max={100} value={Math.min(100, 100 * actual / target)} />}
    {path?.remaining === 0 && <p>به هدف درآمد رسیدید.</p>}
    {path && path.remaining > 0 && <p>{toman(path.remaining)} تا هدف باقی مانده است. از امروز تا پایان دوره روزانه {toman(path.dailyFromToday)} فروش لازم دارید.</p>}
    {path && <p>سهم برنامه تا پایان امروز {toman(path.scheduled)} است ({s.revenue.weights ? 'با وزن روزهای هفته بر اساس سابقه همین فروشگاه' : 'با فرض تقسیم برابر هدف بین روزها'}). {path.shortfall > 0 ? `برای رسیدن به این سهم ${toman(path.shortfall)} فروش مانده است.` : 'این سهم محقق شده است.'}</p>}
    {scenarios && <details><summary>اگر سرعت فروش همین‌طور بماند، چقدر تا هدف می‌ماند؟</summary>
      <p>با فروش ثبت‌شده تا این لحظه و بدون فروش بیشتر امروز، اگر از فردا میانگین هفت روز کامل اخیر تکرار شود، فروش پایان دوره {toman(scenarios.recent.end)} و کسری هدف {toman(scenarios.recent.gap)} خواهد بود.</p>
      <p>با میانگین هفت روز پیش از آن، فروش پایان دوره {toman(scenarios.preceding.end)} و کسری هدف {toman(scenarios.preceding.gap)} می‌شود. این دو سناریو احتمال وقوع را نشان نمی‌دهند.</p>
    </details>}
    {target === null && s.revenue.available && <p>برای این دوره هدف درآمد ثبت نشده است.</p>}
    {!s.revenue.available && <p>ثبت هدف درآمد پس از به‌روزرسانی پایگاه داده فعال می‌شود.</p>}
    {edit ? <>
      <p className="muted">فروش کالا پس از تخفیف، بدون مالیات و ارسال، از فاکتورهای تکمیل‌شده. فاکتور برگشتی از فروش خارج می‌شود.</p>
      {owner && <p>وصول ثبت‌شده در اسناد فروش و دریافت طی دوره (صندوق، بانک و کارت‌خوان) · {collected === null ? 'سند وصول در این دوره ثبت نشده است' : toman(collected)}</p>}
      {owner && s.revenue.available && <form action={revenueGoalAction} className="inline-form">
        <input type="hidden" name="horizon" value={s.horizon}/>
        <label>هدف درآمد دوره (تومان) <input name="target" inputMode="numeric" dir="ltr" required defaultValue={target ?? ''}/></label>
        <button className="btn" type="submit">ثبت هدف درآمد</button>
      </form>}
    </> : <FilterLink href={`/goal?h=${s.horizon}#revenue-goal`}>جزئیات هدف درآمد</FilterLink>}
  </>;
}

export function RevenueCard({ s, edit, owner }: { s: GoalStatus; edit?: boolean; owner: boolean }) {
  const { covered } = s.revenue;
  return <section id="revenue-goal" aria-label="هدف درآمد فروش">
    <h3>هدف اول · درآمد فروش</h3>
    <RevenueProgress s={s} edit={edit} owner={owner} />
    <h3>هدف دوم · سود حاصل از فروش</h3>
    <p>سود ثبت‌شده <strong>{toman(s.profit_so_far)}</strong>{s.goal ? <> از {toman(s.goal.target)} هدف دوره · {pct(s.achieved_pct)} تحقق</> : ' · هدف سود تعیین نشده است'}</p>
    {covered !== null && covered < 100 && <p className="muted">سود با داده‌های فعلی محاسبه شده است. برای {pct(covered)} مبلغ فروش، تمام اقلام بهای خرید مثبت دارند.</p>}
  </section>;
}
