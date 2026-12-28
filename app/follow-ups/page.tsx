import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday } from '@/lib/as-of';
import { faDate, faInt } from '@/lib/format';
import { appointments } from '@/modules/support/appointments';
import { todayContext } from '@/modules/acquisition/shop-floor';
import { getCalls } from '@/modules/calls';
import { recentInquiries, needsManualFollowUp } from '@/modules/inquiries';
import { dueLeads } from '@/modules/hub/data';
import { queueGroups, type QueueItem } from '@/modules/support/queue';
export default async function Queue() {
  const c = await getSessionClaims('/follow-ups');
  if (c?.seller_role !== 'owner') redirect('/');
  const day = businessToday();
  const groups = await withTenant(c, async (db) => {
    const rows: QueueItem[] = [];
    for (const v of await appointments(db, day))
      if (v.active && v.late)
        rows.push({
          kind: 'visit',
          id: v.id,
          customer: v.customer,
          title: 'موعد صندوق · ' + (v.code || 'بدون پرونده'),
          href: '/#visit-' + v.id,
          due: v.due,
        });
    for (const r of await dueLeads(db, day))
      rows.push({
        kind: 'lead',
        id: r.id,
        customer: r.customer_id,
        title: 'خرید اول · ' + r.code + ' · ' + r.product,
        href: '/acquisition/hub#lead-' + r.id,
        due: r.due,
      });
    for (const r of await recentInquiries(db))
      if (needsManualFollowUp(r))
        rows.push({
          kind: 'manual',
          id: r.id,
          customer: r.customer_id,
          title: 'درخواست · ' + (r.customer_name || r.product || 'بدون نام'),
          href: '/inquiries#manual-' + r.id,
          due: new Date(r.created_at).toLocaleDateString('sv-SE', { timeZone: 'Asia/Tehran' }),
        });
    const { limits } = await todayContext(db, day);
    if (!limits.contacts && !limits.noSms)
      for (const r of (await getCalls(db, day)).list)
        rows.push({
          kind: 'return',
          id: r.customer_id,
          customer: r.customer_id,
          title: 'بازگشت · ' + r.name,
          href: '/#call-' + r.customer_id,
          due: day,
        });
    return queueGroups(rows);
  });
  return (
    <main className="shell">
      <header className="topbar">
        <h1>پیگیری امروز</h1>
        <Link href="/">امروز</Link>
      </header>
      <p>
        موعدها و درخواست‌های باز را قبل از پیشنهاد بازگشت ببین. برای هر نفر یک بار هماهنگ کن و نتیجه هر
        درخواست را در همان پرونده ثبت کن.
      </p>
      <small>پیگیری دستی از میان ۲۰۰ درخواست اخیر است. نمایش یک مورد به معنی اجازه ارسال پیام نیست.</small>
      {!groups.length && <p>پیگیری سررسیدشده‌ای در این فهرست نیست.</p>}
      {groups.map((g) => (
        <section className="card card-body" key={g[0].kind + g[0].id}>
          {g.length > 1 && <strong>{faInt(g.length)} مورد برای یک مشتری</strong>}
          {g.map((i) => (
            <p key={i.kind + i.id}>
              <Link href={i.href}>{i.title}</Link> · {faDate(i.due)}
            </p>
          ))}
        </section>
      ))}
      <Link href="/inquiries">همه درخواست‌ها</Link> · <Link href="/acquisition/hub#leads">مذاکره‌ها</Link>
    </main>
  );
}
