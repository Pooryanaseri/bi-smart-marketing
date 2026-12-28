import type { PoolClient } from 'pg';
import { getCallList, messageScript } from '../calls/index.ts';
import { getOwnTemplate } from '../messages/index.ts';
import { firstLead } from '../inquiries/due.ts';

export const obstacles = {
  time: ['وقت نکردم', 'فقط یک نفر را پیگیری کن. بقیه را برای فرصت بعد بگذار.'],
  words: ['نمی‌دانستم چه بگویم', 'از متن آماده استفاده کن و فقط نیاز فعلی مشتری را بپرس.'],
  silent: ['جواب نگرفتم', 'امروز دوباره پیام نده. زمان دیگری را با مشتری هماهنگ کن.'],
  forgot: ['یادم رفت', 'برای درخواست باز، گزینه پیگیری فردا را بزن تا به صف فردا برود.'],
  help: ['کمک می‌خواهم', 'موضوع را با پشتیبانت در میان بگذار.'],
} as const;
export type Obstacle = keyof typeof obstacles;
export { todayContext } from '../calls/context.ts';
// One customer, one first completed receipt after a recorded follow-up.
export async function observed(db: PoolClient, day: string) {
  return (
    await db.query<{ people: number; buyers: number; sales: number }>(
      `with contacts as (
 select customer_id,called_at t from public.call_logs where seller_id=app.current_seller_id() and outcome in ('messaged','reached','will_buy')
 union all select customer_id,followed_up_at from public.inquiries where seller_id=app.current_seller_id()
 union all select customer_id,created_at from public.acquisition_replies where seller_id=app.current_seller_id()
 ), people as (select k.customer_id,min(t) since from contacts k join public.customers c on c.id=k.customer_id and c.erased_at is null
 where t>=app.day_start($1::date-13) and t<app.day_start($1::date+1) and t<=now() group by 1)
 select count(*)::int people,count(b.id)::int buyers,coalesce(sum(b.sale),0)::float8 sales from people p left join lateral
 (select i.id,i.subtotal-i.discount_amount sale from public.v_valid_invoices i where i.seller_id=app.current_seller_id() and i.status='completed'
 and i.customer_id=p.customer_id and i.purchased_at>p.since and i.purchased_at<app.day_start($1::date+1) and i.purchased_at<=now() order by i.purchased_at,i.id limit 1)b on true`,
      [day],
    )
  ).rows[0];
}
export const lead = firstLead;
export async function quickLead(db: PoolClient, day: string, id: string, version: string, result: string) {
  if (!['answered', 'later', 'lost'].includes(result)) return false;
  await db.query('select pg_advisory_xact_lock(hashtextextended($1,86))', [id]);
  const x = await lead(db, day);
  if (!x || x.id !== id || x.version !== version) return false;
  if (result === 'answered') await db.query('select public.update_inquiry($1,null,true)', [id]);
  else
    await db.query(
      `insert into public.hub_contacts(inquiry_id,stage,due) values($1,$2,case when $2::text='later' then $3::date+1 end)
 on conflict(seller_id,inquiry_id) do update set stage=case when excluded.stage='lost' then 'lost' else hub_contacts.stage end,due=excluded.due,changed=clock_timestamp()`,
      [id, result === 'lost' ? 'lost' : 'later', day],
    );
  return true;
}
export async function personal(db: PoolClient, day: string, name: string, contacts?: Awaited<ReturnType<typeof getCallList>>) {
  const [row] = contacts ?? await getCallList(db, day);
  if (!row) return null;
  return {
    id: row.customer_id,
    code: row.code,
    phone: row.phone,
    text: messageScript(row.name, name, row.favourite, await getOwnTemplate(db, 'personal')),
  };
}
