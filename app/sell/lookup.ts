'use server';

import { saleClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';
import { lastPurchase } from '@/modules/quick-sale';

export type BirthdayGift = { token: string; pct: number; coupon: boolean; bundle: {id:string; name:string; price:number}[] | null };

/** One authenticated request for the two optional sale hints. */
export async function saleCustomerAction(phone: string) {
  const raw = String(phone ?? '').replace(FA_DIGITS, latinDigit);
  const number = raw.replace(/[^0-9+]/g, '');
  const claims = await saleClaims();
  if (!claims || !/^(\+98|98|0)?9\d{9}$/.test(number)) return { items: [], gift: null };
  const lookup = (db: import('pg').PoolClient) => /^98/.test(number) ? Promise.resolve([]) : lastPurchase(db, number);
  const birthday = async (db: import('pg').PoolClient) =>
    (await db.query<{gift: BirthdayGift | null}>('SELECT public.till_birthday($1) AS gift', [raw])).rows[0].gift;
  // Older databases may not yet have birthday offers. Keep the two hints independent on failure.
  try {
    return await withTenant(claims, async db => ({ items: await lookup(db), gift: await birthday(db) }));
  } catch {
    const items = await withTenant(claims, lookup).catch(() => []);
    const gift = await withTenant(claims, birthday).catch(() => null);
    return { items, gift };
  }
}
