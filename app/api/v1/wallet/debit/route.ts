import { api, num, str, uuidBody } from '@/lib/api';

/** POST /api/v1/wallet/debit { customer_id, amount, reason, invoice_id? } — any member (checkout); never more than the balance or the invoice. */
export const POST = api(async ({ req, db, body }) => {
  const { rows } = await db.query('SELECT public.wallet_debit($1, $2, $3, $4, $5) AS r', [
    uuidBody(body, 'customer_id'), num(body, 'amount', { required: true, min: 1 }), str(body, 'reason', { required: true, max: 300 }),
    uuidBody(body, 'invoice_id', false), `api:${req.headers.get('idempotency-key')}`]);
  return { transaction: rows[0].r };
});
