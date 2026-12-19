import { toman } from './explain.mjs';
import type { GoalStatus } from '../modules/goals';
import type { Profile } from '../modules/coaching';

export type Work = 'contacts' | 'addons';
export const work: Record<Work, { title: string; focus: string; unit: string; href: string; tactic: string }> = {
  contacts: {
    title: 'بازگشت مشتری',
    focus: 'orders',
    unit: 'ارتباط',
    href: '/#calls-h',
    tactic: 'پیگیری نیاز خریداران دیرکرده از فهرست مجاز امروز',
  },
  addons: {
    title: 'فروش مکمل',
    focus: 'basket',
    unit: 'پیشنهاد',
    href: '/sell',
    tactic: 'پیشنهاد مکمل موجود و سودآور در خرید مرتبط',
  },
};
export type Channel = {
  key: Work;
  attempts: number;
  wins: number;
  goods: number;
  profit: number;
  today: number;
  routine: number;
  available: number;
};
export type Activity = {
  recent: number;
  prior: number;
  recentProfit: number;
  priorProfit: number;
  orders: number;
  today: number;
  todayProfit: number;
  activeDays: number;
  costsKnown: boolean;
};
export type Cycle = Pick<
  GoalStatus,
  'as_of' | 'horizon' | 'month_start' | 'month_end' | 'days_total' | 'days_elapsed' | 'profit_so_far'
