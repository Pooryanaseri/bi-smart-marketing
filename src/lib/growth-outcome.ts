import type { Journal, Past, Plan } from '../modules/coaching';
import type { Allocation, Pace } from './growth-target';
import type { Choice, Option } from './growth-board';
import type { ReviewFacts } from './growth-review';
import { plusDays } from './coaching.mjs';

export function identity(row: Pick<Option, 'key' | 'title'>) {
  const text = row.title
    .normalize('NFKC')
    .replace(/[يى]/g, 'ی')
    .replace(/ك/g, 'ک')
    .replace(/[\p{M}ـ]/gu, '')
    .replace(/[^\p{L}\p{N}]/gu, '')
    .replace(/[۰-۹٠-٩]/g, (d) => String(d.charCodeAt(0) % 16))
    .toLowerCase();
  return (
    row.key +
    ':' +
    (['buy', 'sms'].includes(row.key) ? '' : row.key === 'daily' ? text.replace(/\d/g, '') : text)
  );
}
export function promiseFor(p: Pace, plan: Choice | Allocation[], gap?: number, profitGap?: number) {
  const week = !Array.isArray(plan);
  const base = (metric: 'sales' | 'profit', today: number) => {
    const f = p.forecast?.[metric];
    if (!f || f.weak) return null;
    return Math.round(Math.max(today, f.point) + (week ? f.week - f.point : 0));
  };
  const keys = week ? plan.rows.map((r) => r.key) : plan.map((l) => l.key);
  const source = week
    ? plan.rows.every((r) => r.source === 'owner')
      ? 'owner'
      : plan.rows.some((r) => r.source === 'owner')
        ? 'mixed'
        : 'auto'
    : 'auto';
  return {
    week,
    keys: keys.sort(),
    source,
    choiceVersion: p.choiceVersion,
    start: p.start,
    end: p.end,
    target: p.target,
    profitGoal: p.profitGoal,
    salesModel: p.forecast?.sales?.name,
    profitModel: p.forecast?.profit?.name,
    baseSales: base('sales', p.today),
    baseProfit: base('profit', p.todayProfit),
    gap: gap ?? p.sales?.extra ?? 0,
    profitGap: profitGap ?? p.profit?.extra ?? 0,
    sales: week ? plan.sales : plan.reduce((s, l) => s + l.sales, 0),
    net: week ? plan.net : plan.reduce((s, l) => s + (l.economic ?? l.profit), 0),
    minutes: week ? plan.minutes : plan.reduce((s, l) => s + l.minutes, 0),
    cash: week ? plan.cash : plan.reduce((s, l) => s + l.cost, 0),
    trial: !week && plan.some((l) => l.trial),
  };
}
export type PromiseRecord = ReturnType<typeof promiseFor>;
export function costConflict(r: Pick<ReviewFacts, 'components' | 'actualMinutes' | 'extraCost'>) {
  const sum = (field: 'minutes' | 'cash') =>
    (r.components ?? []).reduce((s, c) => s + (c.data?.[field] ?? 0), 0);
  return (
    (r.extraCost != null && r.extraCost < sum('cash')) ||
    (r.actualMinutes != null && r.actualMinutes < sum('minutes'))
  );
}
export function totals(whole: number | undefined, last: number | undefined, shared: boolean) {
  if (whole != null && last != null && (shared ? whole !== last : whole < last))
    throw new Error('هزینه یا زمان کل دوره با هفته پایانی سازگار نیست. هر مبلغ را فقط یک بار حساب کن.');
  return shared ? (whole ?? last) : whole;
}
type Basis = Pick<
  Plan,
  | 'forecastRecord'
  | 'portfolio'
  | 'metric'
  | 'initial'
  | 'minuteValue'
  | 'started'
  | 'due'
  | 'done'
  | 'target'
>;
export type ResourceDay = { day: string; cash: number; minutes: number };

