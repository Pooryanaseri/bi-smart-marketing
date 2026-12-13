'use server';

import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { guarded } from '@/lib/flash';
import { withTenant } from '@/lib/db';
import { toLatinDigits } from '@/lib/digits.mjs';

export async function saveLoyaltyRules(form: FormData) {
  return guarded(() => saveRules(form));
}

async function saveRules(form: FormData) {
  const claims = await getSessionClaims('/settings');
  if (!claims || claims.seller_role !== 'owner') throw new Error('تغییر قوانین باشگاه در اختیار مالک فروشگاه است.');

  const read = (name: string) => toLatinDigits(String(form.get(name) ?? '').trim()).replace(/٫/g, '.');
  const money = /^(?:\d{1,12}|\d{1,3}(?:[,٬]\d{3}){1,3})(?:\.\d{1,2})?$/;
  const integer = /^(?:\d{1,10}|\d{1,3}(?:[,٬]\d{3}){1,3})$/;
  const earn = read('earn'), value = read('value'), minimum = read('minimum');
  const points = read('pointsCap'), discount = read('discountCap');
  const amount = (s: string) => s.replace(/[,٬]/g, '');
  const validPoints = (s: string) => integer.test(s) && Number(amount(s)) > 0 && Number(amount(s)) <= 2147483647;
  if (!money.test(earn) || Number(amount(earn)) <= 0 || !money.test(value) || Number(amount(value)) <= 0 ||
      !validPoints(minimum) || (points !== '' && !validPoints(points)) || (discount !== '' && !money.test(discount))) {
    redirect('/settings?msg=loyalty-invalid#loyalty-rules');
  }

  await withTenant(claims, db => db.query(
    `INSERT INTO public.loyalty_programs
       (seller_id, toman_per_point, point_value_toman, min_redeem_points, max_points_per_invoice, max_discount_per_invoice)
     VALUES ($1, $2, $3, $4, $5, $6)
     ON CONFLICT (seller_id) DO UPDATE SET toman_per_point = excluded.toman_per_point,
       point_value_toman = excluded.point_value_toman, min_redeem_points = excluded.min_redeem_points,
       max_points_per_invoice = excluded.max_points_per_invoice, max_discount_per_invoice = excluded.max_discount_per_invoice`,
    [claims.seller_id, amount(earn), amount(value), amount(minimum), amount(points) || null, amount(discount) || null]));
  revalidatePath('/settings');
  revalidatePath('/sell');
  redirect('/settings?msg=loyalty-saved#loyalty-rules');
}