> & {
  revenue: { target: number | null; actual: number };
  goal: { target: number } | null;
};
export type Resources = {
  minutes: number;
  budget: number;
  minMargin: number;
  contactMinutes: number;
  addonMinutes: number;
  contactCost: number;
  addonCost: number;
};
export function resources(profile: Profile): Resources {
  return {
    minutes: profile.minutes ?? 15,
    budget: Math.min(profile.dailyCash ?? 0, profile.budget ?? Infinity),
    minMargin: profile.minMargin ?? 0,
    contactMinutes: profile.contactMinutes ?? 2,
    addonMinutes: profile.addonMinutes ?? 1,
    contactCost: profile.contactCost ?? 0,
    addonCost: profile.addonCost ?? 0,
  };
}
const pos = (n: number) => Math.max(0, Math.ceil(n));
const fa = (n: number) => n.toLocaleString('fa-IR');
function requirement(
  target: number | null,
  actual: number,
  today: number,
  days: number,
  recent: number,
  prior: number,
) {
  if (target == null || !Number.isFinite(target) || target <= 0) return null;
  const remaining = pos(target - actual);
  // Begin with the opening balance. Today's receipts reduce today's quota only once.
  const quota = pos((target - actual + today) / days);
  const left = pos(quota - today);
  const pace = recent / 7;
  const extra = pos(left - Math.max(0, pace - today));
  const project = (week: number) => pos(remaining - Math.max(0, week / 7 - today) - ((days - 1) * week) / 7);
  return { remaining, quota, left, pace: Math.round(pace), extra, gap: project(recent), otherGap: project(prior) };
}
export function dailyPace(g: Cycle, x: Activity) {
  const days = g.days_total - g.days_elapsed + 1;
  if (
    !Number.isInteger(days) ||
    days < 1 ||
    days > g.days_total ||
    g.as_of < g.month_start ||
    g.as_of > g.month_end
  )
    return null;
  const sales = requirement(g.revenue.target, g.revenue.actual, x.today, days, x.recent, x.prior);
  const profit = requirement(
    g.goal?.target ?? null,
    g.profit_so_far,
    x.todayProfit,
    days,
    x.recentProfit,
    x.priorProfit,
  );
  if (!sales && !profit) return null;
  const ticket = x.orders > 0 && x.recent > 0 ? x.recent / x.orders : 0;
  return {
    date: g.as_of,
    start: g.month_start,
    end: g.month_end,
    horizon: g.horizon,
    target: g.revenue.target,
    profitGoal: g.goal?.target ?? null,
    days,
    sales,
    profit,
    orderValue: Math.round(ticket),
    ordersNeeded: ticket && sales ? pos(sales.extra / ticket) : null,
    perOrder: x.orders && sales ? pos((7 * sales.extra) / x.orders) : null,
    today: x.today,
    todayProfit: x.todayProfit,
  };
}
export type Pace = NonNullable<ReturnType<typeof dailyPace>>;
export type Allocation = {
  key: Work;
  count: number;
  minutes: number;
  cost: number;
  sales: number;
  profit: number;
  assigned: number;
  sample: number;
  wins: number;
  room: number;
  trial: boolean;
  routine: number;
  perSale: number;
};
export type TargetPlan = {
  pace: Pace;
  limits: Resources;
  lines: Allocation[];
  spent: number;
  used: number;
  residual: number;
  profitResidual: number;
  why: string;
  guard: string;
  notes: string[];
  focus: string;
};
// Only amounts for attempts beyond normal activity are allocated. A unit here
// represents a scenario based on observed purchases, never an incremental effect.
export function planDay(
  pace: Pace,
  signals: Channel[],
  limits: Resources,
  guard = '',
  priority = '',
  blocked: Work[] = [],
): TargetPlan {
  const sales = pace.sales?.extra ?? 0,
    profit = pace.profit?.extra ?? 0;
  const plan: TargetPlan = {
    pace,
    limits,
    lines: [],
    spent: 0,
    used: 0,
    residual: sales,
    profitResidual: profit,
    why: '',
    guard,
    notes: [],
    focus: priority,
  };
  if (guard) {
    plan.why = guard;
    return plan;
  }
  if (!sales && !profit) {
    plan.why =
      (pace.sales?.left ?? 0) + (pace.profit?.left ?? 0) > 0
        ? 'با آهنگ هفته اخیر، کار اضافه لازم نیست. سهم باقی‌مانده امروز را پیگیری کن.'
        : 'سهم امروز تأمین شده است. حاشیه سود و کیفیت تحویل را بررسی کن.';
    return plan;
  }
  const candidates = signals.flatMap((s) => {
    const label = work[s.key].title;
    const skip = (reason: string) => {
      plan.notes.push(label + ' · ' + reason);
      return [];
    };
    if (blocked.includes(s.key)) return skip('تصمیم توقف یا شواهد نامطلوب در مرور قبلی. ابتدا روش را بازبینی کن.');
    const minutes = s.key === 'contacts' ? limits.contactMinutes : limits.addonMinutes;
    const cost = s.key === 'contacts' ? limits.contactCost : limits.addonCost;
    if (
      ![minutes, cost, s.attempts, s.wins, s.today, s.routine, s.available, limits.budget, limits.minutes].every(
        (n) => Number.isSafeInteger(n) && n >= 0,
      ) ||
      !minutes ||
      s.wins > s.attempts ||
      ![s.goods, s.profit, limits.minMargin].every(Number.isFinite)
    )
      return skip('اطلاعات ناقص است.');
    if (!s.available)
      return skip(
        s.key === 'contacts'
          ? 'مخاطب مجاز باقی نمانده است.'
          : 'فرصت مناسب یا موجودی تأییدشده برای پیشنهاد نداریم.',
      );
    const routine = Math.max(0, s.routine - s.today);
    const room = Math.max(0, s.available - routine);
    if (!room) return skip('تمام ظرفیت برای کار معمول روز لازم است.');
    const measured = s.attempts >= 10 && s.wins >= 2;
    const perSale = measured ? Math.floor(s.goods / s.attempts) : 0;
    const net = measured ? Math.floor(s.profit / s.attempts) - cost : 0;
    if (measured && (net <= 0 || perSale <= 0 || 100 * net < limits.minMargin * perSale))
      return skip('سود پس از هزینه یا حاشیه سود کافی نیست.');
    if (!measured && (cost > 0 || limits.minMargin > 0 || !sales || profit > 0 || s.attempts >= 10))
      return skip('شواهد کافی برای تکیه بر فروش و سود نداریم.');
    return [{ s, minutes, cost, room, routine, perSale, net, measured }];
  });
  // Use the tighter target when it is the only one behind. Equal rates favour
  // the current diagnostic focus, then the channel with better net profit.
  candidates.sort(
    (a, b) =>
      Number(b.measured) - Number(a.measured) ||
      (sales ? b.perSale : b.net) / b.minutes - (sales ? a.perSale : a.net) / a.minutes ||
      Number(work[b.s.key].focus === priority) - Number(work[a.s.key].focus === priority) ||
      b.net - a.net,
  );
  const usedToday = signals.reduce(
    (n, s) => n + s.today * (s.key === 'contacts' ? limits.contactMinutes : limits.addonMinutes),
    0,
  );
  const paidToday = signals.reduce(
    (n, s) => n + s.today * (s.key === 'contacts' ? limits.contactCost : limits.addonCost),
    0,
  );
  plan.used = Number.isFinite(usedToday) ? Math.max(0, usedToday) : limits.minutes;
  plan.spent = Number.isFinite(paidToday) ? Math.max(0, paidToday) : limits.budget;
  for (const { s, minutes, cost, room, routine, perSale, net, measured } of candidates) {
    if (!plan.residual && !plan.profitResidual) break;
    if (!measured && plan.lines.length) continue;
    const need = measured
      ? Math.max(
          pos(plan.residual / perSale),
          plan.profitResidual ? pos((plan.profitResidual + routine * cost) / net) : 0,
        )
      : Math.min(5, Math.max(1, pace.ordersNeeded ?? 1));
    const wanted = Math.max(0, need - Math.max(0, s.today - s.routine));
    if (!wanted) {
      plan.notes.push(work[s.key].title + ' · تعداد برنامه‌ریزی‌شده امروز ثبت شده است. نتیجه خرید را بررسی کن.');
      continue;
    }
    const count = Math.min(
      wanted,
      room,
      Math.floor((limits.minutes - plan.used) / minutes) - routine,
      cost ? Math.floor((limits.budget - plan.spent) / cost) - routine : Infinity,
    );
    if (!(count > 0)) {
      plan.notes.push(work[s.key].title + ' · زمان یا بودجه باقیمانده کافی نیست.');
      continue;
    }
    const amount = count * perSale,
      margin = count * net;
    if (measured && (margin <= routine * cost || 100 * (margin - routine * cost) < limits.minMargin * amount)) {
      plan.notes.push(work[s.key].title + ' · پس از هزینه کارهای معمول، سود برنامه به حد لازم نمی‌رسد.');
      continue;
    }
    const line = {
      key: s.key,
      count: count + routine,
      minutes: (count + routine) * minutes,
      cost: (count + routine) * cost,
      sales: amount,
      profit: margin - routine * cost,
      assigned: Math.min(plan.residual, amount),
      sample: s.attempts,
      wins: s.wins,
      room,
      routine,
      trial: !measured,
      perSale,
    };
    plan.lines.push(line);
    plan.used += line.minutes;
    plan.spent += line.cost;
    plan.residual -= line.assigned;
    plan.profitResidual = Math.max(0, plan.profitResidual - line.profit);
  }
  const first = plan.lines[0];
  plan.why = first
    ? first.trial
      ? 'سابقه کافی نداریم. فقط یک آزمون بدون هزینه مستقیم پیشنهاد می‌شود. هیچ درآمدی برای آن منظور نشده است.'
      : sales
        ? 'با توجه به فاصله فروش، اولویت با درآمد مشاهده‌شده بیشتر در هر دقیقه پس از کنترل سود است.'
        : 'فروش اضافه لازم نیست. اولویت با سود بیشتر در هر دقیقه است.'
    : 'با شرایط فعلی، اقدام قابل اتکایی برای پوشش این فاصله پیدا نشد. زمان، موجودی یا راه دیگری را بررسی کن.';
  if (first) plan.focus = work[first.key].focus;
  return plan;
}
export function dayBrief(d: TargetPlan) {
  const { pace: p, lines, guard } = d;
  const first = lines[0];
  const need = p.sales
    ? 'مانده از سهم امروز ' +
      toman(p.sales.left) +
      '، فروش اضافه نسبت به روال هفته ' +
      toman(p.sales.extra) +
      ' · '
    : '';
  const profit = p.profit ? 'مانده سود امروز ' + toman(p.profit.left) + ' · ' : '';
  if (guard) return guard;
  return (
    need +
    profit +
    (first
      ? 'اول ' +
        work[first.key].title +
        ' · ' +
        fa(first.count) +
        ' ' +
        work[first.key].unit +
        ' در ' +
        fa(first.minutes) +
        ' دقیقه. ' +
        (first.trial
          ? 'آزمون بدون برآورد فروش. '
          : 'سهم پیشنهادی از فاصله فروش ' + toman(first.assigned) + '، سود احتمالی ' + toman(first.profit) + '. ')
      : '') +
    d.why +
    (d.residual ? ' هنوز ' + toman(d.residual) + ' از فاصله فروش بدون برنامه است.' : '') +
    (d.profitResidual ? ' برای ' + toman(d.profitResidual) + ' از فاصله سود راهکار بیشتری لازم است.' : '')
  );
}

