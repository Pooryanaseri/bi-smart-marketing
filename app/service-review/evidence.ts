import type { PoolClient } from 'pg';
import { analyticsAsOf } from '@/lib/as-of';
import { getCallList } from '@/modules/calls';
import { todayContext } from '@/modules/acquisition/shop-floor';

export async function evidence(db: PoolClient) {
  const day = analyticsAsOf();
  const {limits} = await todayContext(db,day);
  const calls = limits.contacts || limits.noSms ? [] : await getCallList(db,day);
  const row = (await db.query(`select
    (select min(purchased_at) from public.v_valid_invoices where seller_id=app.current_seller_id()
      and status='completed' and purchased_at<=now()) sale,
    (select min(finished_at) from public.import_batches where seller_id=app.current_seller_id()
      and status in ('completed','completed_with_errors') and finished_at<=now() and coalesce((summary->>'inserted')::int,0)+coalesce((summary->>'updated')::int,0)>0) imported`)).rows[0];
  return {saleAt:row.sale as Date|null,importAt:row.imported as Date|null,new:Boolean(row.sale),partial:Boolean(row.imported),history:calls.some(c=>!!c.phone?.trim())};
}

export function nextStep(e: Awaited<ReturnType<typeof evidence>>) {
  if (e.history) return {url:'/?follow=1#calls-h',label:'فهرست امروز را باز کن و یک پیگیری ثبت کن.'};
  if (!e.new) return {url:'/sell',label:'اولین فروش واقعی را ثبت کن یا سابقه فروش را از فایل وارد کن.'};
  return {url:'/import#health-h',label:'امروز مخاطب مجاز در فهرست نیست. اتصال مشتری به فاکتور و اطلاعات تماس را بررسی کن.'};
}
