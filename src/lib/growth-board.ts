import { identity } from './growth-outcome.ts';
import type { TargetPlan } from './growth-target';
export const initiatives = {
  price: ['اصلاح قیمت', 'margin', '/pricing'],
  discount: ['کنترل تخفیف', 'margin', '/leaks'],
  training: ['آموزش فروشنده', 'team', '/growth#commit'],
  acquisition: ['جذب مشتری جدید', 'market', '/acquisition'],
  dormant: ['فروش کالای راکد', 'stock', '/pricing'],
  followup: ['پیگیری استعلام', 'orders', '/inquiries'],
  retention: ['حفظ مشتری', 'orders', '/customers'],
  supply: ['بهبود خرید از تأمین‌کننده', 'stock', '/leaks#costs-h'],
  orders: ['پیش‌فروش', 'strategy', '/preorders'],
  basket: ['بسته پیشنهادی', 'basket', '/basket'],
} as const;
export type Scenario = {
  title: string;
  minutes: number;
  cash: number;
  capital: number;
  sales: number;
  gross: number;
  down: number;
  separate: boolean;
};
export type Scenarios = Partial<Record<keyof typeof initiatives, Scenario>>;
export type Option = Scenario & {
  refusal?: string;
  key: string;
  focus: string;
  href: string;
  source: 'owner' | 'observed' | 'messages' | 'stock';
};
export type PlanRow = Option & { net: number; safe: number; reason: string };
export type Choice = {
  rows: PlanRow[];
  minutes: number;
  cash: number;
  capital: number;
  sales: number;
  net: number;
  safe: number;
};
export type BoardPolicy = {
  minutes: number;
  cash: number;
  capital: number;
  value: number;
  margin: number;
  gap: number;
  profitGap: number;
  flex: number;
  floor: number;
  blocked: string[];
  forbidden?: string[];
};
export function compareActions(options: Option[], policy: BoardPolicy) {
  const candidates = options.map((o) => {
    const net = o.gross - o.cash - o.minutes * policy.value;
    const safe = o.down - o.cash - o.minutes * policy.value;
    const reason =
      o.refusal ||
      (policy.blocked.includes(o.key)
        ? 'محدودیت امروز یا تصمیم توقف'
        : ![o.minutes, o.cash, o.capital, o.sales, o.gross, o.down].every(
              (n) => Number.isSafeInteger(n) && n >= 0,
            ) ||
            o.minutes <= 0 ||
            o.down > o.gross
          ? 'ورودی نامعتبر'
          : o.minutes > policy.minutes
            ? 'وقت کافی نیست'
            : o.cash > policy.cash
              ? 'بودجه اجرا کافی نیست'
              : o.capital > policy.capital
                ? 'سرمایه خرید کافی نیست'
                : safe <= 0
                  ? 'سود محتاطانه پس از ارزش زمان مثبت نیست'
                  : net * 100 < policy.margin * o.sales
                    ? 'حاشیه سود کافی نیست'
                    : !policy.profitGap && policy.gap > 0 && !o.sales
                      ? 'این روش کسری درآمد را کم نمی‌کند'
                      : '');
    return { ...o, net, safe, reason };
  });
  const available = candidates.filter((r) => !r.reason);
  const empty: Choice = { rows: [], minutes: 0, cash: 0, capital: 0, sales: 0, net: 0, safe: 0 };
  // Unknown overlap: compare separately. Only explicitly independent owner
  // scenarios may be combined. At most one data-derived bundle is used.
  const visit = (choose: (c: Choice) => void) => {
    function walk(i: number, c: Choice, auto: boolean) {
      if (!policy.forbidden?.includes(c.rows.map(identity).sort().join('|'))) choose(c);
      for (let j = i; j < available.length; j++) {
        const o = available[j],
          derived = o.source !== 'owner';
        if (
          c.rows.length &&
          ((!derived && !o.separate) ||
            c.rows.some((v) => v.source === 'owner' && !v.separate) ||
            (auto && derived))
        )
          continue;
        if (
          c.minutes + o.minutes > policy.minutes ||
          c.cash + o.cash > policy.cash ||
          c.capital + o.capital > policy.capital
        )
          continue;
        walk(
          j + 1,
          {
            rows: [...c.rows, o],
            minutes: c.minutes + o.minutes,
            cash: c.cash + o.cash,
            capital: c.capital + o.capital,
            sales: c.sales + o.sales,
            net: c.net + o.net,
            safe: c.safe + o.safe,
          },
          auto || derived,
        );
      }
    }
    walk(0, empty, false);
  };
  const coverage = (c: Choice) => Math.min(c.sales, policy.gap);
  const rank = (c: Choice, flex = false) => {
    const profit = Math.min(c.net, policy.profitGap),
      sales = coverage(c);
    return [
      ...(flex ? [profit, sales] : [sales, profit]),
      Math.min(c.safe, policy.profitGap || c.net),
      -c.minutes,
      -c.cash,
      -c.capital,
      c.net,
    ];
  };
  const better = (a: number[], b: number[]) => {
    const i = a.findIndex((v, i) => v !== b[i]);
    return i >= 0 && a[i] > b[i];
  };
  let strict: Choice = empty;
  visit((c) => {
    if (better(rank(c), rank(strict))) strict = c;
  });
  const fixed = strict as Choice;
  let best = fixed;
  if (policy.profitGap > fixed.net && policy.flex > 0)
    visit((c) => {
      const lost = coverage(fixed) - coverage(c);
      const hurdle = Math.max(1, policy.floor, Math.ceil(fixed.net * 0.01), Math.ceil(lost * 0.25));
      if (
        lost <= 0 ||
        lost > Math.floor((coverage(fixed) * policy.flex) / 100) ||
        c.net - fixed.net < hurdle ||
        c.safe - fixed.safe < hurdle
      )
        return;
      if (better(rank(c, true), rank(best, true))) best = c;
    });
  return { candidates, best, foregone: coverage(fixed) - coverage(best), policy };
}
export function dailyOption(day: TargetPlan): Option | null {
  const lines = day.lines;
  if (!lines.length || lines.some((r) => r.trial)) return null;
  const sum = (f: (r: (typeof lines)[number]) => number) => lines.reduce((v, r) => v + f(r), 0);
  const minutes = sum((r) => r.minutes),
    cash = sum((r) => r.cost);
  return {
    key: 'daily',
    focus: day.focus,
    href: '/growth#daily',
    source: 'observed',
    title: lines
      .map((l) => l.count.toLocaleString('fa-IR') + (l.key === 'contacts' ? ' تماس' : ' پیشنهاد مکمل'))
      .join(' و '),
    minutes,
    cash,
    capital: 0,
    sales: sum((r) => r.sales),
    gross: sum((r) => r.profit) + cash,
    down: sum((r) => r.safeProfit ?? 0) + cash + minutes * day.limits.minuteValue,
    separate: false,
  };
}
export function ownerOptions(scenarios: Scenarios) {
  const list: Option[] = [];
  for (const key of Object.keys(initiatives) as (keyof typeof initiatives)[]) {
    const s = scenarios[key];
    if (!s) continue;
    const [label, focus, href] = initiatives[key];
    list.push({ ...s, title: label + ' · ' + s.title, focus, href, key, source: 'owner' });
  }
  return list;
}
