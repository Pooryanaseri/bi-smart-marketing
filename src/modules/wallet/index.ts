import type { PoolClient } from 'pg';
import { FA_DIGITS, latinDigit } from '../../lib/digits.mjs';

/** Wallet ledger (migration 0023, PDF §12). Every rule lives in SQL; this module only reads and forwards. */
export type WalletTxType = 'credit' | 'debit' | 'expire' | 'reversal';

export interface WalletTx {
  id: string;
  type: WalletTxType;
  direction: 1 | -1;
  amount: number;
  balanceAfter: number;
  remaining: number | null;
  reason: string;
  source: string;
  expiresAt: string | null;
  reversalOf: string | null;
  reversed: boolean;
  createdAt: string;
}

export interface Wallet { balance: number; transactions: WalletTx[] }

export async function getWallet(db: PoolClient, customerId: string, limit = 20): Promise<Wallet> {
  const acc = (await db.query('SELECT id, balance FROM public.wallet_accounts WHERE customer_id = $1', [customerId])).rows[0];
  if (!acc) return { balance: 0, transactions: [] };
  const { rows } = await db.query(
    `SELECT t.id, t.transaction_type, t.direction, t.amount, t.balance_after, t.remaining_amount, t.reason,
            t.source_entity_type, t.expires_at, t.reversal_of_transaction_id, t.created_at,
            EXISTS (SELECT 1 FROM public.wallet_transactions r WHERE r.reversal_of_transaction_id = t.id) AS reversed
       FROM public.wallet_transactions t WHERE t.wallet_account_id = $1 ORDER BY t.seq DESC LIMIT $2`, [acc.id, limit]);
  return {
    balance: Number(acc.balance),
    transactions: rows.map((r) => ({
      id: r.id, type: r.transaction_type, direction: r.direction, amount: Number(r.amount), balanceAfter: Number(r.balance_after),
      remaining: r.remaining_amount === null ? null : Number(r.remaining_amount), reason: r.reason, source: r.source_entity_type,
      expiresAt: r.expires_at, reversalOf: r.reversal_of_transaction_id, reversed: r.reversed, createdAt: r.created_at,
    })),
  };
}

export async function creditWallet(db: PoolClient, customerId: string, amount: number, reason: string, expiresAt: Date | null, key: string) {
  return (await db.query('SELECT public.wallet_credit($1, $2, $3, $4, $5) AS r', [customerId, amount, reason, expiresAt, key])).rows[0].r;
}

export async function reverseWalletTx(db: PoolClient, txId: string, reason: string, key: string) {
  return (await db.query('SELECT public.wallet_reverse($1, $2, $3) AS r', [txId, reason, key])).rows[0].r;
}

export const WALLET_TX_LABEL: Record<WalletTxType, string> = {
  credit: 'شارژ', debit: 'برداشت (خرید)', expire: 'انقضا', reversal: 'برگشت',
};

export const WALLET_SOURCE_LABEL: Record<string, string> = {
  manual: 'دستی', campaign: 'کمپین', suggestion: 'پیشنهاد هوشمند', invoice: 'فاکتور', system: 'سیستم',
};

/** "۱۲۰٬۰۰۰" or "120,000" → 120000; anything else → NaN. */
export function parseAmount(raw: string): number {
  const ascii = raw.trim()
    .replace(FA_DIGITS, latinDigit)
    .replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)))
    .replace(/[,٬،\s]/g, '');
  // amounts are numeric(14): more than 14 digits would overflow in the database, so it is not a readable amount
  return /^\d+$/.test(ascii) && ascii.replace(/^0+(?=\d)/, '').length <= 14 ? Number(ascii) : Number.NaN;
}
