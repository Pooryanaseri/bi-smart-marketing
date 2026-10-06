import { api } from '@/lib/api';

/** GET /api/v1/customers/{id}/recommendations — open and past smart suggestions for the customer, with evidence. */
export const GET = api(async ({ db, params }) => {
  const { rows } = await db.query(
    `SELECT id, suggestion_type, title, description, reason_code, reason_metadata_json AS evidence, product_id,
            expected_net_profit, risk_level, recommended_channel, recommended_tone, recommended_incentive, ladder_step,
            status, expires_at, created_at
       FROM public.smart_suggestions WHERE customer_id = $1 ORDER BY created_at DESC LIMIT 50`, [params.id]);
  return { recommendations: rows };
});