export function sumResourceDays(rows: ResourceDay[]) {
  if (!rows.length) throw Error('حداقل یک روز را با هزینه و زمان آن وارد کن.');
  const cash=rows.reduce((s,r)=>s+r.cash,0),minutes=rows.reduce((s,r)=>s+r.minutes,0);
  if(!Number.isSafeInteger(cash)||cash>1e14||!Number.isSafeInteger(minutes)||minutes>1000000)
    throw Error('مبلغ یا زمان واردشده را بررسی کن.');
  return {cash,minutes};
}
// A complete ledger is optional; partial allocations must never release capacity.
export function resourceLedger(rows: ResourceDay[], start: string, end: string, cash?: number, minutes?: number) {
  if (!rows.length) return undefined;
  if (cash == null || minutes == null || new Set(rows.map(r => r.day)).size !== rows.length ||
      rows.some(r => !/^\d{4}-\d{2}-\d{2}$/.test(r.day) || !Number.isFinite(Date.parse(r.day)) || new Date(r.day).toISOString().slice(0,10) !== r.day || r.day < start || r.day > end ||
        !Number.isSafeInteger(r.cash) || r.cash < 0 || !Number.isSafeInteger(r.minutes) || r.minutes < 0) ||
      rows.reduce((n,r) => n+r.cash,0) !== cash || rows.reduce((n,r) => n+r.minutes,0) !== minutes)
    throw new Error('جمع منابع روزانه باید دقیقاً برابر هزینه و زمان کل باشد.');
  return rows;
}
export function matureReview(due: string, closed: string) { return closed > due; }

