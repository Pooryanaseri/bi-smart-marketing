import Link from 'next/link';
import { toman } from '@/lib/explain.mjs';
import { faInt, faDateTime } from '@/lib/format';
import type { TodayPlan } from '@/modules/dayplan';
import { dayPlanAction } from './actions';

const HREF: Record<string, string> = { calls: '/#calls-h', till: '/sell', winback: '/#money-h' };

/**
 * «برنامه امروز» (0145) on the home page: today's actions toward the goal ranked by the profit each brings, how much of
 * today's need they cover, and one tap for the owner to approve the ones that give no money away. Discounts and
 * credits are never in it: they stay separate decisions in the list below (GR-07).
 */
export function DayPlanCard({ p, owner }: { p: TodayPlan; owner: boolean }) {
  if (!p.items.length && !p.approved && !p.review) return null;
  const pct = p.coverage == null ? null : Math.min(100, Math.round(p.coverage * 100));
  return (
    <section className="card day-plan" aria-labelledby="plan-h">
      <div className="card-body" style={{ display: 'grid', gap: 8 }}>
        <h2 id="plan-h" style={{ margin: 0 }}>🗓️ برنامه امروز</h2>
        <p style={{ margin: 0 }}>{p.headline}</p>
        {pct != null && (
          <div className="target-bar" role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={pct} aria-label="سهم برنامه از سود لازم امروز">
            <span style={{ inlineSize: `${pct}%` }} />
          </div>
        )}
        {p.items.length > 0 && (
          <ol className="goal-steps">
            {p.items.map((i, k) => (
              <li key={`${i.kind}-${i.id ?? k}`}>
                {i.bulk ? <strong>{i.title}</strong> : <Link href={HREF[i.kind] ?? '/'}><strong>{i.title}</strong></Link>}
                <span className="muted"> · حدود {toman(i.expected)} سود{i.bulk ? '' : ' · کار دستی'}</span>
              </li>
            ))}
          </ol>
        )}
        {p.approved ? (
          <p className="notice" role="status" style={{ margin: 0 }}>
            برنامه امروز {faDateTime(p.approved.at)} تأیید شد ({faInt(p.approved.items)} کار، حدود {toman(p.approved.expected)} سود). پیام‌های شخصی و پیشنهاد سر صندوق با خود شماست.
          </p>
        ) : owner && p.bulkCount > 0 ? (
          <form action={dayPlanAction}>
            <button type="submit" className="btn btn-primary">تأیید {faInt(p.bulkCount)} کار آماده (بدون تخفیف)</button>
          </form>
        ) : null}
        {p.review > 0 && (
          <p className="muted" style={{ margin: 0 }}>
            {faInt(p.review)} پیشنهاد یا کمپین تخفیف‌دار جدا منتظر تصمیم شماست؛ در برنامه یک‌لمسی نیست. <Link href="/#dec-h">بررسی</Link>
          </p>
        )}
        <p className="muted" style={{ margin: 0, fontSize: 12.5 }}>هر عدد برآورد خود اپ برای همان کار است (همان مبنای «هدف سود»). پیام‌ها فقط به کسانی می‌رود که رضایت داده‌اند.</p>
      </div>
    </section>
  );
}
