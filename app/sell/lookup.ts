'use server';

import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';
import { lastPurchase } from '@/modules/quick-sale';

/** «تکرار خرید قبلی» on the sale page: the customer's last purchase for a full mobile number (owner and staff). */
export async function lastPurchaseAction(phone: string): Promise<{ product_id: string; qty: number; price: number }[]> {
  const claims = await getSessionClaims();
  if (!claims) return [];
  const p = String(phone ?? '').replace(FA_DIGITS, latinDigit).replace(/[^0-9+]/g, '');
  if (!/^(\+98|0)?9\d{9}$/.test(p)) return [];
  return withTenant(claims, (db) => lastPurchase(db, p));
}

export type BirthdayGift = { token: string; pct: number; coupon: boolean; bundle: {id:string; name:string; price:number}[] | null };
export async function birthdayGiftAction(phone: string): Promise<BirthdayGift | null> {
  const claims = await getSessionClaims();
  if (!claims) return null;
  return withTenant(claims, async db => (await db.query('SELECT public.till_birthday($1) AS gift', [phone.replace(FA_DIGITS, latinDigit)])).rows[0].gift);
}
