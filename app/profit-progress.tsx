import type { Pace } from '@/lib/growth-target';
import { revenuePath } from '@/lib/revenue-path.mjs';
import Link from 'next/link';
import { faInt, faTomanCompact } from '@/lib/format';
import { HORIZON_FA, pct, revenueFollowUp } from '@/lib/goal.mjs';
import type { GoalStatus } from '@/modules/goals';
import styles from './profit-progress.module.css';

export async function ProfitProgress({ period, owner }: {
  period: Promise<{ active: GoalStatus; pace?: Pace | null }>;
  owner: boolean;
}) {
  const { active: s, pace } = await period;
  const { actual, target, covered } = s.revenue;
  const path = revenuePath(s.revenue, s.days_elapsed, s.days_total);
  const percent = path?.percent ?? null;
  const next = revenueFollowUp(path, s.proposal.levers);
  return (
    <section id="revenue-goal" className={styles.card} aria-labelledby="revenue-progress-title">
      <header className={styles.header}>
        <span>{s.name} · {HORIZON_FA[s.horizon]}</span>
        <Link href={`/goal?h=${s.horizon}#revenue-goal`}>جزئیات هدف‌ها</Link>
      </header>
      {!s.revenue.available && <p>ثبت هدف درآمد پس از به‌روزرسانی پایگاه داده فعال می‌شود.</p>}
      <div className={styles.goals}>
        <Metric id="revenue" label="درآمد فروش" actual={actual} target={target} percent={percent}/>
        <Metric id="profit" label="سود" actual={s.profit_so_far} target={s.goal?.target ?? null} percent={s.achieved_pct}/>
      </div>
      {covered !== null && covered < 100 && <p>سود تقریبی است. بهای خرید کامل فقط برای {pct(covered)} مبلغ فروش ثبت شده است.</p>}
      {path && percent !== null && target !== null && (
          <div className={styles.pace}><b>{actual >= target ? 'به هدف درآمد رسیدید' : path.shortfall === 0 ? 'به سهم فروش تا پایان امروز رسیده‌اید' : 'تا سهم فروش امروز مانده ' + faTomanCompact(path.shortfall)}</b>
            <span>{path.remaining>0?'از امروز، روزی حدود '+faTomanCompact(path.dailyFromToday)+' تا هدف':pct(s.time_pct)+' از دوره گذشته'} · {faInt(s.days_left)} روز مانده</span></div>
      )}
      {path && <dl className={styles.remaining}><dt>مانده تا هدف درآمد</dt><dd>{faTomanCompact(path.remaining)}</dd></dl>}
      {(path || (owner && s.goal)) && <details><summary>جزئیات هدف و راه‌های جبران</summary>
          {next && <details><summary>کدام فرصت فروش را بررسی کنم؟</summary><p>{next.evidence} {next.reason}</p><Link href={next.href}>{next.label}</Link></details>}
      {owner && pace && <div>
        <b>برای جبران عقب‌ماندگی فروش · {faInt(pace.days)} روز با احتساب امروز</b>
        <p>{[pace.sales && 'درآمد ' + faTomanCompact(pace.sales.left), pace.profit && 'سود ' + faTomanCompact(pace.profit.left)].filter(Boolean).join(' · ')}</p>
        <Link href="/growth#daily">برنامه مربی و سهم هر اقدام در جبران فاصله</Link>
      </div>}
      {owner && <><Link href={`/goal/decisions?h=${s.horizon}`}>انتخاب اقدام امروز با وقت و بودجه فروشگاه</Link>
        <Link href={`/assistant?h=${s.horizon}`}>دلیل اولویت اقدام را از کیمیاگر بپرسید</Link></>}
      </details>}
    </section>
  );
}

function Metric({id,label,actual,target,percent}:{
  id:'revenue'|'profit';label:string;actual:number;target:number|null;percent:number|null
}) {
  const bar = Math.max(0, Math.min(100, percent ?? 0));
  return <div>
    <div className={styles.summary}>
      <h2 id={id+'-progress-title'}>هدف {label}{id === 'profit' && ' حاصل از فروش'}</h2>
      {target !== null && percent !== null && <strong>{pct(percent)}</strong>}
    </div>
    <div className={styles.amount}>{faTomanCompact(actual)} <span>{target === null ? '· هدف تعیین نشده' : 'از '+faTomanCompact(target)}</span></div>
    {target !== null && percent !== null &&
      <div className={styles.track} role="progressbar" aria-label={'پیشرفت هدف '+label} aria-valuemin={0} aria-valuemax={100}
        aria-valuenow={bar} aria-valuetext={pct(percent)}>
        <span style={{ inlineSize: `${bar}%` }} />
      </div>}
  </div>;
}
