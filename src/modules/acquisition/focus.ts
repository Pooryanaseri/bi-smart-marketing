import { getCallList } from '../calls/index.ts';
import {road} from '../support/road.ts';
import {currentWork} from '../support/road.ts';
import { readStart } from './first-month.ts';
import { todayContext, lead, observed as receipts, personal, type Obstacle } from './shop-floor.ts';
import type { Limits } from '../../lib/growth-target';
import type { PoolClient } from 'pg';
import type { Model } from './adaptive';
import type { capacityFor } from './daily';
export const tasks = {
  due: ['جواب مشتری‌های منتظر را بده', '/acquisition/hub#leads'],
  identity: ['فروش بعدی را به نام مشتری ثبت کن', '/sell'],
  goal: ['هدف فروش یا سودت را مشخص کن', '/goal'],
  trial: ['نتیجه معرفی را ببین', '/acquisition/outreach'],
  plan: ['پیگیری برنامه جذب', '/acquisition/plan'],
  return: ['به مشتری قدیمی پیام بده', '/#follow-up'],
  start: ['معرفی کم‌هزینه از طریق یک همکار', '/acquisition/outreach'],
  check: ['بررسی نتیجه و هزینه‌ها', '/value'],
  capture: ['ثبت اولین فروش یا ورود سابقه', '/import'],
  review: ['مشکل کار قبلی را حل کن', '/growth'],
} as const;
type Task = keyof typeof tasks;
type Step = {
  obstacle?: Obstacle | null;
  task: Task;
  result: 'done' | 'blocked' | 'helpful' | 'failed';
  age: number;
};
type State = {
  rates?: { near: number; face: number | null };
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
  economics: Partial<Record<Task, { net: number; count: number }>> = {},
  limits: Limits = {},
) {
  const candidates: {
    key: Task;
    why: string;
    minutes: number;
    score: number;
    value: number | null;
    sample: number;
  }[] = [];
  function add(key: Task, why: string, minutes: number, base: number) {
    const past = steps.filter((s) => s.task === key);
    const mandatory = ['due', 'trial', 'identity', 'goal', 'capture', 'review', 'check'].includes(key);
    if (past.some((s) => s.age === 0)) return;
    const stuck = past.filter((s) => s.age <= 6 && ['failed', 'blocked'].includes(s.result)).length >= 2;
    if (!mandatory && stuck) return;
    if (key === 'return' && (limits.contacts || limits.noSms)) return;
    if (limits.minutes != null && minutes > limits.minutes) return;
    const record = economics[key];
    const sample = record?.count ?? 0;
    const value = record && sample >= 5 ? Math.round(record.net / sample) : null;
    const confidence = sample / (sample + 15);
    const limit = b.net || b.rest || Infinity;
    // A conservative, bounded preference by observed contribution per minute.
    // Never let an estimate override due commitments or quality controls.
    const benefit =
      value == null
        ? 0
        : Math.min(65, Math.log1p(Math.min(Math.abs(value), limit) / minutes) * 6 * confidence) *
          Math.sign(value);
    const score =
      benefit +
      base -
      minutes +
      Math.min(10, 5 * past.filter((s) => s.result === 'helpful').length) -
      Math.min(50, 25 * past.filter((s) => s.result === 'failed' || s.result === 'blocked').length);
    candidates.push({ key, why, minutes, score, value, sample });
  }
  const weak = m.orders > 0 && m.linked * 2 < m.orders;
  if (b.waiting)
    add('due', b.waiting.toLocaleString('fa-IR') + ' نفر منتظر جواب‌اند. از نفر اول شروع کن.', 5, 500);
  if (
    !b.waiting &&
    b.rates?.near &&
    ['project', 'once', 'rare'].includes(m.mode) &&
    !steps.some((s) => s.task === 'due' && s.age === 0)
  )
    add(
      'due',
      b.rates.near.toLocaleString('fa-IR') +
        ' مذاکره تا یک هفته آینده موعد تصمیم دارد. ' +
        (b.rates.face != null
          ? 'مبلغ پیشنهادهای ثبت‌شده ' + b.rates.face.toLocaleString('fa-IR') + ' تومان است. '
          : '') +
        'برای هر کدام گام بعد را طبق توافق مشخص کن. این مبلغ فروش نیست.',
      10,
      210,
    );
  if (b.hold) add('trial', b.hold, 10, 400);
  if (weak)
    add(
      'identity',
      'بیش از نیمی از فاکتورها بی‌نام‌اند. در فروش بعدی با رضایت مشتری شناسه او را ثبت کن.',
      3,
      300,
    );
  if (!b.hasGoal && m.orders) add('goal', 'برای سنجش فاصله تا هدف، مبلغ و دوره را مشخص کن.', 5, 240);
  if (!m.orders) add('capture', 'اگر سابقه داری، فایل فروش را وارد کن تا نقطه شروع روشن شود.', 10, 175);
  const repeat = ['regular', 'frequent'].includes(m.mode) && !weak;
  if (repeat && calls && !b.covered)
    add(
      'return',
      'برای اولین مشتری مجاز فهرست، نیاز فعلی را بپرس و نتیجه را ثبت کن.',
      5,
      b.covered ? 150 : 115,
    );
  if (!b.hold && !b.covered && plan) add('plan', plan, 10, 145);
  if (b.hasGoal && m.orders && !b.covered && !b.hold && !plan && !weak)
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
    add('review', 'کار قبلی پیش نرفت. اول یک قدم کوچک‌تر بردار.', 5, 190);
  if (
    m.orders &&
    (observed || steps.some((s) => s.age > 0 && s.result === 'done') || b.covered) &&
    !steps.some((s) => s.task === 'check' && s.age < 7 && ['done', 'helpful'].includes(s.result))
  )
    add(
      'check',
      b.covered
        ? 'با اطلاعات فعلی هدف پوشش دارد. پیش از هزینه جدید نتیجه را کنترل کن.'
        : 'ببین بعد از پیگیری کدام مشتری‌ها خرید کردند.',
      5,
      75,
    );
  const used = new Set(steps.filter((s) => s.age === 0).map((s) => s.task));
  const ranked = candidates.sort((a, b) => b.score - a.score);
  const remaining = Math.max(0, 3 - used.size);
  const short = steps.some((s) => s.age === 0 && s.obstacle === 'time');
  const chosen: typeof candidates = [];
  const costs: Record<Task, number> = {
    due: 5,
    identity: 3,
    goal: 5,
    trial: 10,
    plan: 10,
    return: 5,
    start: 15,
    check: 5,
    capture: 10,
    review: 5,
  };
  let minutes =
    (limits.minutes ?? Infinity) -
    steps.reduce(
      (sum, s) => sum + (s.age === 0 && ['done', 'helpful'].includes(s.result) ? costs[s.task] : 0),
      0,
    );
  for (const item of ranked) {
    if (chosen.length >= Math.min(short ? 1 : 3, remaining)) break;
    if (item.minutes > minutes) continue;
    chosen.push(item);
    minutes -= item.minutes;
  }
  return chosen;
}
export type ContactPlan = {
  context: Awaited<ReturnType<typeof todayContext>>;
  list: Awaited<ReturnType<typeof getCallList>>;
};
export async function focus(
  db: PoolClient,
  day: string,
  m: Model,
  b: Awaited<ReturnType<typeof capacityFor>>,
  plan: string | null,
  prepared?: ContactPlan,
) {
  const steps = (
    await db.query<Step>(
      'select task,result,obstacle,$1::date-day age from public.growth_steps where seller_id=app.current_seller_id() and day between $1::date-13 and $1::date order by day desc,task',
      [day],
    )
  ).rows;
  const context = prepared?.context ?? await todayContext(db, day);
  const team=b.ready&&(await db.query('select 1 from public.store_interviews where seller_id=app.current_seller_id() and started<app.day_start($1::date+1) limit 1',[day])).rowCount?await road(db,day):null;
  const start = !team && !plan && !b.waiting && !b.hold && !b.rates.near && !steps.some(s=>s.age===0)
    ? await readStart(db,day,m,context.limits,b.hasGoal,b.active) : null;
  const contacts = ['frequent', 'regular'].includes(m.mode) ? (prepared?.list ?? await getCallList(db, day, context)) : [];
  const calls = contacts.length;
  const performance = (
    await db.query(
      `
  with attempts as (select customer_id,min(called_at) at_time from public.call_logs
  where called_at>=app.day_start($1::date-104) and called_at<app.day_start($1::date-14)
  group by customer_id),
  contacted as (select a.customer_id,sum(v.net_profit) gain,
  bool_or(v.id is not null and (v.net_profit is null or not exists(select from public.invoice_items it where it.invoice_id=v.id)
  or exists(select from public.invoice_items it where it.invoice_id=v.id and coalesce(it.cost_price,0)<=0))) bad
  from attempts a left join public.v_valid_invoices v on v.customer_id=a.customer_id and v.status='completed'
  and v.purchased_at>=a.at_time and v.purchased_at<a.at_time+interval '14 days' group by 1),
  prior as (select review from public.acquisition_plans where closed is not null and closed>=app.day_start($1::date-365)
  and closed<app.day_start($1::date+1) and review->>'ready'='true' and review->>'sourceNet' is not null
  and (spec->>'channel'=coalesce((select spec->>'channel' from public.acquisition_plans where closed is null and ends>=$1::date limit 1),spec->>'channel')))
  select (select count(*)::int from contacted) calls,
  (select case when not coalesce(bool_or(bad),false) then coalesce(sum(gain),0)::float8 end from contacted) call_gain,
  coalesce(sum((review->>'people')::int),0)::int people,sum((review->>'sourceNet')::numeric)::float8 net from prior`,
      [day],
    )
  ).rows[0];
  const evidence = { net: performance.net, count: performance.people };
  const options = choose(
    m,
    b,
    steps,
    plan,
    calls,
    b.rates.leads,
    {
      ...(performance.call_gain != null
        ? { return: { net: performance.call_gain, count: performance.calls } }
        : {}),
      ...(performance.net != null ? { start: evidence, plan: evidence } : {}),
    },
    context.limits,
  );
  const first = options.at(0);
  const others = options.slice(1);
  const seen = steps.find((s) => s.age === 0 && s.task === first?.key);
  const history = steps.filter((s) => s.task === first?.key);
  const importPath = !m.orders && !team && !plan && !b.waiting && !b.hold
    ? (await db.query("select path from public.service_journeys where seller_id=app.current_seller_id() and path in ('history','partial') and delivered_at is null")).rows[0]?.path : null;
  return {
    horizon:b.horizon,trial:b.trial,canLaunch:b.ready&&b.canLaunch,
    team,shared:team?.last??await currentWork(db,day),
    start,
    waiting: b.waiting,
    hold: b.hold,
    day,
    store: context.store,
    limits: context.limits,
    follow: await receipts(db, day),
    inPlan: !!plan,
    request: first?.key === 'due' && !plan ? await lead(db, day) : null,
    customer: first?.key === 'return' ? await personal(db, day, context.name, contacts) : null,
    obstacle: steps.find(
      (s) =>
        s.age <= 2 &&
        s.result === 'blocked' &&
        (first?.key === 'review' || s.task === first?.key) &&
        (s.obstacle !== 'silent' || s.age === 0),
    )?.obstacle,
    first,
    others,
    seen,
    importPath,
    history,
    steps,
    m,
    rates: b.rates,
    windowDays: b.windowDays,
    rest: b.rest,
    net: b.net,
  };
}

export async function saveStep(db: PoolClient, task: string, result: string, obstacle: string|null = null) {
  if (!Object.hasOwn(tasks,task)) throw Error('کار روزانه معتبر نیست.');
  await db.query(`insert into public.growth_steps(task,result,obstacle) values($1,$2,$3)
    on conflict(seller_id,day,task) do update set result=excluded.result,obstacle=excluded.obstacle
    where (growth_steps.result,growth_steps.obstacle) is distinct from (excluded.result,excluded.obstacle)`,
    [task,result,obstacle]);
}
