import Link from 'next/link';
import { faInt, faTomanCompact } from '@/lib/format';
import { goalVerdict, HORIZON_FA, pct } from '@/lib/goal.mjs';
import type { GoalStatus } from '@/modules/goals';
import { RevenueProgress } from './goal/revenue-card';
import styles from './profit-progress.module.css';

export async function ProfitProgress({ period, owner }: {
  period: Promise<{ active: GoalStatus }>;
  owner: boolean;
}) {
  const { active: s } = await period;
  const verdict = goalVerdict(s);
  const reached = s.state === 'reached';
  return (
    <section className={styles.card} aria-labelledby="revenue-progress-title">
      <header className={styles.header}>
        <div><h2 id="revenue-progress-title">هدف درآمد فروش {HORIZON_FA[s.horizon]}</h2><span>{s.name}</span></div>
        <Link href={`/goal?h=${s.horizon}`}>{s.revenue.target !== null ? 'جزئیات هدف درآمد' : owner && s.revenue.available ? 'تعیین هدف درآمد' : 'مشاهدهٔ دوره'}</Link>
      </header>
      <RevenueProgress s={s} owner={owner} />
      <h3 id="profit-progress-title">هدف دوم · سود حاصل از فروش</h3>
      {s.goal && verdict ? (
        <>
          <div className={styles.summary}><strong>{pct(s.achieved_pct)}</strong><span>از هدف محقق شده</span></div>
          <div className={styles.track} role="progressbar" aria-label="پیشرفت هدف سود" aria-valuemin={0} aria-valuemax={100}
            aria-valuenow={verdict.pct} aria-valuetext={pct(s.achieved_pct)}>
            <span style={{ inlineSize: `${verdict.pct}%` }} />
          </div>
          <div className={styles.pace}><b>{reached ? 'به هدف رسیدید' : s.state === 'ahead' ? 'طبق برنامه یا جلوتر' : 'عقب‌تر از برنامه'}</b>
            <span>{pct(s.time_pct)} از دوره گذشته · {faInt(s.days_left)} روز مانده</span></div>
          <dl className={styles.figures}>
            <div><dt>سود محقق‌شده</dt><dd>{faTomanCompact(s.profit_so_far)}</dd></div>
            <div><dt>هدف دوره</dt><dd>{faTomanCompact(s.goal.target)}</dd></div>
            <div><dt>{reached ? 'بیش از هدف' : 'مانده تا هدف'}</dt>
              <dd>{faTomanCompact(reached ? Math.max(0, s.profit_so_far - s.goal.target) : s.remaining)}</dd></div>
          </dl>
        </>
      ) : <p>هنوز برای این دوره هدف سود ثبت نشده است.{owner ? ' مبلغ هدف را تعیین کنید تا پیشرفت فروشگاه را همین‌جا ببینید.' : ' مالک فروشگاه می‌تواند هدف این دوره را تعیین کند.'}</p>}
    </section>
  );
}
