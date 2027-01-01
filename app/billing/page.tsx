import {renewalRequests} from '@/lib/renewals';
import {termReview} from '@/lib/term-review.mjs';
import {evidence} from '../service-review/evidence';
import {TermReport} from './report';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { getSubscription, STATE_FA } from '@/modules/billing';

export default async function BillingPage() {
  const claims = await getSessionClaims('/billing');
  if (claims?.seller_role !== 'owner') redirect('/');
  async function renew(data:FormData){
    'use server';
    const user=await getSessionClaims('/billing');
    if(user?.seller_role!=='owner')redirect('/');
    const months=Number(data.get('months'));
    if(![3,6,12].includes(months))throw Error('مدت معتبر نیست');
    await withTenant(user,db=>db.query('insert into public.renewal_requests(seller_id,months) values(app.current_seller_id(),$1) on conflict do nothing',[months]));
    redirect('/billing');
  }
  const requests=await withTenant(claims,db=>renewalRequests(db));
  const request=requests?.[0];
  const sub = await withTenant(claims, getSubscription);
  const {rows,available}=await withTenant(claims,async db=>({rows:(await db.query("select to_regprocedure('app.inquiry_matches(timestamptz,timestamptz)') is not null ok")).rows[0].ok ? await termReview(db):null,available:await evidence(db)}));
  const days = sub.ends_at ? Math.max(0, Math.ceil((Date.parse(sub.ends_at)-Date.now())/86400000)) : null;
  return <main className="shell">
    <header className="topbar"><h1>اشتراک</h1><Link className="btn" href="/settings">تنظیمات</Link></header>
    <section className="card card-body">
      <h2>{STATE_FA[sub.state]}</h2>
      {requests && (request?<p role="status">درخواست تمدید {faInt(request.months)} ماهه در {faDate(request.requested_at)} ثبت شد و در انتظار بررسی مدیر است.</p>:<form action={renew}><label>درخواست تمدید <select name="months"><option value="3">۳ ماه</option><option value="6">۶ ماه</option><option value="12">۱۲ ماه</option></select></label> <button className="btn">ثبت درخواست برای مدیر</button><small> ثبت درخواست به‌تنهایی اشتراک را تمدید نمی‌کند.</small></form>)}
      <p>همه دوره‌های اشتراک همراه مربی هستند. تأیید پیشنهادها با مربی است و اجازه هزینه، ارتباط مستقیم و تغییر قیمت با مالک می‌ماند.</p>
      <Link href="/decisions" className="btn">بررسی وضعیت مربی و پیشنهادها</Link>
      {sub.term_months && <p>آخرین دوره ثبت‌شده {faInt(sub.term_months)} ماهه</p>}
      {sub.ends_at && days !== null && <p>تاریخ پایان {faDate(sub.ends_at)} · {faInt(days)} روز باقی‌مانده</p>}
      <p>پرداخت خارج از کیمیا انجام می‌شود. برای ثبت یا تمدید دورهٔ ۳، ۶ یا ۱۲ ماهه با مدیر اپ هماهنگ کنید.</p>
      {sub.state === 'grace' && sub.stops_at && <p>در صورت تمدید نکردن، کارهای خودکار از {faDate(sub.stops_at)} متوقف می‌شوند.</p>}
      {sub.state === 'expired' && <p>کارهای خودکار متوقف شده‌اند. اطلاعات فروشگاه محفوظ است.</p>}
    </section>
    {rows?<TermReport rows={rows} available={available}/>:<p>گزارش دوره پس از به‌روزرسانی پایگاه داده در دسترس است.</p>}
  </main>;
}