type Facts = ReviewFacts & Partial<Pick<Past['review'], 'result' | 'finalDay'>>;
export function outcome(a: Basis & { closed?: string }, r: Facts) {
  const f = a.forecastRecord;
  const exclude = (reason: string) => ({ reason, win: false }) as const;
  if (a.closed && !matureReview(a.due, a.closed)) return exclude('مرور زودهنگام');
  if (a.closed && !r.result?.pace) return exclude('هدف نامعلوم');
  if (!f) return exclude('بدون پیش‌بینی ثبت‌شده');
  if (f.trial) return exclude('آزمون بدون برآورد');
  if (!a.started || !a.due || a.due !== plusDays(a.started, f.week ? 6 : 0)) return exclude('تاریخ ناسازگار');
  const end = r.observation;
  if (
    f.week
      ? !a.initial?.reliable ||
        a.initial.asOf !== plusDays(a.started, -1) ||
        !end?.reliable ||
        end.revisedStart ||
        end.asOf !== a.due
      : !r.finalDay?.costsKnown || !r.finalDay.recorded
  )
    return exclude('دوره ناتمام یا داده نامعتبر');
  if (r.impact?.warning && /ارسال هم‌زمان کمپین|تفاوت تخفیف/.test(r.impact.warning))
    return exclude('تغییر تخفیف یا ارسال هم‌زمان');
  if (r.disrupted?.trim() || r.campaign || r.impact?.kind === 'paired')
    return exclude('عامل هم‌زمان یا ارزیابی مجزا');
  if (r.components?.some((c) => c.issue)) return exclude('مقایسه گروه‌ها نامعتبر');
  if (a.done !== a.target || !(a.target > 0) || r.components?.some((c) => !c.complete))
    return exclude('اجرای ناقص');
  const p = r.result?.pace;
  if (
    r.result &&
    (!p || (p.choiceVersion??null)!==(f.choiceVersion??null) || p.start !== f.start || p.end !== f.end || p.target !== f.target || p.profitGoal !== f.profitGoal)
  )
    return exclude('هدف تغییر کرده یا قابل تأیید نیست');
  if (costConflict(r)) return exclude('هزینه یا زمان ناسازگار');
  const sales = f.week ? (end?.sales ?? (a.metric === 'goods' ? end?.amount : null)) : r.finalDay?.sales;
  const profit = f.week ? end?.profit : r.finalDay?.profit;
  const cash = r.extraCost,
    minutes = r.actualMinutes,
    rate = a.minuteValue ?? 0;
  if (
    cash == null ||
    minutes == null ||
    cash < 0 ||
    minutes < 0 ||
    rate < 0 ||
    ![cash, minutes, rate].every(Number.isSafeInteger)
  )
    return exclude('هزینه یا زمان نامعلوم');
  if (
    f.baseSales == null ||
    f.baseProfit == null ||
    sales == null ||
    profit == null ||
    ![f.baseSales, f.baseProfit, f.sales, f.net, sales, profit, f.gap, f.profitGap].every(Number.isFinite)
  )
    return exclude('مبنای پیش‌بینی یا نتیجه ناقص');
  const actual = Math.round(sales - f.baseSales),
    net = Math.round(profit - f.baseProfit - cash - minutes * rate);
  const residual = Math.max(0, f.gap - actual),
    profitResidual = Math.max(0, f.profitGap - net);
  const over = cash > f.cash || minutes > f.minutes;
  const negative =
    !!(f.week && a.initial?.profit != null && profit - cash - minutes * rate < a.initial.profit) ||
    !!r.components?.some((c) => c.net != null && c.net <= 0) ||
    r.impact?.status === 'loss';
  const win =
    !over &&
    !negative &&
    actual >= f.sales &&
    net >= f.net &&
    net > 0 &&
    (f.gap > residual || f.profitGap > profitResidual);
  return { reason: '', win, actual, net, residual, profitResidual, over, negative };
}
export function reserve(j: Pick<Journal, 'history' | 'active' | 'outcomeHistory'>, date: string) {
  let cash = 0,
    minutes = 0,
    capital = 0,
    dailyCash = 0,
    dailyMinutes = 0;
  for (const h of [...(j.outcomeHistory ?? j.history), ...(j.active ? [j.active] : [])]) {
    if (!h.portfolio || !h.started || date < h.started) continue;
    const r = 'review' in h ? (h as Past).review : undefined;
    const end = 'closed' in h ? (h as Past).closed : h.due;
    if (date > end && date !== h.started) continue;
    // Without dated evidence, reserve the whole uncertain amount on each possible
    // consumption day (including a late review). Do not pretend it was spent on day one.
    let ledger: ResourceDay[] | undefined;
    try { ledger = resourceLedger(r?.resourceDays ?? [], h.started, end, r?.extraCost, r?.actualMinutes); }
    catch { /* Invalid legacy data cannot release capacity. */ }
    if (ledger?.length) {
      const day = ledger.find(v => v.day === date);
      cash += day?.cash ?? 0;
      minutes += day?.minutes ?? 0;
      capital += h.portfolio.rows.reduce((n,row) => n+(row.capital ?? 0),0);
      continue;
    }
    const rows = h.portfolio.rows.filter(
      (row) =>
        !r ||
        r.components?.some((c) => c.key === row.key && (c.complete || c.data)) ||
        (!r.components?.length && h.done > 0) ||
        r.extraCost == null || r.actualMinutes == null,
    );
    let spent = 0,
      time = 0;
    for (const row of rows) {
      const data = r?.components?.find((c) => c.key === row.key)?.data;
      const c = data?.cash ?? row.cash ?? 0,
        t = data?.minutes ?? row.minutes ?? 0;
      if (row.key === 'daily' && date === h.started) {
        dailyCash += c;
        dailyMinutes += t;
      } else {
        cash += c;
        minutes += t;
      }
      spent += c;
      time += t;
      capital += row.capital ?? 0;
    }
    cash += Math.max(0, (r?.extraCost ?? 0) - spent);
    minutes += Math.max(0, (r?.actualMinutes ?? 0) - time);
  }
  return { cash, minutes, capital, dailyCash, dailyMinutes };
}
export function debits(x: ReturnType<typeof reserve> | undefined, cash: number, minutes: number) {
  return {
    cash: (x?.cash ?? 0) + Math.max(cash, x?.dailyCash ?? 0),
    minutes: (x?.minutes ?? 0) + Math.max(minutes, x?.dailyMinutes ?? 0),
  };
}
