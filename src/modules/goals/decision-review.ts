import type { PoolClient } from 'pg';
import type { PortfolioOffer } from '@/lib/goal-portfolio.mjs';
import type { GoalStatus } from '@/modules/goals';
import { revenuePath, revenueScenarios } from '../../lib/revenue-path.mjs';
import { pendingSuggestionFilter } from '../suggestions/index.ts';

export async function getDecisionInputs(db: PoolClient, gap: number, cash = Infinity, minMargin = 0, kinds?: string[]) {
  const settings = (await db.query<{minutes:number|null; remaining:number|null; messaging_enabled:boolean}>(`
    SELECT (SELECT owner_minutes_per_day FROM public.analytics_settings) AS minutes,
      EXISTS (SELECT 1 FROM public.messaging_settings WHERE messaging_enabled) AS messaging_enabled,
      (public.marketing_budget_status() ->> 'remaining')::float8 AS remaining`)).rows[0];
  const budget = Math.min(cash, settings.remaining ?? Infinity);
  const limits = { budget, minutes: settings.minutes, messagingEnabled: settings.messaging_enabled };
  if (!limits.messagingEnabled) return { ...limits, offers: [] as PortfolioOffer[] };
  const { rows } = await db.query<PortfolioOffer>(`
    WITH candidates AS MATERIALIZED (
      SELECT s.seller_id,s.id,s.title,least($1::numeric,s.expected_revenue) AS coverage,s.customer_id AS customer,s.product_id AS product,
        s.expected_revenue::float8 AS revenue,s.expected_net_profit::float8 AS profit,s.expected_cost::float8 AS cost, stock.units AS stock
      FROM public.smart_suggestions s JOIN public.customers c ON c.seller_id=s.seller_id AND c.id=s.customer_id
      LEFT JOIN public.products p ON p.seller_id=s.seller_id AND p.id=s.product_id
      LEFT JOIN LATERAL (
        SELECT coalesce(sum(e.quantity),0)::int AS units FROM public.inventory_events e
        WHERE e.seller_id=s.seller_id AND e.product_id=s.product_id
      ) stock ON true
      WHERE ${pendingSuggestionFilter} AND s.expected_net_profit>0 AND s.expected_revenue>0 AND s.expected_cost>=0
        AND ($4::text[] IS NULL OR s.suggestion_type = ANY($4::text[]))
        AND ($2::numeric IS NULL OR s.expected_cost <= $2)
        AND 100*s.expected_net_profit >= $3::numeric*s.expected_revenue
        AND NOT c.archived_for_marketing AND (s.product_id IS NULL OR (p.is_active AND stock.units>0))
        AND s.recommended_channel = 'sms' AND c.consent_sms AND nullif(btrim(c.phone),'') IS NOT NULL
        AND c.erased_at IS NULL AND c.sms_undeliverable_at IS NULL
        AND NOT app.in_global_holdout(s.seller_id, c.id)
        AND NOT EXISTS (
          SELECT 1 FROM public.action_kind_switches k
          WHERE k.seller_id = s.seller_id AND k.kind = s.suggestion_type AND NOT k.enabled
        )
    ), contactable AS MATERIALIZED (
      SELECT seller_id,customer FROM (SELECT DISTINCT seller_id,customer FROM candidates) recipients
      WHERE NOT app.is_fatigued(seller_id,customer,now())
    ), eligible AS (
      SELECT c.* FROM candidates c JOIN contactable USING (seller_id,customer)
    ), leaders AS (
      SELECT id FROM eligible ORDER BY coverage DESC,profit DESC,id LIMIT 12
    ), per_customer AS (
      SELECT DISTINCT ON (customer) id,coverage,profit FROM eligible
      ORDER BY customer,coverage DESC,profit DESC,id
    ), customers AS (
      SELECT id FROM per_customer ORDER BY coverage DESC,profit DESC,id LIMIT 12
    )
    SELECT id,title,customer,product,revenue,profit,cost,stock FROM eligible
    WHERE (SELECT count(*) FROM eligible) <= 16 OR id IN (SELECT id FROM leaders UNION ALL SELECT id FROM customers)
    ORDER BY id`, [gap, Number.isFinite(budget) ? budget : null, minMargin, kinds ?? null]);
  return { ...limits, offers: rows };

}

export function goalGap(goal: GoalStatus) {
  const path = revenuePath(goal.revenue, goal.days_elapsed, goal.days_total);
  const scenario = revenueScenarios(goal.revenue, goal.days_elapsed, goal.days_total);
  return {path,scenario,gap:scenario?.recent.gap ?? path?.remaining ?? 0};
}

export async function goalDecisionContext(db: PoolClient, goal: GoalStatus, cash = Infinity, minMargin = 0, kinds?: string[]) {
  const {path,scenario,gap} = goalGap(goal);
  const inputs = await getDecisionInputs(db, gap, cash, minMargin, kinds);
  return { path, scenario, gap, inputs };
}
