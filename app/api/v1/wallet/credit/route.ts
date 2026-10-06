import { api, ApiError, num, str, uuidBody } from '@/lib/api';

/** POST /api/v1/wallet/credit { customer_id, amount, reason, expires_at? } — owner only; Idempotency-Key is the ledger key. */
export const POST = api(async ({ req, db, body }) => {
  const expires = str(body, 'expires_at');
  if (expires && Number.isNaN(Date.parse(expires))) throw new ApiError(422, 'invalid_request', 'expires_at باید تاریخ ISO باشد.');
  const { rows } = await db.query('SELECT public.wallet_credit($1, $2, $3, $4, $5) AS r', [
    uuidBody(body, 'customer_id'), num(body, 'amount', { required: true, min: 1 }), str(body, 'reason', { required: true, max: 300 }),
    expires, `api:${req.headers.get('idempotency-key')}`]);
  return { transaction: rows[0].r };
}, { owner: true });
