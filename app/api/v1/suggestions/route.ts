import { api, page } from '@/lib/api';

const STATUSES = new Set(['draft', 'pending_approval', 'approved', 'scheduled', 'executed', 'rejected', 'expired', 'cancelled']);

/** GET /api/v1/suggestions?status=&limit=&offset= */
export const GET = api(async ({ req, db }) => {
  const { limit, offset } = page(req);
  const s = req.nextUrl.searchParams.get('status');
  const status = s && STATUSES.has(s) ? s : null;
  const { rows } = await db.query(
    `SELECT id, customer_id, product_id, engine, suggestion_type, title, description, reason_code, reason_metadata_json AS evidence,
            expected_revenue, expected_cost, expected_net_profit, risk_level, recommended_channel, recommended_incentive,
            ladder_step, status, campaign_id, expires_at, created_at
       FROM public.smart_suggestions WHERE $1::text IS NULL OR status = $1
      ORDER BY created_at DESC LIMIT $2 OFFSET $3`, [status, limit, offset]);
  return { suggestions: rows, limit, offset };
});
