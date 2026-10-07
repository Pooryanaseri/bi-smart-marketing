import { api, num, uuidBody } from '@/lib/api';
import { redeemPoints } from '@/modules/loyalty';

/** POST /api/v1/loyalty/redeem { customer_id, points } — points become wallet credit; Idempotency-Key is the ledger key. */
export const POST = api(async ({ req, db, body }) => ({
  redemption: await redeemPoints(db, uuidBody(body, 'customer_id')!, num(body, 'points', { required: true, min: 1, integer: true })!,
    `api:${req.headers.get('idempotency-key')}`),
}));
