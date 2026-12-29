import { installed } from '@/modules/support/reviews';
import { pendingSuggestionFilter } from '@/modules/suggestions';
import type { PoolClient } from 'pg';
import { buildDayPlan, type DayPlan } from '@/lib/dayplan.mjs';
import type { GoalStatus } from '@/modules/goals';

/**
 * «برنامه امروز» (migration 0145): today's actions toward the goal, from what the app already prepared — pending
 * suggestions that give no money away, the win-back campaign, today's calls, the till add-on — with the profit each is
 * expected to bring (the goal's own lever estimates, GR-09) and how much of today's need they cover. The owner approves
 * the no-money ones with one tap; each still goes through its own function and gates.
 */
export interface TodayPlan extends DayPlan { needed: number | null; source: 'goal' | 'normal'; approved: { at: string; expected: number; items: number } | null }

export async function getDayPlan(db: PoolClient, asOf: string, month: GoalStatus, callsToday: number): Promise<TodayPlan> {
  const lever = (k: string) => month.proposal.levers.find((l) => l.key === k);
  const goalNeed = month.goal && month.state !== 'reached' ? Number(month.per_day_needed ?? month.remaining ?? 0) : null;
  const normal = Number(month.proposal.run_rate) / Math.max(1, Number(month.proposal.days));
  const needed = goalNeed != null && goalNeed > 0 ? goalNeed : normal > 0 ? Math.round(normal) : null;
  const source: 'goal' | 'normal' = goalNeed != null && goalNeed > 0 ? 'goal' : 'normal';

  const repeat = !['rare','project','once'].includes((await db.query("select app.growth_model($1::date)->>'mode' mode",[asOf])).rows[0].mode);
  const coached=await installed(db)&&(await db.query("SELECT app.review_authority()='support' coached")).rows[0].coached
  const allowed=coached?" and exists(select from public.coach_reviews r where r.kind='smart_suggestions' and r.id=s.id and r.seller_id=s.seller_id and r.state='ready' and app.review_live(r.reviewer,r.authority) and r.body->'terms'=app.review_terms(to_jsonb(s)))":""
  const suggestions = (await db.query(`SELECT s.id, s.title || coalesce(' · ' || nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), '') AS title,
      s.expected_net_profit AS expected
    FROM public.smart_suggestions s LEFT JOIN public.customers cu ON cu.seller_id = s.seller_id AND cu.id = s.customer_id
    WHERE ${pendingSuggestionFilter} AND (s.suggestion_type not in ('winback','reactivation','second_purchase') or ${repeat ? 'true' : 'false'}) AND coalesce(s.recommended_incentive, 'none') = 'none' AND s.expected_net_profit > 0 ${allowed}
    ORDER BY s.expected_net_profit DESC LIMIT 10`)).rows.map((r) => ({ id: r.id as string, title: r.title as string, expected: Number(r.expected) }));
  const review = (await db.query(`SELECT (SELECT count(*) FROM public.smart_suggestions s WHERE ${pendingSuggestionFilter} AND (s.suggestion_type not in ('winback','reactivation','second_purchase') or ${repeat ? 'true' : 'false'})
      AND coalesce(s.recommended_incentive, 'none') <> 'none')
    + (SELECT count(*) FROM public.campaigns WHERE status = 'pending_approval') AS n`)).rows[0].n;

  // the win-back campaign: once a month at most (no other one prepared or sent in the last 30 days)
  const wb = repeat && lever('winback');
  const recentWinback = (await db.query(`SELECT 1 FROM public.campaigns WHERE inclusion_rules ->> 'source' = 'money_finder'
      AND created_at > now() - interval '30 days' LIMIT 1`)).rowCount;
  const winback = !coached && wb && Number(wb.monthly) > 0 && !recentWinback ? { expected: Number(wb.monthly), people: Number(wb.people ?? 0) } : null;

  const cl = lever('calls');
  const calls = cl && callsToday > 0 ? { count: callsToday, expected: callsToday * Number(cl.rate ?? 0) * Number(cl.per_buyer ?? 0) } : null;

  const tl = lever('till');
  const top = (await db.query(`SELECT a.name AS with, r.name AS product FROM public.till_addon_rules() r JOIN public.products a ON a.id = r.antecedent_id
     ORDER BY r.confidence * r.unit_profit DESC LIMIT 1`)).rows[0];
  const till = tl && top && Number(tl.monthly) > 0 ? { expected: Number(tl.monthly) / 26, with: top.with, product: top.product } : null;

  const plan = buildDayPlan({ needed, source, suggestions, review: Number(review), winback, calls: coached?null:calls, till:coached?null:till });
  const done = (await db.query('SELECT approved_at, expected, jsonb_array_length(items) AS n FROM public.day_plans WHERE day = $1::date', [asOf])).rows[0];
  return { ...plan, needed, source, approved: done ? { at: done.approved_at, expected: Number(done.expected), items: done.n } : null };
}
