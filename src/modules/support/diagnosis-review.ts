import type { PoolClient } from 'pg';
import { getActiveGoal } from '@/modules/goals';
import { getInventoryIntelligence, summarizeInventory } from '@/modules/inventory';
import { revenuePath } from '@/lib/revenue-path.mjs';
import { faToman, faDate, faInt } from '@/lib/format';
import { diagnose, type Warning } from './diagnosis';

// Optional analysis must not block a manual interview or the case history.
async function optional<T>(db: PoolClient, read: () => Promise<T>) {
  await db.query('SAVEPOINT diagnosis_read');
  try {
    return await read();
  } catch (error) {
    await db.query('ROLLBACK TO SAVEPOINT diagnosis_read');
    console.warn('Diagnosis read unavailable', (error as { code?: string })?.code);
    return null;
  } finally {
    await db.query('RELEASE SAVEPOINT diagnosis_read');
  }
}
export async function reviewEvidence(db: PoolClient, day: string, coach: boolean) {
  const check = await optional(db, () => diagnose(db, day));
  if (!check) return { level: 'unavailable', alerts: [] as Warning[], missing: [] as string[] };
  const missing: string[] = [];
  if (coach && check.level === 'comparable') {
    const inventory = await optional(db, async () =>
      summarizeInventory((await getInventoryIntelligence(db, day)).rows),
    );
    if (!inventory) missing.push('موجودی');
    else if (inventory.deadStock > 0)
      check.alerts.push({
        topic: 'stale',
        title: 'موجودی راکد',
        example: faInt(inventory.deadStock) + ' قلم راکد در گزارش موجودی',
        metric: 'تعداد اقلام راکد',
        action: 'موجودی واقعی و تاریخ آخرین فروش این کالاها را بررسی کنید.',
      });
    const g = await optional(db, () => getActiveGoal(db, day));
    if (!g) missing.push('هدف درآمد');
    else {
      const p = revenuePath(g.revenue, g.days_elapsed, g.days_total);
      if (p && p.shortfall > 0)
        check.alerts.push({
          topic: 'sales',
          title: 'فاصله تا سهم درآمد پایان امروز',
          example:
            faToman(p.shortfall) +
            ' تا سهم پایان امروز باقی مانده است. ممکن است ثبت فروش روز کامل نشده باشد.',
          metric: 'فاصله از درآمد برنامه‌ریزی‌شده',
          action: 'پس از بستن صندوق، فروش قطعی را با سهم روز مقایسه کنید.',
        });
    }
    for (const a of check.alerts) a.example = faDate(day) + ' · ' + a.example;
  }
  return { ...check, missing };
}
