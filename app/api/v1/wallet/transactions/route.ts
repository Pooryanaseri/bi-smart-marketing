import { api, page, uuidParam } from '@/lib/api';

/** GET /api/v1/wallet/transactions?customer_id=&limit=&offset= — the ledger, newest first. */
export const GET = api(async ({ req, db }) => {
  const customerId = uuidParam(req, 'customer_id')!;
  const { limit, offset } = page(req);
  const { rows } = await db.query(
    `SELECT t.id, t.transaction_type, t.direction, t.amount, t.balance_after, t.remaining_amount, t.reason,
            t.source_entity_type, t.source_entity_id, t.expires_at, t.consumed_at, t.reversal_of_transaction_id, t.created_at
       FROM public.wallet_transactions t JOIN public.wallet_accounts a ON a.id = t.wallet_account_id
      WHERE a.customer_id = $1 ORDER BY t.seq DESC LIMIT $2 OFFSET $3`, [customerId, limit, offset]);
  return { customer_id: customerId, transactions: rows, limit, offset };
});
