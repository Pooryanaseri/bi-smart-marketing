import type { PoolClient } from 'pg';
import { toLatinDigits } from '../../lib/digits.mjs';
export const results = {
  retry: 'پاسخ نداد، مرور داخلی',
  agreed: 'موعد جدید با رضایت مشتری',
  closed: 'پیگیری تمام شد',
  lost: 'انصراف یا لغو رضایت',
  sold: 'خرید با فاکتور',
};
export type Visit = {
  id: string;
  seq: number;
  due: string;
  state: keyof typeof results | 'open' | 'linked';
  customer: string | null;
  code: string | null;
  matched: boolean;
  late: boolean;
  active: boolean;
};
export async function appointments(
  db: PoolClient,
  day: string,
  customer: string | null = null,
  id: string | null = null,
) {
  if (!(await db.query("select to_regclass('public.work_followups') ok")).rows[0].ok) return [];
  return (
    await db.query<Visit>(
      `with queue as (
 select w.id,coalesce(e.seq,0) seq,coalesce(e.due,w.appointment) d,coalesce(e.state,'open') state,
 c.id customer,c.code,v.id is not null matched,coalesce(e.state not in ('closed','lost','sold'),true) active
 from public.shop_work w
 left join lateral(select * from public.work_followups f where f.seller_id=w.seller_id and f.work_id=w.id order by seq desc limit 1)e on true
 left join public.work_followups l on l.work_id=w.id and l.seller_id=w.seller_id and l.seq=0
 left join public.customers c on c.id=l.customer_id and c.seller_id=w.seller_id and c.erased_at is null
 left join public.v_valid_invoices v on v.seller_id=w.seller_id and v.id=e.invoice_id and v.status='completed'
 where w.seller_id=app.current_seller_id() and w.appointment is not null and w.result='done' and ($2::uuid is null or c.id=$2) and ($3::uuid is null or w.id=$3))
 select *,d::text due,active and d<=$1::date late from queue order by active desc,d,id`,
      [day, customer, id],
    )
  ).rows;
}
export async function attach(db: PoolClient, id: string, form: FormData) {
  const code = String(form.get('customerCode') ?? '').trim();
  if (!code) return;
  if (form.get('consent') !== 'yes') throw Error('برای اتصال به پرونده رضایت بگیر یا کد را خالی بگذار.');
  const r = await db.query(
    `insert into public.work_followups(work_id,seq,state,customer_id)
 select $1,0,'linked',id from public.customers where seller_id=app.current_seller_id() and erased_at is null and code=$2`,
    [id, code],
  );
  if (r.rowCount !== 1) throw Error('کد پرونده معتبر نیست. برای یادآوری داخلی، کد را خالی بگذار.');
}
export async function finishVisit(db: PoolClient, day: string, id: string, seq: number, form: FormData) {
  await db.query('select pg_advisory_xact_lock(hashtextextended($1,94))', [id]);
  const [v] = await appointments(db, day, null, id);
  const state = String(form.get('state'));
  if (!v?.active || seq !== v.seq || !Object.hasOwn(results, state))
    throw Error('این پیگیری تغییر کرده است. صفحه را تازه کن.');
  let invoice = null,
    days = null;
  if (state === 'retry' || state === 'agreed') {
    const raw = toLatinDigits(String(form.get('days') ?? '')).trim();
    if (!/^\d{1,3}$/.test(raw) || +raw < 1 || +raw > 365)
      throw Error('فاصله تا موعد بعد را بین ۱ تا ۳۶۵ روز تعیین کن.');
    days = +raw;
  }
  if (state === 'sold') {
    const no = String(form.get('receipt') ?? '').trim();
    const sales = await db.query(
      `select i.id from public.v_valid_invoices i join public.shop_work w on w.seller_id=i.seller_id and w.id=$1
 where i.seller_id=app.current_seller_id() and i.status='completed' and i.order_number=$2 and i.purchased_at>=w.opened and i.purchased_at<=now() and ($3::uuid is null or i.customer_id=$3)
 and not exists(select from public.work_followups f where f.invoice_id=i.id)`,
      [id, no, v.customer],
    );
    if (!no || sales.rowCount !== 1) throw Error('شماره فاکتور معتبر، مرتبط و استفاده‌نشده را وارد کن.');
    invoice = sales.rows[0].id;
  }
  await db.query(
    'insert into public.work_followups(work_id,seq,state,due,invoice_id) values($1,$2,$3,$4::date+$5::int,$6)',
    [id, seq + 1, state, day, days, invoice],
  );
}