export function guardFor(x: Activity, recorded: boolean, loss: boolean, young: boolean) {
  if (!recorded) return 'روزهای بدون ثبت یا اختلاف صندوق را بررسی کن. تا تطبیق ارقام، برآورد اقدام متوقف است.';
  if (x.activeDays < 4 || x.recent <= 0 || x.prior <= 0 || young)
    return 'سابقه دو هفته یا سابقه فروشگاه برای برآورد کافی نیست. اول یک دوره ثبت منظم را کامل کن.';
  if (!x.costsKnown) return 'بهای خرید بخشی از فروش معلوم نیست. ابتدا بهای اقلام را کامل کن.';
  if (loss || x.recentProfit <= 0)
    return 'سود دوره پس از هزینه‌ها یا سود هفته مثبت نیست. پیش از گسترش فروش، هزینه و تخفیف را بررسی کن.';
  return '';
}
export function compareGoal(before: Pace, now: Pace | null) {
  if (
    !now ||
    before.start !== now.start ||
    before.end !== now.end ||
    before.horizon !== now.horizon ||
    before.target !== now.target ||
    before.profitGoal !== now.profitGoal
  )
    return 'هدف یا دوره عوض شده است. پیش از ادامه، تعهد را با هدف تازه تطبیق بده.';
  if (before.date > now.date) return 'تاریخ تحلیل از تاریخ تعهد عقب‌تر است.';
  const sameDay = before.date === now.date;
  return (
    [
      ['sales', 'درآمد'],
      ['profit', 'سود'],
    ] as const
  )
    .map(([k, label]) => {
      const a = before[k],
        b = now[k];
      if (!a || !b) return '';
      const delta = sameDay ? a.left - b.left : a.gap - b.gap;
      return (
        (sameDay ? 'مانده از سهم امروز برای ' : 'فاصله برآوردی تا هدف ') +
        label +
        (delta === 0
          ? ' تغییری نکرده است.'
          : ' ' + toman(Math.abs(delta)) + (delta > 0 ? ' کمتر شده است.' : ' بیشتر شده است.'))
      );
    })
    .filter(Boolean)
    .join(' ');
}
export function stamp(d: TargetPlan, line: Allocation) {
  const p = d.pace;
  return JSON.stringify([
    p.start,
    p.end,
    p.horizon,
    p.date,
    p.target,
    p.profitGoal,
    p.sales?.left,
    p.profit?.left,
    p.sales?.extra,
    p.profit?.extra,
    line.sample,
    line.wins,
    line.minutes,
    line.routine,
    line.perSale,
    line.key,
    line.count,
    line.assigned,
    line.profit,
    line.cost,
    line.trial,
  ]);
}

