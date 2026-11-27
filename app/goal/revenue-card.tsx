import { FilterLink } from '../filter-link';
import { pct } from '@/lib/goal.mjs';
import { toman } from '@/lib/explain.mjs';
import type { GoalStatus } from '@/modules/goals';
import { revenueGoalAction } from './revenue-action';

export function RevenueProgress({ s, edit, owner }: { s: GoalStatus; edit?: boolean; owner: boolean }) {
  const { actual, target, collected } = s.revenue;
  const gap = target === null ? null : Math.max(0, target - actual);
  return <>
    <p>فروش ثبت‌شده <strong>{toman(actual)}</strong>{target !== null && <> از {toman(target)} هدف دوره · {pct(actual * 100 / target)} تحقق</>}</p>
    {target !== null && <progress aria-label="پیشرفت هدف درآمد" max={100} value={Math.min(100, 100 * actual / target)} />}
    {gap === 0 && <p>به هدف درآمد رسیدید.</p>}
    {gap !== null && gap > 0 && <p>{toman(gap)} تا هدف باقی مانده است. از امروز تا پایان دوره روزانه {toman(Math.ceil(gap / (s.days_left + 1)))} فروش لازم دارید.</p>}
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
