import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDateTime, faDec, faInt } from '@/lib/format';
import { CHECKS, getSystemStatus, JOBS, jobState, overall } from '@/modules/status';

export const dynamic = 'force-dynamic';

const STATE_BADGE = { ok: 'success', running: 'info', retrying: 'warning', late: 'warning', failed: 'danger', never: 'neutral' } as const;
const CHECK_BADGE = { ok: 'success', warn: 'warning', critical: 'danger' } as const;
const CHECK_FA = { ok: 'سالم', warn: 'هشدار', critical: 'مشکل' } as const;
const PENDING_FA: Record<string, string> = {
  campaigns: 'کمپین منتظر تأیید', suggestions: 'پیشنهاد منتظر تأیید', bundles: 'باندل پیشنهادی', corrections: 'اصلاح خودکار پیشنهادی',
  referrals: 'معرفی نیازمند بررسی', held_back: 'کمپین ارسال‌نشده (سود افزایشی نداشت)',
};

/** "Is everything running?" for the owner: the automatic jobs, this store's health, and what (if anything) needs them. */
export default async function StatusPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  if (claims.seller_role !== 'owner') redirect('/today');
  const s = await withTenant(claims, (db) => getSystemStatus(db));
  const now = new Date();
  const verdict = overall(s, now);
  const rows = new Map(s.jobs.map((j) => [j.job, j]));
  const pending = Object.entries(s.pending).filter(([, n]) => Number(n) > 0);
  const todo: { text: string; href: string; cta: string }[] = [
    ...(pending.length ? [{ text: pending.map(([k, n]) => `${faInt(n)} ${PENDING_FA[k] ?? k}`).join('، '), href: '/today', cta: 'تصمیم بگیرید' }] : []),
    ...(Number(s.books.cheques_due) > 0 ? [{ text: `${faInt(s.books.cheques_due)} چک باز تا دو روز دیگر سررسید دارد`, href: '/accounting?tab=cheques', cta: 'چک‌ها' }] : []),
    ...(Number(s.books.acc_problems) > 0 ? [{ text: `${faInt(s.books.acc_problems)} ثبت حسابداری انجام نشد`, href: '/accounting?tab=reports', cta: 'گزارش‌ها' }] : []),
    ...(!s.owner_notify_enabled ? [{ text: 'پیامک صبح خاموش است؛ با روشن‌کردنش بدون سر زدن به این صفحه از کارهای منتظر خبردار می‌شوید', href: '/settings', cta: 'تنظیمات' }] : []),
    ...(!s.messaging_enabled ? [{ text: 'ارسال پیام به مشتریان خاموش است؛ پیشنهادها ساخته می‌شوند ولی پیامی نمی‌رود', href: '/settings', cta: 'تنظیمات' }] : []),
  ];

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>وضعیت سامانه</h1>
          <div className="muted">آیا همه‌چیز خودکار کار می‌کند؟ · {faDateTime(now)}</div>
        </div>
        <div className="topbar-actions"><Link href="/today" className="btn">امروز چه کنم؟</Link><Link href="/" className="btn">داشبورد</Link></div>
      </header>

      <section className={`card status-verdict status-${verdict.level}`} role="status">
        <div className="card-body"><h2>{verdict.title}</h2><p>{verdict.text}</p></div>
      </section>

      <section className="section" aria-labelledby="todo-h">
        <div className="section-head"><h2 id="todo-h">کارهایی که به شما نیاز دارند</h2></div>
        {todo.length === 0 ? <p className="notice">چیزی منتظر شما نیست.</p> : (
          <ul className="status-todo">
            {todo.map((t) => <li key={t.href + t.text} className="card"><div className="card-body"><span>{t.text}</span><Link href={t.href} className="btn">{t.cta}</Link></div></li>)}
          </ul>
        )}
      </section>

      <section className="section" aria-labelledby="jobs-h">
        <div className="section-head"><h2 id="jobs-h">کارهای خودکار</h2>
          <span className="muted">{s.worker_minutes === null ? 'زمان‌بند هنوز اجرا نشده' : `آخرین فعالیت زمان‌بند: ${faDec(s.worker_minutes)} دقیقه پیش`}</span></div>
        <ul className="card status-list">{Object.entries(JOBS).map(([k, info]) => {
          const st = jobState(k, rows.get(k), now);
          const last = rows.get(k)?.last_success_at;
          return (
            <li key={k}>
              <div className="status-row"><span>{info.fa}</span><span className={`badge ${STATE_BADGE[st.state]}`}>{st.text}</span></div>
              <div className="muted status-sub">{info.when} · آخرین اجرای موفق: {last ? faDateTime(last) : '—'}</div>
            </li>
          );
        })}</ul>
      </section>

      <section className="section" aria-labelledby="health-h">
        <div className="section-head"><h2 id="health-h">سلامت داده‌ها و ارسال‌ها</h2>
          <span className="muted">آخرین فروش ثبت‌شده: {s.last_sale_at ? faDateTime(s.last_sale_at) : '—'}</span></div>
        <ul className="card status-list">{s.health.checks.map((c) => (
          <li key={c.check}>
            <div className="status-row">
              <span>{CHECKS[c.check]?.fa ?? c.check}: <b>{c.value === null || c.value === undefined ? '—' : faDec(c.value)}</b></span>
              <span className={`badge ${CHECK_BADGE[c.status]}`}>{CHECK_FA[c.status]}</span>
            </div>
            {c.status !== 'ok' && CHECKS[c.check]?.fix && <div className="muted status-sub">{CHECKS[c.check].fix}</div>}
          </li>
        ))}</ul>
      </section>
    </main>
  );
}
