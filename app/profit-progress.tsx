import Link from 'next/link';
import { faInt, faTomanCompact } from '@/lib/format';
import { HORIZON_FA, pct } from '@/lib/goal.mjs';
import type { GoalStatus } from '@/modules/goals';
import styles from './profit-progress.module.css';

export async function ProfitProgress({ period, owner }: {
  period: Promise<{ active: GoalStatus }>;
  owner: boolean;
}) {
  const { active: s } = await period;
  const { actual, target, available, covered } = s.revenue;
  const percent = target !== null && target > 0 ? actual * 100 / target : null;
  const bar = Math.max(0, Math.min(100, percent ?? 0));
  return (
    <section className={styles.card} aria-labelledby="revenue-progress-title">
      <header className={styles.header}>
        <div><h2 id="revenue-progress-title">هدف درآمد فروش {HORIZON_FA[s.horizon]}</h2><span>{s.name}</span></div>
        <Link href={`/goal?h=${s.horizon}#revenue-goal`}>{s.revenue.target !== null ? 'جزئیات هدف درآمد' : owner && s.revenue.available ? 'تعیین هدف درآمد' : 'مشاهدهٔ دوره'}</Link>
      </header>
      {percent !== null && target !== null ? (
        <>
          <div className={styles.summary}><strong>{pct(percent)}</strong><span>از هدف درآمد فروش محقق شده</span></div>
          <div className={styles.track} role="progressbar" aria-label="پیشرفت هدف درآمد فروش" aria-valuemin={0} aria-valuemax={100}
            aria-valuenow={bar} aria-valuetext={pct(percent)}>
            <span style={{ inlineSize: `${bar}%` }} />
          </div>
          <div className={styles.pace}><b>{actual >= target ? 'به هدف درآمد رسیدید' : percent >= s.time_pct ? 'فروش طبق برنامه یا جلوتر است' : 'فروش از برنامه عقب است'}</b>
            <span>{pct(s.time_pct)} از دوره گذشته · {faInt(s.days_left)} روز مانده</span></div>
          <dl className={styles.figures}>
            <div><dt>درآمد فروش ثبت‌شده</dt><dd>{faTomanCompact(actual)}</dd></div>
            <div><dt>هدف درآمد دوره</dt><dd>{faTomanCompact(target)}</dd></div>
            <div><dt>مانده تا هدف درآمد</dt><dd>{faTomanCompact(Math.max(0, target - actual))}</dd></div>
          </dl>
        </>
      ) : <>
        <div className={styles.summary}><strong>{faTomanCompact(actual)}</strong><span>درآمد فروش ثبت‌شده در دوره</span></div>
        <p>{available ? 'برای این دوره هنوز هدف درآمد فروش تعیین نشده است.' : 'ثبت هدف درآمد پس از به‌روزرسانی پایگاه داده فعال می‌شود.'}</p>
      </>}
      <details>
        <summary id="profit-progress-title">هدف دوم · سود حاصل از فروش</summary>
        <p>سود ثبت‌شده {faTomanCompact(s.profit_so_far)}{s.goal ? <> از هدف {faTomanCompact(s.goal.target)} · {pct(s.achieved_pct)} تحقق</> : ' · هدف سود تعیین نشده است'}</p>
        {covered !== null && covered < 100 && <p>بهای خرید همهٔ اقلام برای {pct(covered)} مبلغ فروش ثبت شده است.</p>}
      </details>
    </section>
  );
}
