import { api, str, uuidBody } from '@/lib/api';
import { registerReferral } from '@/modules/referral';

/** POST /api/v1/referrals/register { customer_id, referral_code } — at sign-up; fraud scored; Idempotency-Key is the ledger key. */
export const POST = api(async ({ req, db, body }) => ({
  referral: await registerReferral(db, uuidBody(body, 'customer_id')!, str(body, 'referral_code', { required: true, max: 40 })!,
    `api:${req.headers.get('idempotency-key')}`),
}));
