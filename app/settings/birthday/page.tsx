import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { listSellProducts } from '@/modules/quick-sale';
import { PlanForm } from './plan-form';

async function save(data:FormData) {
  'use server';
  const claims=await getSessionClaims('/settings');
  if (claims?.seller_role!=='owner') redirect('/');
  const groups=[data.getAll('group0'),data.getAll('group1'),data.getAll('group2')].filter(g=>g.length);
  await withTenant(claims,db=>db.query('SELECT public.save_birthday_plan($1,$2,$3,$4)',[data.has('active'),Number(data.get('pct')),Number(data.get('days')),JSON.stringify(groups)]));
  redirect('/settings/birthday?saved=1');
}
export default async function Settings({searchParams}:{searchParams:Promise<{saved?:string}>}) {
  const claims=await getSessionClaims('/settings');
  if (claims?.seller_role!=='owner') redirect('/');
  const info=await withTenant(claims,async db=>({
    plan:(await db.query('SELECT public.birthday_plan() AS plan')).rows[0].plan,
    metrics:(await db.query(`SELECT coalesce((SELECT max_discount_pct FROM public.messaging_settings LIMIT 1),0)::float8 cap,
    coalesce(avg(total_amount),0)::float8 average FROM public.v_valid_invoices WHERE status='completed' AND purchased_at>now()-interval '90 days'`)).rows[0],
    products:await listSellProducts(db)
  }));
  return <main className="shell"><div className="card card-body"><h1>هدیه تولد با انتخاب مشتری</h1>
    {(await searchParams).saved && <p role="status">تنظیمات ذخیره شد.</p>}
    <p>با فعال‌سازی، این طرح جایگزین تبریک قدیمی می‌شود. مشتریان خریدار با رضایت پیامکی می‌توانند هدیه بگیرند. مبلغ سود و حساسیت به قیمت، حق انتخاب را تغییر نمی‌دهد.</p>
    <PlanForm {...info} save={save}/></div></main>;
}