// Compare completed local days against the quota actually accepted, even if a
// new goal is now active. An early review cannot certify a whole-day result.
export function closeDay(p: Pace, x: Activity, done: number, target: number) {
  const sales = p.sales ? pos(p.sales.quota - x.today) : null;
  const profit = p.profit && x.costsKnown ? pos(p.profit.quota - x.todayProfit) : null;
  const hold = done >= target && ((sales ?? 0) > 0 || (profit ?? 0) > 0 || (!!p.profit && profit === null));
  const next =
    done < target
      ? 'قبل از تغییر روش، مانع اجرا را پیدا کن و تعداد یا زمان را با مسئول اجرا هماهنگ کن.'
      : hold
        ? 'تعهد اجرا شد اما تحقق هدف روز قابل تأیید نیست. تعداد را زیاد نکن. پاسخ مشتری، قیمت و سود را مرور کن و یک عامل را تغییر بده.'
        : 'سهم روز تأمین شده است. پیش از گسترش، همین روش را در روز مشابه و با ثبت هزینه بررسی کن.';
  return {
    hold,
    text:
      'پایان روز تعهد با هدف زمان پذیرش · ' +
      (sales === null ? '' : 'کسری درآمد ' + toman(sales) + ' · ') +
      (p.profit ? (profit === null ? 'بهای خرید ناقص است. ' : 'کسری سود فاکتورها ' + toman(profit) + ' · ') : '') +
      next,
  };
}
