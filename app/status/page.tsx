import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDateTime, faDec, faInt, faTomanCompact } from '@/lib/format';
import { CHECKS, getSystemStatus, JOBS, jobState, overall } from '@/modules/status';
import { Details, Finding, Findings } from '../finding';

export const dynamic = 'force-dynamic';

const STATE_BADGE = { ok: 'success', running: 'info', retrying: 'warning', late: 'warning', failed: 'danger', never: 'neutral' } as const;
const CHECK_BADGE = { ok: 'success', warn: 'warning', critical: 'danger' } as const;
const CHECK_FA = { ok: 'سالم', warn: 'هشدار', critical: 'مشکل' } as const;
const PENDING_FA: Record<string, string> = {
  campaigns: 'کمپین منتظر تأیید', suggestions: 'پیشنهاد منتظر تأیید', bundles: 'باندل پیشنهادی', corrections: 'اصلاح خودکار پیشنهادی',
  referrals: 'معرفی نیازمند بررسی', held_back: 'کمپین ارسال‌نشده (سود افزایشی نداشت)', insights: 'تصمیم از تحلیل‌ها',
};

/** "Is everything running, and what do I do if not?" for the owner: each problem in four plain lines (0114). */
export default async function StatusPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  if (claims.seller_role !== 'owner') redirect('/today');
  const s = await withTenant(claims, (db) => getSystemStatus(db));
  const now = new Date();
  const verdict = overall(s, now);
  const rows = new Map(s.jobs.map((j) => [j.job, j]));
  const pending = Object.entries(s.pending).filter(([, n]) => Number(n) > 0);
  const badJobs = Object.keys(JOBS).map((k) => ({ k, st: jobState(k, rows.get(k), now) })).filter((j) => j.st.state === 'failed' || j.st.state === 'late');
  const badChecks = s.health.checks.filter((c) => c.status !== 'ok');
  const credit = s.sms_credit;

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>وضعیت سامانه</h1>
          <div className="muted">{faDateTime(now)}</div>
        </div>
        <div className="topbar-actions"><Link href="/today" className="btn">امروز چه کنم؟</Link></div>
      </header>

      <section className={`card status-verdict status-${verdict.level}`} role="status">
        <div className="card-body"><h2>{verdict.title}</h2><p>{verdict.text}</p></div>
      </section>

      <Findings id="todo-h" title="چه باید کرد" empty="کاری لازم نیست؛ همه‌چیز خودکار انجام می‌شود.">
        {[
          ...badChecks.map((c) => {
            const info = CHECKS[c.check];
            return (
              <Finding key={c.check} tone={c.status === 'critical' ? 'bad' : 'warn'} title={info?.alert ?? c.check}
                data={c.check === 'sms_credit' && credit
                  ? `اعتبار ${faTomanCompact(credit.credit_toman)}${credit.days_left != null ? ` · با مصرف هفته گذشته حدود ${faDec(credit.days_left)} روز` : ''}`
                  : `${info?.fa ?? c.check}: ${c.value === null || c.value === undefined ? '—' : faDec(c.value)}`}
                analysis={info?.why ?? ''} action={info?.fix ?? 'جزئیات را پایین‌تر ببینید'} />
            );
          }),
          ...badJobs.map(({ k, st }) => (
            <Finding key={`job-${k}`} tone={st.state === 'failed' ? 'bad' : 'warn'} title={`${JOBS[k].fa}: ${st.text}`}
              data={`${JOBS[k].when} · آخرین اجرای موفق: ${rows.get(k)?.last_success_at ? faDateTime(rows.get(k)!.last_success_at!) : '—'}`}
              analysis="این کار خودکار به‌موقع انجام نشده است."
              action={st.state === 'failed' ? 'در نوبت بعد خودکار دوباره اجرا می‌شود؛ اگر فردا هم ناموفق بود، سرور زمان‌بند را بررسی کنید' : 'اگر تا فردا عقب ماند، روشن بودن زمان‌بند را بررسی کنید'} />
          )),
          pending.length > 0 && (
            <Finding key="pending" title="تصمیم‌هایی منتظر شماست" data={pending.map(([k, n]) => `${faInt(n)} ${PENDING_FA[k] ?? k}`).join('، ')}
              analysis="این موارد بدون تأیید شما اجرا نمی‌شوند." action="در «امروز چه کنم؟» تصمیم بگیرید" link="/today" />
          ),
          Number(s.books.cheques_due) > 0 && (
            <Finding key="cheques" tone="warn" title="چک با سررسید نزدیک" data={`${faInt(s.books.cheques_due)} چک باز تا دو روز دیگر`}
              analysis="سررسید این چک‌ها نزدیک است." action="وصول یا برگشت را در حسابداری ثبت کنید" link="/accounting?tab=cheques" />
          ),
          Number(s.books.acc_problems) > 0 && (
            <Finding key="acc" tone="bad" title="ثبت حسابداری انجام نشد" data={`${faInt(s.books.acc_problems)} مورد`}
              analysis="بعضی فروش‌ها یا هزینه‌ها خودکار در دفاتر ثبت نشدند." action="در گزارش‌های حسابداری «ثبت دوباره» را بزنید" link="/accounting?tab=reports" />
          ),
          !s.owner_notify_enabled && (
            <Finding key="notify" tone="warn" title="پیامک صبح خاموش است" data="شماره همراه شما برای خبر دادن تنظیم نشده"
              analysis="بدون این پیامک، از تصمیم‌های منتظر و مشکل‌ها فقط وقتی باخبر می‌شوید که به این صفحه سر بزنید."
              action="در تنظیمات شماره همراه را بدهید و پیامک صبح را روشن کنید" link="/settings" />
          ),
          !s.messaging_enabled && (
            <Finding key="msg" title="ارسال پیام به مشتریان خاموش است" data="تنظیم فروشگاه"
              analysis="پیشنهادها ساخته می‌شوند، ولی پیامی به مشتری نمی‌رود."
              action="اگر آماده‌اید، در تنظیمات روشنش کنید" link="/settings" />
          ),
        ]}
      </Findings>

      <Details id="jobs-h" title="کارهای خودکار"
        extra={s.worker_minutes === null ? 'زمان‌بند هنوز اجرا نشده' : `آخرین فعالیت زمان‌بند: ${faDec(s.worker_minutes)} دقیقه پیش`}>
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
      </Details>

      <Details id="health-h" title="همه بررسی‌های سلامت" extra={`آخرین فروش ثبت‌شده: ${s.last_sale_at ? faDateTime(s.last_sale_at) : '—'}`}>
        <ul className="card status-list">{s.health.checks.map((c) => (
          <li key={c.check}>
            <div className="status-row">
              <span>{CHECKS[c.check]?.fa ?? c.check}: <b>{c.value === null || c.value === undefined ? '—' : faDec(c.value)}</b></span>
              <span className={`badge ${CHECK_BADGE[c.status]}`}>{CHECK_FA[c.status]}</span>
            </div>
          </li>
        ))}</ul>
        {credit && credit.level !== 'unknown' && (
          <p className="muted">اعتبار پنل پیامک: {credit.credit_toman == null ? 'خوانده نشد' : faTomanCompact(credit.credit_toman)}
            {credit.daily_spend_toman ? ` · مصرف روزانه حدود ${faTomanCompact(credit.daily_spend_toman)}` : ''}
            {credit.checked_at ? ` · ${faDateTime(credit.checked_at)}` : ''}</p>
        )}
      </Details>
    </main>
  );
}
