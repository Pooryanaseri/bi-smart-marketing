import type { PoolClient } from 'pg';
import type { Model } from './adaptive';
import type { capacityFor } from './daily';
export const tasks = {
  due: ['پاسخ به متقاضیان سررسیدشده', '/acquisition/hub#leads'],
  identity: ['اتصال مشتری به فاکتور', '/sell'],
  goal: ['تعیین هدف درآمد یا سود', '/goal'],
  trial: ['بازبینی مسیر معرفی', '/acquisition/outreach'],
  plan: ['پیگیری برنامه جذب', '/acquisition/plan'],
  return: ['پیگیری مشتریان نزدیک موعد خرید', '/#follow-up'],
  start: ['معرفی کم‌هزینه از طریق یک همکار', '/acquisition/outreach'],
  check: ['بررسی نتیجه و هزینه‌ها', '/value'],
  capture: ['ثبت اولین فروش یا ورود سابقه', '/import'],
  review: ['بازبینی مانع اجرا با مربی', '/growth'],
} as const;
type Task = keyof typeof tasks;
type Step = { task: Task; result: 'done' | 'blocked' | 'helpful' | 'failed'; age: number };
type State = {
  waiting: number;
  hold: string;
  hasGoal: boolean;
  covered: boolean;
  rest: number | null;
  net: number | null;
};
export function choose(
  m: Model,
  b: State,
  steps: Step[],
  plan: string | null,
  calls: number,
  observed: number,
) {
  const candidates: { key: Task; why: string; minutes: number; score: number }[] = [];
  function add(key: Task, why: string, minutes: number, base: number) {
    const past = steps.filter((s) => s.task === key);
    const score =
      base -
      minutes +
      Math.min(10, 5 * past.filter((s) => s.result === 'helpful').length) -
      Math.min(50, 25 * past.filter((s) => s.result === 'failed' || s.result === 'blocked').length);
    candidates.push({ key, why, minutes, score });
  }
  const weak = m.orders > 0 && m.linked * 2 < m.orders;
  if (b.waiting)
    add(
      'due',
      b.waiting.toLocaleString('fa-IR') +
        ' نفر موعد پاسخ دارند. پیش از هزینه جدید، وضعیت اولین نفر را مشخص کن.',
      5,
      500,
    );
  if (b.hold) add('trial', b.hold, 10, 400);
  if (weak)
    add(
      'identity',
      'بیش از نیمی از فاکتورها بی‌نام‌اند. در فروش بعدی با رضایت مشتری شناسه او را ثبت کن.',
      3,
      300,
    );
  if (!b.hasGoal) add('goal', 'برای سنجش فاصله تا هدف، مبلغ و دوره را مشخص کن.', 5, 240);
  if (!m.orders) add('capture', 'اگر سابقه داری، فایل فروش را وارد کن تا نقطه شروع روشن شود.', 10, 175);
  const repeat = ['regular', 'frequent'].includes(m.mode) && !weak;
  if (repeat && calls)
    add(
      'return',
      'برای اولین مشتری مجاز فهرست، نیاز فعلی را بپرس و نتیجه را ثبت کن.',
      5,
      b.covered ? 150 : 115,
    );
  if (!b.hold && !b.covered && plan) add('plan', plan, 10, 145);
  if (!b.covered && !b.hold && !plan && !weak)
    add(
      'start',
      m.mode === 'project'
        ? 'از یک همکار مکمل استعلام بگیر و زمان تصمیم را ثبت کن.'
        : 'از یک همکار اجازه معرفی بگیر. تا مشاهده خرید اول هزینه تازه نکن.',
      15,
      observed >= 15 && b.rest ? 130 : 100,
    );
  if (
    !steps.some((s) => s.task === 'review' && s.age === 0) &&
    steps.some((s) => s.age <= 2 && ['blocked', 'failed'].includes(s.result))
  )
    add('review', 'یک اقدام اخیر به مانع خورده است. علت را بررسی و حجم کار را کم کن.', 5, 190);
  add(
    'check',
    b.covered
      ? 'برآورد خرید قبلی فاصله هدف را پوشش می‌دهد. پیش از هزینه جدید نتیجه را کنترل کن.'
      : 'هزینه ثبت‌نشده و فاکتورهای منتسب را بررسی کن.',
    5,
    75,
  );
  return candidates.sort((a, b) => b.score - a.score).slice(0, 3);
}
export async function focus(
  db: PoolClient,
  day: string,
  m: Model,
  b: Awaited<ReturnType<typeof capacityFor>>,
  plan: string | null,
) {
  const steps = (
    await db.query<Step>(
      'select task,result,$1::date-day age from public.growth_steps where seller_id=app.current_seller_id() and day between $1::date-13 and $1::date order by day desc,task',
      [day],
    )
  ).rows;
  const calls = ['frequent', 'regular'].includes(m.mode)
    ? (await db.query('select count(*)::int n from public.call_list($1,5)', [day])).rows[0].n
    : 0;
  const [first, ...others] = choose(m, b, steps, plan, calls, b.rates.leads);
  const seen = steps.find((s) => s.age === 0 && s.task === first.key);
  const history = steps.filter((s) => s.task === first.key);
  const prior =
    (await db.query('select $1::date-min(day) age from public.growth_steps where seller_id=app.current_seller_id() and day<=$1::date', [day]))
      .rows[0].age ?? 0;
  return {
    day,
    first,
    others,
    seen,
    age: prior,
    history,
    steps,
    m,
    rates: b.rates,
    windowDays: b.windowDays,
    rest: b.rest,
    net: b.net,
  };
}
