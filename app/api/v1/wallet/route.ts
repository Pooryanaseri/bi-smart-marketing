import { api, uuidParam } from '@/lib/api';

/** GET /api/v1/wallet?customer_id= — balance (0 when the customer has no wallet yet). */
export const GET = api(async ({ req, db }) => {
  const customerId = uuidParam(req, 'customer_id')!;
  const w = (await db.query('SELECT id, balance, updated_at FROM public.wallet_accounts WHERE customer_id = $1', [customerId])).rows[0];
  return { customer_id: customerId, balance: w ? Number(w.balance) : 0, wallet_account_id: w?.id ?? null };
});
