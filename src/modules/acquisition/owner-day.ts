import type { PoolClient } from 'pg';
import { getActiveGoal, type GoalStatus } from '@/modules/goals';
import { model } from './adaptive';
import { results } from '../hub/routes';
import { daily } from './daily';
import { focus, tasks, type ContactPlan } from './focus';
import { work } from '../support/road';

// Both the home screen and the assistant use the same store, day, goal and work assignment.
export async function ownerDay(db: PoolClient, day: string, goal?: GoalStatus, prepared?: ContactPlan) {
  const adaptive = await model(db, day);
  const rows = await results(db);
  const { b, report, p } = await daily(db, day, goal ?? (await getActiveGoal(db, day)), rows);
  const priority = await focus(db, day, adaptive, b, report?.action ?? null, prepared);
  return { adaptive, rows, b, report, p, priority };
}

type Priority = Awaited<ReturnType<typeof focus>>;
export function ownerAction(data: Priority) {
  const { shared, day, team, start, first } = data;
  if (!data.waiting && !data.hold) {
    if (shared && (!shared.result || shared.closedDay === day)) {
      const by = shared.target === 'support' ? 'پشتیبان' : 'صندوق';
      const status = !shared.result ? 'در دست اجرا' : shared.result === 'done' ? 'انجام شد' : 'متوقف شد';
      return {
        kind: 'team',
        title: work[shared.task][0],
        summary: by + ' · ' + status + ' · ' + work[shared.task][0],
      };
    }
    if (team?.f.session)
      return {
        kind: 'meeting',
        title: work[team.next][0],
        summary: 'هماهنگی با پشتیبان · ' + work[team.next][0],
      };
    if (data.importPath && !team && !data.inPlan && !data.m.orders && !data.steps.some((s) => s.age === 0))
      return {
        kind: 'import',
        title: data.importPath === 'partial' ? 'اول یک نمونه از دفتر را وارد کن' : 'سابقه فروش را وارد کن',
      };
    if (start) return { kind: 'start', title: start.action?.text ?? start.stage };
  }
  if (first) return { kind: 'task', title: tasks[first.key][0] };
  return { kind: 'idle', title: data.waiting ? 'رسیدگی به مشتریان منتظر پاسخ' : data.hold || '' };
}
