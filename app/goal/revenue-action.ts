'use server';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';
import { getSessionClaims } from '@/lib/auth';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { setRevenueGoal } from '@/modules/goals';
import { parseAmount } from '@/modules/wallet';

export async function revenueGoalAction(data: FormData) {
  return guarded(async () => {
    const claims = await getSessionClaims('/goal');
    if (claims?.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند هدف درآمد را ثبت کند.');
    const quick = data.has('quickStore');
    if (
      quick &&
      (data.get('quickStore') !== claims.seller_id ||
        data.get('quickDay') !== businessToday() ||
        businessToday() !== analyticsAsOf())
    )
      throw Error('فروشگاه یا تاریخ تغییر کرده است.');
    const h = Number(data.get('horizon'));
    const target = parseAmount(String(data.get('target') ?? ''));
    if (![3, 6, 12].includes(h) || !Number.isSafeInteger(target) || target <= 0 || target > 1e13)
      throw new Error('دوره و مبلغ هدف درآمد را بررسی کنید.');
    await withTenant(claims, async (db) => {
      if (quick) {
        await db.query('select pg_advisory_xact_lock(hashtextextended($1,86))', [claims.seller_id]);
        if (
          (
            await db.query(
              'select 1 from public.revenue_goals where horizon_months=$1 and $2::date between month_start and month_end',
              [h, analyticsAsOf()],
            )
          ).rowCount
        )
          throw Error('این دوره هدف دارد. برای تغییر، بخش هدف را باز کن.');
      }
      await setRevenueGoal(db, analyticsAsOf(), h, target);
    });
    revalidatePath('/');
    revalidatePath('/goal');
    if (quick) redirect('/');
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
