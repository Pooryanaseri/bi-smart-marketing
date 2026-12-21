'use server';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';
import { getSessionClaims } from '@/lib/auth';
import { analyticsAsOf } from '@/lib/as-of';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { setRevenueGoal } from '@/modules/goals';
import { parseAmount } from '@/modules/wallet';

export async function revenueGoalAction(data: FormData) {
  return guarded(async () => {
    const claims = await getSessionClaims('/goal');
    if (claims?.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند هدف درآمد را ثبت کند.');
    const h = Number(data.get('horizon'));
    const target = parseAmount(String(data.get('target') ?? ''));
    if (![3, 6, 12].includes(h) || !Number.isSafeInteger(target) || target <= 0 || target > 1e13)
      throw new Error('دوره و مبلغ هدف درآمد را بررسی کنید.');
    await withTenant(claims, (db) => setRevenueGoal(db, analyticsAsOf(), h, target));
    revalidatePath('/');
    revalidatePath('/goal');
    redirect(`/goal?h=${h}&goal=revenue#revenue-goal`);
  });
}

export async function choosePrimary(data: FormData) {
  return guarded(async () => {
    const c = await getSessionClaims('/goal');
    if (c?.seller_role !== 'owner' || data.get('store') !== c.seller_id)
      throw new Error('حساب یا فروشگاه تغییر کرده است.');
    const h = Number(data.get('h'));
    await withTenant(c, (db) =>
      db.query('select public.choose_coaching_goal($1,$2,$3,$4)', [
        h,
        analyticsAsOf(),
        data.get('start'),
        data.get('version'),
      ]),
    );
    for (const path of ['/', '/goal', '/growth', '/assistant', '/support']) revalidatePath(path);
    redirect('/goal?h=' + h);
  });
}
