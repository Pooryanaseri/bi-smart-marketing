import { api, page } from '@/lib/api';

const STATUSES = new Set(['review', 'registered', 'qualified', 'rewarded', 'rejected', 'expired', 'reversed']);

/** GET /api/v1/referrals?status=&limit=&offset= — referral logs (PDF columns) with fraud score and reasons. */
export const GET = api(async ({ req, db }) => {
  const { limit, offset } = page(req);
  const s = req.nextUrl.searchParams.get('status');
  const { rows } = await db.query(
    `SELECT id, referrer_id, referee_id, referral_code, status, first_order_id, reward_for_referrer, reward_for_referee,
            fraud_score, fraud_reasons, approved_at, rewarded_at, expires_at, review_note, created_at, updated_at
       FROM public.referral_logs WHERE $1::text IS NULL OR status = $1 ORDER BY created_at DESC LIMIT $2 OFFSET $3`,
    [s && STATUSES.has(s) ? s : null, limit, offset]);
  return { referrals: rows, limit, offset };
});
