import {termReview} from '@/lib/term-review.mjs';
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
  const sub = await withTenant(claims, getSubscription);
  const rows=await withTenant(claims,termReview);
  const days = sub.ends_at ? Math.max(0, Math.ceil((Date.parse(sub.ends_at)-Date.now())/86400000)) : null;
  return <main className="shell">
    <header className="topbar"><h1>اشتراک</h1><Link className="btn" href="/settings">تنظیمات</Link></header>
    <section className="card card-body">
      <h2>{STATE_FA[sub.state]}</h2>
      <p>همه دوره‌های اشتراک همراه مربی هستند. تأیید پیشنهادها با مربی است و اجازه هزینه، ارتباط مستقیم و تغییر قیمت با مالک می‌ماند.</p>
      <Link href="/decisions" className="btn">بررسی وضعیت مربی و پیشنهادها</Link>
      {sub.term_months && <p>آخرین دوره ثبت‌شده {faInt(sub.term_months)} ماهه</p>}
      {sub.ends_at && days !== null && <p>تاریخ پایان {faDate(sub.ends_at)} · {faInt(days)} روز باقی‌مانده</p>}
      <p>پرداخت خارج از کیمیا انجام می‌شود. برای ثبت یا تمدید دورهٔ ۳، ۶ یا ۱۲ ماهه با مدیر اپ هماهنگ کنید.</p>
      {sub.state === 'grace' && sub.stops_at && <p>در صورت تمدید نکردن، کارهای خودکار از {faDate(sub.stops_at)} متوقف می‌شوند.</p>}
      {sub.state === 'expired' && <p>کارهای خودکار متوقف شده‌اند. اطلاعات فروشگاه محفوظ است.</p>}
    </section>
    <TermReport rows={rows}/>
  </main>;
}
