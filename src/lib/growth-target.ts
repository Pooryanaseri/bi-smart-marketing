import type { Outlook, Estimate } from './growth-forecast';
import { revenuePath } from './revenue-path.mjs';
import { toman } from './explain.mjs';
import type { GoalStatus } from '../modules/goals';
import type { Profile } from '../modules/coaching';

import { debits, type reserve } from './growth-outcome.ts';
export type Work = 'contacts' | 'addons';
export const work: Record<
  Work,
  { title: string; focus: string; unit: string; href: string; tactic: string }
> = {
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
  recorded?: boolean;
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
  | 'choiceVersion'
  | 'as_of'
  | 'horizon'
  | 'month_start'
  | 'month_end'
  | 'days_total'
  | 'days_elapsed'
  | 'profit_so_far'
> & {
  revenue: { weights?: number[] | null; target: number | null; actual: number };
  goal: { target: number } | null;
};
export type Limits = {
  smsOnly?: boolean;
  noSms?: boolean;
  minutes?: number;
  budget?: number;
  contacts?: boolean;
  addons?: boolean;
};
export type Resources = {
  smsOnly?: boolean;
  noSms?: boolean;
  noBundle?: boolean;
  reserved?: ReturnType<typeof reserve>;
  flex: number;
  minGain: number;
  minuteValue: number;
  caution?: Partial<Record<Work, number>>;
  unavailable?: Work[];
  preferred?: Work[];
  caps?: Partial<Record<Work, number>>;
  minutes: number;
  budget: number;
  minMargin: number;
  contactMinutes: number;
  addonMinutes: number;
  contactCost: number;
  addonCost: number;
};
export function resources(profile: Profile, constraints: Limits = {}): Resources {
  return {
    minGain: profile.minGain ?? 0,
    minuteValue: profile.minuteValue ?? 0,
    flex: Number.isInteger(profile.flex) && profile.flex! >= 0 && profile.flex! <= 5 ? profile.flex! : 2,
    smsOnly: constraints.smsOnly,
    noSms: constraints.noSms,
    unavailable: (['contacts', 'addons'] as Work[]).filter((key) => constraints.smsOnly || constraints[key]),
    minutes: Math.min(profile.minutes ?? 15, constraints.minutes ?? Infinity),
    budget: Math.min(constraints.budget ?? Infinity, profile.dailyCash ?? 0, profile.budget ?? Infinity),
    minMargin: profile.minMargin ?? 0,
    contactMinutes: profile.contactMinutes ?? 2,
    addonMinutes: profile.addonMinutes ?? 1,
    contactCost: profile.contactCost ?? 0,
    addonCost: profile.addonCost ?? 0,
  };
}
const pos = (n: number) => Math.max(0, Math.ceil(n));
const fa = (n: number) => n.toLocaleString('fa-IR');
// Start from the balance before today's receipts. A receipt replaces only the
// unfulfilled part of today's estimate, never tomorrow's expected sales.
export function weekNeed(q: { remaining: number }, today: number, days: number, forecast?: Estimate | null) {
  if (!q.remaining || days < 7) return { quota: 0, gap: 0 };
  const quota = Math.min(q.remaining, pos(((q.remaining + today) * 7) / days - today));
  const expected =
    forecast && !forecast.weak ? Math.max(0, forecast.point - today) + (forecast.week - forecast.point) : 0;
  return { quota, gap: pos(quota - expected) };
}
function requirement(
  target: number | null,
  actual: number,
  today: number,
  days: number,
  recent: number,
  prior: number,
  forecast?: Estimate | null,
  scheduled?: number,
) {
  if (target == null || !Number.isFinite(target) || target <= 0) return null;
  const remaining = pos(target - actual);
  // Begin with the opening balance. Today's receipts reduce today's quota only once.
  // Spread a backlog across remaining days, but never demand more than
  // the cumulative shortfall. In particular, do not chase an already met target.
  const quota = Math.min(pos((target - actual + today) / days), pos((scheduled ?? target) - actual + today));
  const left = pos(quota - today);
  const trusted = forecast && !forecast.weak ? forecast : null;
  const pace = trusted ? Math.max(0, trusted.point) : recent / 7;
  const extra = pos(left - Math.max(0, pace - today));
  const project = (week: number) => pos(remaining - Math.max(0, week / 7 - today) - ((days - 1) * week) / 7);
  return {
    remaining,
    quota,
    left,
    pace: Math.round(pace),
    extra,
    gap: trusted
      ? pos(
          remaining -
            Math.max(0, pace - today) -
            (days - 1) * Math.max(0, (trusted.week - trusted.point) / 6),
        )
      : project(recent),
    otherGap: project(prior),
  };
}
export function dailyPace(g: Cycle, x: Activity, forecast?: Outlook) {
  const days = g.days_total - g.days_elapsed + 1;
  if (
    !Number.isInteger(days) ||
    days < 1 ||
    days > g.days_total ||
    g.as_of < g.month_start ||
    g.as_of > g.month_end
  )
    return null;
  const sales = requirement(
    g.revenue.target,
    g.revenue.actual,
    x.today,
    days,
    x.recent,
    x.prior,
    forecast?.sales,
    revenuePath(g.revenue, g.days_elapsed, g.days_total)?.scheduled,
  );
  const profit = requirement(
    g.goal?.target ?? null,
    g.profit_so_far,
    x.todayProfit,
    days,
    x.recentProfit,
    x.priorProfit,
    forecast?.profit,
    revenuePath(
      { actual: g.profit_so_far, target: g.goal?.target ?? null, weights: null },
      g.days_elapsed,
      g.days_total,
    )?.scheduled,
  );
  if (!sales && !profit) return null;
  const ticket = x.orders > 0 && x.recent > 0 ? x.recent / x.orders : 0;
  return {
    forecast,
    uncertain:
      !!forecast &&
      !!(
        (sales?.left && (!forecast.sales || forecast.sales.weak)) ||
        (profit?.left && (!forecast.profit || forecast.profit.weak))
      ),
    date: g.as_of,
    start: g.month_start,
    end: g.month_end,
    choiceVersion: g.choiceVersion,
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
  economic?: number;
  safeProfit?: number;
  assigned: number;
  sample: number;
  wins: number;
  room: number;
  trial: boolean;
  routine: number;
  perSale: number;
};
export type TargetPlan = {
  trade?: { sales: number; profit: number; alternative: string };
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
  // Debits are actuals, even if the daily quota is already covered.
  for (const s of signals) {
    const mins = s.key === 'contacts' ? limits.contactMinutes : limits.addonMinutes;
    const cost = s.key === 'contacts' ? limits.contactCost : limits.addonCost;
    if (!Number.isSafeInteger(s.today) || s.today < 0) {
      plan.guard = plan.why = 'مصرف امروز مشخص نیست.';
      return plan;
    }
    plan.used += s.today * mins;
    plan.spent += s.today * cost;
  }
  const consumed = debits(limits.reserved, plan.spent, plan.used);
  if (consumed.cash > plan.spent || consumed.minutes > plan.used)
    plan.notes.push('منابع برنامه هفتگی امروز از ظرفیت آزاد کم شده است.');
  plan.spent = consumed.cash;
  plan.used = consumed.minutes;
  if (pace.forecast?.weekly?.interruption || pace.forecast?.weekly?.collapse)
    plan.guard = guard = pace.forecast.alarm || 'توقف غیرعادی فروش';
  if (pace.forecast?.coverage?.paused && !guard)
    plan.guard = guard = 'توقف فعالیت در هفته اخیر ثبت شده است. پیش از برنامه تازه، بازگشایی را بررسی کن.';
  if (pace.forecast?.holiday && !guard)
    plan.guard = guard = 'امروز در تقویم فروشگاه تعطیل است. ابتدا تاریخ و ساعت کار را بررسی کن.';
  if (guard) {
    plan.why = guard;
    return plan;
  }
  if (pace.uncertain) {
    plan.notes.push(
      'برآورد نامطمئن است. میانگین هفته فقط برای مقایسه است و برای اقدام، فروش و سود منظور نمی‌شود.',
    );
  }
  if (!sales && !profit) {
    plan.why = pace.uncertain
      ? 'تحقق سهم امروز نامطمئن است. قبل از تصمیم، مانده واقعی و سفارش‌های قطعی را بررسی کن.'
      : (pace.sales?.left ?? 0) + (pace.profit?.left ?? 0) > 0
        ? 'با برآورد فعلی، کار اضافه لازم نیست. سهم باقی‌مانده امروز را پیگیری کن.'
        : 'سهم امروز تأمین شده است. حاشیه سود و کیفیت تحویل را بررسی کن.';
    return plan;
  }
  const candidates = signals.flatMap((s) => {
    const label = work[s.key].title;
    const skip = (reason: string) => {
      plan.notes.push(label + ' · ' + reason);
      return [];
    };
    if (limits.unavailable?.includes(s.key)) return skip('طبق محدودیت مدیر کنار گذاشته شد.');
    if (blocked.includes(s.key))
      return skip('تصمیم توقف یا شواهد نامطلوب در مرور قبلی. ابتدا روش را بازبینی کن.');
    if (limits.caps?.[s.key])
      plan.notes.push(label + ' · با توجه به دو مرور اخیر، فقط یک اجرای اضافه مجاز است.');
    const minutes = s.key === 'contacts' ? limits.contactMinutes : limits.addonMinutes;
    const cost = s.key === 'contacts' ? limits.contactCost : limits.addonCost;
    if (
      ![
        minutes,
        cost,
        s.attempts,
        s.wins,
        s.today,
        s.routine,
        s.available,
        limits.budget,
        limits.minutes,
      ].every((n) => Number.isSafeInteger(n) && n >= 0) ||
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
    if (pace.uncertain && routine > 0)
      return skip('اول کارهای معمول امروز را کامل کن. سپس حداکثر یک آزمون اضافه را بسنج.');
    const room = Math.max(0, s.available - routine);
    if (!room) return skip('تمام ظرفیت برای کار معمول روز لازم است.');
    if (
      pace.uncertain &&
      (cost > 0 ||
        limits.minuteValue > 0 ||
        limits.minMargin > 0 ||
        (s.attempts >= 10 && (s.wins < 2 || s.profit <= 0)))
    )
      return skip('برای اقدام هزینه‌دار یا پرریسک، شواهد کافی نداریم.');
    const measured = !pace.uncertain && s.attempts >= 10 && s.wins >= 2;
    const perSale = measured ? Math.floor(s.goods / s.attempts) : 0;
    const net = measured ? Math.floor(s.profit / s.attempts) - cost : 0;
    if (measured && (net <= 0 || perSale <= 0 || 100 * net < limits.minMargin * perSale))
      return skip('سود پس از هزینه یا حاشیه سود کافی نیست.');
    if (
      !pace.uncertain &&
      !measured &&
      (cost > 0 || limits.minuteValue > 0 || limits.minMargin > 0 || !sales || profit > 0 || s.attempts >= 10)
    )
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
  // Enumerate each feasible dose (including zero). Each active channel pays its
  // routine overhead once. Never book revenue for attempts already made.
  const pools = candidates.map(({ s, minutes, cost, room, routine, perSale, net, measured }) => {
    const past = Math.max(0, s.today - s.routine);
    const value = minutes * limits.minuteValue;
    const need = measured
      ? Math.max(
          pos(sales / perSale),
          profit ? pos((profit + routine * (cost + value)) / Math.max(1, net - value)) : 0,
        )
      : pace.uncertain
        ? 1
        : 1;
    // A small gap may be met before the routine overhead, stress
    // scenario or opportunity cost becomes viable. Search through the
    // first viable quantity even if it exceeds the nominal need.
    const max = Math.min(
      need <= past ? 0 : Infinity,
      room,
      (limits.caps?.[s.key] ?? Infinity) - past,
      Math.floor((limits.minutes - plan.used) / minutes) - routine,
      cost ? Math.floor((limits.budget - plan.spent) / cost) - routine : Infinity,
    );
    const rows: Allocation[] = [];
    // One-sided Wilson lower bound, used only for stress-testing alternatives.
    const rate = s.wins / Math.max(1, s.attempts),
      z = 1.28,
      n0 = Math.max(1, s.attempts);
    const lower =
      (rate + (z * z) / (2 * n0) - z * Math.sqrt((rate * (1 - rate)) / n0 + (z * z) / (4 * n0 * n0))) /
      (1 + (z * z) / n0);
    const safety = Math.min(rate ? Math.max(0, lower / rate) : 0, limits.caution?.[s.key] ?? 1);
    for (let n = 1; n <= max; n++) {
      if (rows.length && n > need - past) break;
      const count = n + routine,
        amount = n * perSale,
        margin = n * net - routine * cost;
      if (measured && (margin <= 0 || 100 * margin < limits.minMargin * amount)) continue;
      const opportunity = count * minutes * limits.minuteValue;
      if (measured && (margin <= opportunity || 100 * (margin - opportunity) < limits.minMargin * amount))
        continue;
      const stressed = Math.floor(n * (net + cost) * safety - count * cost - opportunity);
      if (measured && stressed <= 0 && (cost > 0 || opportunity > 0)) continue;
      rows.push({
        safeProfit: stressed,
        economic: margin - opportunity,
        key: s.key,
        count,
        minutes: count * minutes,
        cost: count * cost,
        sales: amount,
        profit: margin,
        assigned: 0,
        sample: s.attempts,
        wins: s.wins,
        room,
        routine,
        trial: !measured,
        perSale,
      });
    }
    if (!rows.length)
      plan.notes.push(
        work[s.key].title +
          ' · ' +
          (need <= past
            ? 'تعداد امروز ثبت شد. خریدهای بعد از اجرا را بررسی کن.'
            : max < 1
              ? 'وقت یا بودجه باقی‌مانده کافی نیست.'
              : 'سود پس از هزینه کارهای معمول کافی نیست.'),
      );
    return rows;
  });
  const measured = pools.filter((r) => r.length && !r[0].trial);
  let best: Allocation[] = [];

  const better = (a: number[], b: number[]) => {
    for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return a[i] < b[i];
    return false;
  };
  // Anchor the band to the best feasible coverage, never to the last candidate.
  // This avoids cumulative drift and doesn't relax a profit-only or sales-only plan.
  const left = [undefined, ...(measured[0] ?? [])],
    right = [undefined, ...(measured[1] ?? [])];
  const choose = (reference?: { floor: number; coverage: number; gain: number; safe: number }) => {
    let rank: number[] | undefined;
    let rows: Allocation[] = [];
    for (const a of left)
      for (const b of right) {
        if (a && b && limits.noBundle) continue;
        const time = (a?.minutes ?? 0) + (b?.minutes ?? 0),
          cash = (a?.cost ?? 0) + (b?.cost ?? 0);
        if (plan.used + time > limits.minutes || plan.spent + cash > limits.budget) continue;
        const revenue = (a?.sales ?? 0) + (b?.sales ?? 0),
          gain = (a?.economic ?? 0) + (b?.economic ?? 0);
        const safe = (a?.safeProfit ?? 0) + (b?.safeProfit ?? 0);
        if (reference) {
          if (revenue < reference.floor) continue;
          const lost = reference.coverage - Math.min(sales, revenue);
          // Both estimated and stressed economic gains must clear the hurdle.
          const hurdle = Math.max(
            1,
            limits.minGain,
            Math.ceil(reference.gain * 0.01),
            Math.ceil(lost * 0.25),
          );
          if (lost > 0 && (gain - reference.gain < hurdle || safe - reference.safe < hurdle || safe <= 0))
            continue;
        }
        const gaps = [pos(sales - revenue), pos(profit - gain)];
        const score = [
          ...(reference == null ? gaps : gaps.reverse()),
          ...(limits.minuteValue > 0 && (gaps[0] || gaps[1]) ? [-Math.min(profit || gain, safe)] : [0]),
          limits.minuteValue * time,
          time,
          cash,
          -gain,
          -revenue,
          -Number(!!a && limits.preferred?.includes(a.key)) -
            Number(!!b && limits.preferred?.includes(b.key)),
          a ? 0 : 1,
        ];
        if (!rank || better(score, rank)) {
          rank = score;
          rows = [a, b].filter((v): v is Allocation => !!v);
        }
      }
    return rows;
  };
  const sum = (rows: Allocation[], field: 'sales' | 'economic') =>
    rows.reduce((n, r) => n + (r[field] ?? 0), 0);
  const strict = choose();
  best = strict;
  const coverage = Math.min(sales, sum(strict, 'sales'));
  const allowance = Math.floor((coverage * limits.flex) / 100);
  if (profit > sum(strict, 'economic') && allowance > 0) {
    const option = choose({
      floor: coverage - allowance,
      coverage,
      gain: sum(strict, 'economic'),
      safe: strict.reduce((n, r) => n + (r.safeProfit ?? 0), 0),
    });
    const extra = sum(option, 'economic') - sum(strict, 'economic');
    if (extra > 0) {
      best = option;
      plan.trade = {
        sales: coverage - Math.min(sales, sum(best, 'sales')),
        profit: extra,
        alternative: strict.map((l) => fa(l.count) + ' ' + work[l.key].unit).join(' و '),
      };
    }
  }
  if (!best.length) {
    const trial = pools.find((r) => r.length && r[0].trial)?.at(-1);
    if (trial) best = [trial];
  }
  for (const line of best) {
    line.assigned = Math.min(plan.residual, line.sales);
    plan.lines.push(line);
    plan.used += line.minutes;
    plan.spent += line.cost;
    plan.residual -= line.assigned;
    plan.profitResidual = Math.max(0, plan.profitResidual - (line.economic ?? line.profit));
  }
  const first = plan.lines[0];
  plan.why = first
    ? first.trial
      ? 'برای برآورد مالی شواهد کافی نداریم. فقط یک آزمون بدون هزینه مستقیم پیشنهاد می‌شود. هیچ درآمدی برای آن منظور نشده است.'
      : 'ترکیب‌های ممکن تماس و پیشنهاد مکمل با زمان و بودجه باقی‌مانده بررسی شد. اول کمترین کسری درآمد، سپس کمترین کسری سود اقتصادی پس از ارزش زمان و در تساوی، ریسک، زمان و هزینه بررسی می‌شود.'
    : 'با شرایط فعلی، اقدام قابل اتکایی برای پوشش این فاصله پیدا نشد. زمان، موجودی یا راه دیگری را بررسی کن.';
  if (plan.trade)
    plan.why =
      'با اجازه جابه‌جایی تا ' +
      fa(limits.flex) +
      '٪ از فروش اضافه قابل پوشش، در مقایسه با ' +
      plan.trade.alternative +
      '، ' +
      toman(plan.trade.sales) +
      ' کمتر از فاصله فروش پوشش می‌دهیم و ' +
      toman(plan.trade.profit) +
      ' سود اقتصادی بیشتر برآورد می‌شود. این انتخاب در برآورد محتاطانه پس از ارزش زمان هم از حد بهبود عبور کرد. برای اولویت مطلق درآمد، درصد را صفر کن.';
  if (first) plan.focus = work[first.key].focus;
  return plan;
}
export function dayBrief(d: TargetPlan) {
  const { pace: p, lines, guard } = d;
  const first = lines[0];
  const need = p.sales
    ? 'مانده از سهم امروز ' +
      toman(p.sales.left) +
      '، فروش اضافه نسبت به مبنا ' +
      toman(p.sales.extra) +
      ' · '
    : '';
  const profit = p.profit ? 'مانده سود امروز ' + toman(p.profit.left) + ' · ' : '';
  if (guard) return guard;
  return (
    (p.uncertain ? 'اطمینان به برآورد امروز پایین است. رقم اضافه صرفاً سناریوی هفته قبل است. ' : '') +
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
          : 'سهم پیشنهادی از فاصله فروش ' +
            toman(first.assigned) +
            '، سود اقتصادی احتمالی ' +
            toman(first.economic ?? first.profit) +
            '. ')
      : '') +
    d.why +
    (d.residual ? ' هنوز ' + toman(d.residual) + ' از فاصله فروش بدون برنامه است.' : '') +
    (d.profitResidual ? ' برای ' + toman(d.profitResidual) + ' از فاصله سود راهکار بیشتری لازم است.' : '')
  );
}

export function guardFor(x: Activity, recorded: boolean, loss: boolean, young: boolean) {
  if (!recorded)
    return 'روزهای بدون ثبت یا اختلاف صندوق را بررسی کن. تا تطبیق ارقام، برآورد اقدام متوقف است.';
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
    before.choiceVersion !== now.choiceVersion ||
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
    p.uncertain,
    line.safeProfit,
    p.forecast?.holiday,
    p.today,
    p.todayProfit,
    p.forecast?.sales?.point,
    p.forecast?.profit?.point,
    d.limits,
    p.start,
    p.end,
    p.horizon,
    p.choiceVersion,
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
    d.lines.map((v) => [
      v.key,
      v.count,
      v.minutes,
      v.cost,
      v.assigned,
      v.profit,
      v.sample,
      v.wins,
      v.perSale,
      v.routine,
    ]),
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
        ? 'تعهد اجرا شد اما تحقق هدف روز قابل تأیید نیست. نتیجه هر اقدام را با خریدهای مرتبط و هزینه آن جدا بررسی کن.'
        : 'سهم روز تأمین شده است. پیش از گسترش، همین روش را در روز مشابه و با ثبت هزینه بررسی کن.';
  return {
    sales: x.today,
    profit: x.todayProfit,
    recorded: x.recorded,
    salesGap: sales,
    profitGap: profit,
    costsKnown: x.costsKnown,
    hold,
    text:
      'پایان روز تعهد با هدف زمان پذیرش · ' +
      (sales === null ? '' : 'کسری درآمد ' + toman(sales) + ' · ') +
      (p.profit
        ? profit === null
          ? 'بهای خرید ناقص است. '
          : 'کسری سود فاکتورها ' + toman(profit) + ' · '
        : '') +
      next,
  };
}
