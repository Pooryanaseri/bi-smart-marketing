import type { PoolClient } from 'pg';
import type { PortfolioOffer } from '@/lib/goal-portfolio.mjs';
import type { GoalStatus } from '@/modules/goals';
import { revenuePath, revenueScenarios } from '../../lib/revenue-path.mjs';
import { pendingSuggestionFilter } from '../suggestions/index.ts';

export async function getDecisionInputs(db: PoolClient, gap: number, cash = Infinity, minMargin = 0) {
  const settings = (await db.query<{minutes:number|null; remaining:number|null}>(`
    SELECT (SELECT owner_minutes_per_day FROM public.analytics_settings) AS minutes,
      (public.marketing_budget_status() ->> 'remaining')::float8 AS remaining`)).rows[0];
  const budget = Math.min(cash, settings.remaining ?? Infinity);
  const { rows } = await db.query<PortfolioOffer>(`
    WITH shortlist AS (
      SELECT s.id,s.title,s.customer_id AS customer,s.product_id AS product,
        s.expected_revenue::float8 AS revenue,s.expected_net_profit::float8 AS profit,s.expected_cost::float8 AS cost, stock.units AS stock
      FROM public.smart_suggestions s JOIN public.customers c ON c.seller_id=s.seller_id AND c.id=s.customer_id
      LEFT JOIN public.products p ON p.seller_id=s.seller_id AND p.id=s.product_id
      LEFT JOIN LATERAL (
        SELECT coalesce(sum(e.quantity),0)::int AS units FROM public.inventory_events e
        WHERE e.seller_id=s.seller_id AND e.product_id=s.product_id
      ) stock ON true
      WHERE ${pendingSuggestionFilter} AND s.expected_net_profit>0 AND s.expected_revenue>0 AND s.expected_cost>=0
        AND ($2::numeric IS NULL OR s.expected_cost <= $2)
        AND 100*s.expected_net_profit >= $3::numeric*s.expected_revenue
        AND NOT c.archived_for_marketing AND (s.product_id IS NULL OR (p.is_active AND stock.units>0))
        AND s.recommended_channel IN ('sms','email') AND (CASE s.recommended_channel WHEN 'sms' THEN c.consent_sms WHEN 'email' THEN c.consent_email ELSE false END)
      ORDER BY least($1::numeric,s.expected_revenue) DESC,s.expected_net_profit DESC,s.id LIMIT 12
    )
    SELECT * FROM shortlist ORDER BY id`, [gap, Number.isFinite(budget) ? budget : null, minMargin]);
  return { offers: rows, budget, minutes: settings.minutes };

}

export async function goalDecisionContext(db: PoolClient, goal: GoalStatus, cash = Infinity, minMargin = 0) {
  const path = revenuePath(goal.revenue, goal.days_elapsed, goal.days_total);
  const scenario = revenueScenarios(goal.revenue, goal.days_elapsed, goal.days_total);
  const gap = scenario?.recent.gap ?? path?.remaining ?? 0;
  const inputs = await getDecisionInputs(db, gap, cash, minMargin);
  return { path, scenario, gap, inputs };
}
