import {launchReady} from './launch.ts';
import type { PoolClient } from 'pg';
import { getActiveGoal } from '@/modules/goals';
import { readBalance } from './balance';
import { exhausted, assess, results, type Trial } from '../hub/routes';
import { coach } from '@/lib/acquisition-plan';
import { currentPlan, progress } from './plan';

export async function storeGoal(db: PoolClient, day: string) {
  return getActiveGoal(db, day);
}
export function mainTrial(rows: Trial[]) {
  const order = [
    'unknown',
    'cost',
    'stock',
    'loss',
    'pending',
    'link',
    'fix',
    'early',
    'ready',
    'move',
    'wait',
    'repeat',
  ];
  return rows
    .filter((x) => x.active)
    .sort((a, b) => order.indexOf(assess(a).status) - order.indexOf(assess(b).status))[0];
}
export async function capacityFor(
  db: PoolClient,
  day: string,
  g: Awaited<ReturnType<typeof getActiveGoal>>,
  rows?: Trial[],
) {
  const b = await readBalance(db, day, g);
  const history = rows ?? (await results(db));
  const t = mainTrial(history);
  const hold =
    t && exhausted(t, history)
      ? 'دو تلاش ناموفق ثبت شده. این مسیر را متوقف کن و محل معرفی را تغییر بده.'
      : t && !['ready', 'repeat'].includes(assess(t).status)
        ? t.outlet + ' · ' + assess(t).message
        : '';
  return {
    ...b,
    horizon:g.horizon,
    ready:await launchReady(db),
    canLaunch: g.revenue.target == null,
    waiting: b.rates.waiting,
    anchor: b.active
      ? ['launch', b.active.started, b.active.target, g.goal?.target].join('/')
      : [g.month_start, g.month_end, g.revenue.target, g.goal?.target].join('/'),
    hold,
  };
}
export async function daily(
  db: PoolClient,
  day: string,
  goal: Awaited<ReturnType<typeof getActiveGoal>>,
  rows?: Trial[],
  selected: string | null = null,
  plansReady = true,
) {
  const b = await capacityFor(db, day, goal, rows);
  const p = plansReady ? await currentPlan(db, day, false, selected) : null;
  const live = p ? await progress(db, p.id) : null;
  const facts = live?.facts ?? null;
  const report = p && facts ? coach(p.spec, facts, p.days, p.reach, p.spent, b) : null;
  return { b, p, facts, live, report };
}
