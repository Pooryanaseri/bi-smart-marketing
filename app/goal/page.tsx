import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { toman } from '@/lib/explain.mjs';
import { faDate, faInt } from '@/lib/format';
import { basisText, goalSteps, goalVerdict, MONTHS_FA, proposalLine } from '@/lib/goal.mjs';
import { isoToJalali } from '@/lib/jalali.mjs';
import { getGoalStatus } from '@/modules/goals';
import { getCalls } from '@/modules/calls';
import { profitGoalAction } from '../actions';

export const dynamic = 'force-dynamic';

const monthName = (iso: string) => { const { jy, jm } = isoToJalali(iso); return `${MONTHS_FA[jm - 1]} ${new Intl.NumberFormat('fa-IR', { useGrouping: false }).format(jy)}`; };
const LEVER: Record<string, string> = { calls: '📞 تماس با مشتری‌های همیشگی که دیر کرده‌اند', winback: '💬 پیام بازگشت به مشتری‌هایی که در حال رفتن‌اند', till: '🛒 پیشنهاد کالای مکمل سر صندوق' };

/**
 * «هدف سود این ماه» (0140): where the proposed goal comes from (every number with its basis, GR-09), the owner's own
 * figure, today's steps, and past months' goals against what actually happened.
 */
export default async function GoalPage({ searchParams }: { searchParams: Promise<{ goal?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const { goal: flash } = await searchParams;
  const asOf = analyticsAsOf();
  const { s, callsToday } = await withTenant(claims, async (db) => ({ s: await getGoalStatus(db, asOf), callsToday: (await getCalls(db, asOf)).list.length }));
  const p = s.proposal;
  const v = goalVerdict(s);
  const steps = goalSteps(p, { callsToday });

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>هدف سود {s.month_name}</h1>
          <div className="muted">از {faDate(s.month_start)} تا {faDate(s.month_end)} · {faInt(s.days_elapsed)} روز گذشته، {faInt(s.days_left)} روز مانده</div>
        </div>
        <div className="topbar-actions"><Link href="/" className="btn">امروز</Link></div>
      </header>
      {flash === 'set' && <p className="notice" role="status">هدف این ماه ثبت شد.</p>}
      {flash === 'high' && <p className="notice" role="status">هدف ثبت شد؛ ولی بیش از ۱٫۵ برابر سود معمول یک ماه شماست. رسیدن به آن بیشتر از ابزارهای اپ می‌خواهد (مثلاً کالای تازه، فروش آنلاین، یا قیمت‌گذاری دوباره).</p>}

      <section className="card goal-card" aria-labelledby="goal-h">
        <div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <h2 id="goal-h" style={{ margin: 0 }}>{s.goal ? `هدف: ${toman(s.goal.target)} سود خالص` : 'هنوز هدفی برای این ماه ثبت نشده'}</h2>
          {v && (
            <>
              <div className="target-bar" role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={v.pct} aria-label="پیشرفت هدف ماه"><span style={{ inlineSize: `${v.pct}%` }} /></div>
              <p style={{ margin: 0 }}>{v.headline}</p>
              {v.detail && <p className="muted" style={{ margin: 0 }}>{v.detail}</p>}
              {v.projection != null && <p className="muted" style={{ margin: 0 }}>با همین روند، تا آخر ماه حدود {toman(v.projection)} سود خالص می‌ماند.</p>}
              <p className="muted" style={{ margin: 0 }}>سود خالص یعنی فروش منهای قیمت خرید کالا و تخفیف، فقط از فاکتورهای معتبر (لغوشده و نامعتبر حساب نمی‌شود).</p>
            </>
          )}
          {owner ? (
            <form action={profitGoalAction} className="inline-form">
              <input type="hidden" name="back" value="goal" />
              <label>هدف سود خالص این ماه (تومان)
                <input name="target" inputMode="numeric" dir="ltr" required style={{ inlineSize: 150 }}
                  defaultValue={String(s.goal?.target != null ? Math.round(Number(s.goal.target)) : p.proposed ?? '')} />
              </label>
              <button type="submit" className="btn btn-primary">{s.goal ? 'تغییر هدف' : 'ثبت هدف'}</button>
              {p.proposed != null && <span className="muted">پیشنهاد ما: {toman(p.proposed)}</span>}
            </form>
          ) : !s.goal && <p className="muted" style={{ margin: 0 }}>هدف را مالک فروشگاه تعیین می‌کند.</p>}
        </div>
      </section>

      <section aria-labelledby="why-h" style={{ display: 'grid', gap: 12 }}>
        <div className="section-head"><h2 id="why-h" style={{ margin: 0 }}>پیشنهاد از کجا آمده؟</h2></div>
        <article className="card"><div className="card-body" style={{ display: 'grid', gap: 6 }}>
          <p style={{ margin: 0 }}>{proposalLine(p)}</p>
          <ul className="muted" style={{ margin: 0, paddingInlineStart: 18 }}>
            {p.months.map((m) => <li key={m.from}>{faDate(m.from)} تا {faDate(m.to)}: {toman(m.net_profit)} سود خالص</li>)}
            <li>{faInt(p.orders_90)} فاکتور در ۹۰ روز اخیر؛ سود معمول هر فاکتور {toman(p.per_order)}.</li>
            {p.last_year != null && <li>همین ماه پارسال: {toman(p.last_year)} سود خالص (فقط برای مقایسه؛ در محاسبه نیست).</li>}
            {p.cap != null && Number(p.levers_total) > Number(p.cap) && <li>جمع ابزارها {toman(p.levers_total)} بود؛ ولی سود اضافه حداکثر ۳۰٪ سود معمول ({toman(p.cap)}) در نظر گرفته شد تا هدف دست‌یافتنی بماند.</li>}
          </ul>
        </div></article>
        {p.levers.map((l) => (
          <article key={l.key} className="card"><div className="card-body goal-lever">
            <strong>{LEVER[l.key]}</strong>
            <span>{Number(l.monthly) > 0 ? <>تا <strong>{toman(l.monthly)}</strong> سود در ماه</> : 'فعلاً سودی از این راه پیش‌بینی نمی‌شود'}</span>
            {l.basis !== 'none' && <span className="muted">مبنا: {basisText(l.basis)}.</span>}
            {l.key === 'till' && l.basis === 'none' && <span className="muted">هنوز کالایی که کالای مکملش با نمونه کافی شناخته شده باشد پیدا نشده است.</span>}
          </div></article>
        ))}
      </section>

      {steps.length > 0 && (
        <section aria-labelledby="steps-h" style={{ display: 'grid', gap: 12, marginBlockStart: 16 }}>
          <div className="section-head"><h2 id="steps-h" style={{ margin: 0 }}>قدم‌های امروز، به ترتیب سود</h2></div>
          {steps.map((x) => (
            <article key={x.key} className="card"><div className="card-body goal-lever">
              <Link href={x.href}><strong>{x.title}</strong></Link>
              <span className="muted">{x.why}</span>
            </div></article>
          ))}
        </section>
      )}

      <section aria-labelledby="hist-h" style={{ display: 'grid', gap: 12, marginBlockStart: 16 }}>
        <div className="section-head"><h2 id="hist-h" style={{ margin: 0 }}>کارنامه ماه‌های قبل</h2></div>
        {s.history.length === 0 ? <p className="muted">هنوز ماه گذشته‌ای با هدف ثبت‌شده نیست.</p> : (
          <ul className="card" style={{ listStyle: 'none', margin: 0, padding: 0 }}>
            {s.history.map((h) => {
              const hit = Number(h.actual) >= Number(h.target);
              return (
                <li key={h.month_start} className="card-body" style={{ borderBlockEnd: '1px solid var(--border)' }}>
                  <strong>{monthName(h.month_start)}</strong>: هدف {toman(h.target)} · واقعی {toman(h.actual)}{' '}
                  <span className={`badge ${hit ? 'success' : 'warning'}`}>{hit ? 'رسید' : `${faInt(Math.round((Number(h.actual) / Number(h.target)) * 100))}٪ هدف`}</span>
                </li>
              );
            })}
          </ul>
        )}
      </section>
    </main>
  );
}
