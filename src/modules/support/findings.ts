import { activeAnalysisSummary } from '@/modules/goals';
import type { PoolClient } from 'pg';
import { rankedFindings, priority, type Entry } from './finding';
export async function findings(db: PoolClient, today: string, coachOnly = false) {
  const exists = (await db.query("SELECT to_regclass('public.business_findings') IS NOT NULL ok")).rows[0].ok;
  if (!exists) return null;
  const all = (
    await db.query<Entry>(
      `select id,origin,author=app.current_user_id() mine,shared,body,revision,saved::text from public.business_findings where seller_id=app.current_seller_id() order by saved desc,id`,
    )
  ).rows;
  const rows = all.filter((r) => r.body.kind !== 'intro');
  const introductions = all.filter((r) => r.body.kind === 'intro');
  const signal = rows.length
    ? (
        await db.query(
          "select answers->>'evidence' signal from public.store_interviews where seller_id=app.current_seller_id() and started<app.day_start($1::date+1) order by started desc,id desc limit 1",
          [today],
        )
      ).rows[0]?.signal
    : null;
  const goal = rows.some((r) => r.body.stage !== 'closed' && r.body.impact !== 'other')
    ? await activeAnalysisSummary(db, today)
    : null;
  return {
    introductions,
    rows: [...rankedFindings(rows, today, goal), ...rows.filter((r) => r.body.stage === 'closed')],
    top: priority(
      coachOnly ? rows.filter((r) => r.origin === 'support') : rows,
      today,
      signal ?? 'unknown',
      goal,
    ),
  };
}
