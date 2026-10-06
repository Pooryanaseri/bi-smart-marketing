import { api } from '@/lib/api';

/** GET /api/v1/analytics/campaign-effectiveness — measured incremental net profit of every campaign (treatment vs control). */
export const GET = api(async ({ db }) => {
  const { rows } = await db.query(
    `SELECT c.id, c.name, c.objective, c.incentive_type, c.status, o.outcome, o.measured_at,
            (o.evidence ->> 'delta_net_profit')::numeric AS delta_net_profit,
            (o.evidence ->> 'incremental_net_profit')::numeric AS incremental_net_profit,
            (o.evidence ->> 'conversion_z_score')::numeric AS conversion_z_score,
            o.evidence
       FROM public.campaigns c JOIN public.action_outcome_logs o ON o.action_type = 'campaign' AND o.action_id = c.id
      ORDER BY o.measured_at DESC`);
  return { campaigns: rows };
});
