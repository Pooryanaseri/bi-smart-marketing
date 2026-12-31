import type { Pace } from '@/lib/growth-target';
import { revenuePath } from '@/lib/revenue-path.mjs';
import Link from 'next/link';
import { faInt, faTomanCompact } from '@/lib/format';
import { HORIZON_FA, pct, revenueFollowUp } from '@/lib/goal.mjs';
import type { GoalStatus } from '@/modules/goals';
import styles from './profit-progress.module.css';

export async function ProfitProgress({
  period,
  owner,
}: {
  period: Promise<{ active: GoalStatus | Awaited<ReturnType<typeof import('@/modules/goals').goalPreview>>; pace?: Pace | null }>;
  owner: boolean;
}) {
  const { active: s, pace } = await period;
  const { actual, target, available, covered } = s.revenue;
  const path = revenuePath(s.revenue, s.days_elapsed, s.days_total);
  const percent = path?.percent ?? null;
  const next = 'proposal' in s ? revenueFollowUp(path, s.proposal.levers) : null;
  const bar = Math.max(0, Math.min(100, percent ?? 0));
  return (
    <section className={styles.card} aria-labelledby="revenue-progress-title">
      <header className={styles.header}>
        <div>
          <h2 id="revenue-progress-title">هدف درآمد فروش {HORIZON_FA[s.horizon]}</h2>
          <span>{s.name}</span>
        </div>
        <Link href={`/goal?h=${s.horizon}#revenue-goal`}>
          {s.revenue.target !== null
            ? 'جزئیات هدف درآمد'
            : owner && s.revenue.available
              ? 'تعیین هدف درآمد'
              : 'مشاهدهٔ دوره'}
        </Link>
      </header>
      {path && percent !== null && target !== null ? (
        <>
          <div className={styles.summary}>
            <strong>{pct(percent)}</strong>
            <span>{faTomanCompact(actual)} از {faTomanCompact(target)}</span>
          </div>
          <div
            className={styles.track}
            role="progressbar"
            aria-label="پیشرفت هدف درآمد فروش"
            aria-valuemin={0}
            aria-valuemax={100}
            aria-valuenow={bar}
            aria-valuetext={pct(percent)}
          >
            <span style={{ inlineSize: `${bar}%` }} />
          </div>

        </>
      ) : (
        <>
          <div className={styles.summary}>
            <strong>{faTomanCompact(actual)}</strong>
            <span>درآمد فروش ثبت‌شده در دوره</span>
          </div>
          <p>
            {available
              ? 'برای این دوره هنوز هدف درآمد فروش تعیین نشده است.'
              : 'ثبت هدف درآمد پس از به‌روزرسانی پایگاه داده فعال می‌شود.'}
          </p>
        </>
      )}
      <div className={styles.profit}>
        <div>
          <h3 id="profit-progress-title">سود حاصل از فروش</h3>
          <span>
            {faTomanCompact(s.profit_so_far)}
            {s.goal ? ' از هدف ' + faTomanCompact(s.goal.target) : ' · هدف سود تعیین نشده است'}
          </span>
        </div>
        {s.goal ? (
          <strong>{pct(s.achieved_pct)}</strong>
        ) : (
          owner && <Link href={`/goal?h=${s.horizon}`}>تعیین هدف سود</Link>
        )}
        {covered !== null && covered < 100 && (
          <small>هزینهٔ خرید فقط برای {pct(covered)} مبلغ فروش ثبت شده است. سود کامل نیست.</small>
        )}
      </div>
      {path && target!==null && (          <details><summary>مانده تا هدف · {faTomanCompact(path.remaining)} · {faInt(s.days_left)} روز</summary><div className={styles.pace}>
            {'proposal' in s && <b>
              {actual >= target
                ? 'به هدف درآمد رسیدید'
                : path.shortfall === 0
                  ? 'به سهم فروش تا پایان امروز رسیده‌اید'
                  : 'تا سهم فروش امروز مانده ' + faTomanCompact(path.shortfall)}
            </b>}
            <span>
              {path.remaining > 0
                ? 'از امروز، روزی حدود ' + faTomanCompact(path.dailyFromToday) + ' تا هدف'
                : pct(s.time_pct) + ' از دوره گذشته'}{' '}
              · {faInt(s.days_left)} روز مانده
            </span>
          </div>
          <dl className={styles.figures}>
            <div>
              <dt>درآمد فروش ثبت‌شده</dt>
              <dd>{faTomanCompact(actual)}</dd>
            </div>
            <div>
              <dt>هدف درآمد دوره</dt>
              <dd>{faTomanCompact(target)}</dd>
            </div>
            <div>
              <dt>مانده تا هدف درآمد</dt>
              <dd>{faTomanCompact(path.remaining)}</dd>
            </div>
          </dl></details>)}
      {next && (
        <details>
          <summary>کدام فرصت فروش را بررسی کنم؟</summary>
          <p>
            {next.evidence} {next.reason}
          </p>
          <Link href={next.href}>{next.label}</Link>
        </details>
      )}
      <details>
        <summary>جزئیات هدف و راه‌های جبران</summary>
        {owner && pace && (
          <div>
            <b>برای جبران عقب‌ماندگی فروش · {faInt(pace.days)} روز با احتساب امروز</b>
            <p>
              {[
                pace.sales && 'درآمد ' + faTomanCompact(pace.sales.left),
                pace.profit && 'سود ' + faTomanCompact(pace.profit.left),
              ]
                .filter(Boolean)
                .join(' · ')}
            </p>
            <Link href="/growth#daily">برنامه مربی و سهم هر اقدام در جبران فاصله</Link>
          </div>
        )}
        {owner && (
          <>
            <Link href={`/goal/decisions?h=${s.horizon}`}>انتخاب اقدام امروز با وقت و بودجه فروشگاه</Link>
            <Link href={`/assistant?h=${s.horizon}`}>دلیل اولویت اقدام را از کیمیاگر بپرسید</Link>
          </>
        )}
      </details>
    </section>
  );
}
