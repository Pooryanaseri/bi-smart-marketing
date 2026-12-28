import { RevenueCard } from './goal/revenue-card';
import Link from 'next/link';
import { toman } from '@/lib/explain.mjs';
import { faDateTime, faInt } from '@/lib/format';
import { GOAL_PROMISE, goalSteps, goalVerdict, HORIZON_FA, minutesText, pct, proposalLine } from '@/lib/goal.mjs';
import { courseCorrection, courseLine } from '@/lib/course.mjs';
import { goalOptions } from '@/lib/goal-realism.mjs';
import { todayPath } from '@/lib/today-path.mjs';
import { actionEffects } from '@/lib/effects.mjs';
import type { GoalStatus } from '@/modules/goals';
import type { TodayPlan } from '@/modules/dayplan';
import type { DailyTarget } from '@/modules/target';
import { dayPlanAction, profitGoalAction } from './actions';
import { TargetCard } from './target-card';

const HREF: Record<string, string> = { calls: '/#calls-h', till: '/sell', winback: '/#money-h' };

/**
 * «هدف و کار امروز»: one card instead of four (goal, today's floor, today's plan, today's path). On top where the
 * month stands; then today's steps in order, today's plan inside its step with what each action brings and how much
 * of today's need it covers, one tap to approve the ones that give no money away (GR-07: discounts stay separate);
 * then what the last 30 days' actions brought against the goal. The evidence of every number is on /goal.
 */
export function GoalCockpit({ plan, owner, flash, target, day, path, effects, windows }: {
  plan: GoalStatus[]; owner: boolean; flash?: string; target: DailyTarget; day: TodayPlan;
  path: Parameters<typeof todayPath>[0]; effects: Parameters<typeof actionEffects>[0];
  windows: { count: number; median: number | null; best: number | null; growths?: number[] } | null;
}) {
  const s = plan[0];
  const p = s.proposal;
  const v = goalVerdict(s);
  const { steps, next } = todayPath(path);
  const fx = actionEffects(effects);
  // «اصلاح مسیر»: behind -> the tools that cover the gap; ahead -> a higher goal checked on history (owner only)
  const course = owner && windows ? courseCorrection(s, goalSteps(p, { callsToday: path.calls }).filter((x) => x.key !== 'dead'), windows, Number(p.margin_pct ?? 10) / 100) : null;
  const cover = day.coverage == null ? null : Math.min(100, Math.round(day.coverage * 100));
  const planStep = (
    <div className="cockpit-plan">
      {day.items.length > 0 && (
        // folded: the count and what they bring stay in sight, each item and its profit one tap away
        <details className="plan-items">
          <summary>{faInt(day.items.length)} کار پیشنهادی{cover != null && <> · {faInt(cover)}٪ سود لازم امروز</>}</summary>
          <p className="muted">{day.headline}</p>
          <ol className="goal-steps">
            {day.items.map((i, k) => (
              <li key={`${i.kind}-${i.id ?? k}`}>
                {i.bulk ? <strong>{i.title}</strong> : <Link href={HREF[i.kind] ?? '/'}><strong>{i.title}</strong></Link>}
                {k === 0 && <p className="muted">{day.items.length === 1 ? 'این تنها کار آماده در برنامه امروز است.' : 'این کار بالاترین مبلغ سود برآوردی در فهرست را دارد. زمان اثر کارها می‌تواند متفاوت باشد.'}
                  {owner && <> <Link href={'/goal/decisions?h='+s.horizon}>مقایسه اقدام‌ها برای پوشش کسری درآمد</Link></>}</p>}
                <span className="muted"> · حدود {toman(i.expected)} سود برآوردی{i.kind === 'winback' ? ' در ماه' : i.kind === 'till' ? ' در یک روز کاری' : ''}{i.bulk ? '' : ' · کار دستی'}</span>
              </li>
            ))}
          </ol>
        </details>
      )}
      {day.approved ? (
        <p className="muted" style={{ margin: 0 }}>تأیید شد ({faDateTime(day.approved.at)}).</p>
      ) : owner && day.bulkCount > 0 ? (
        <form action={dayPlanAction}><button type="submit" className="btn btn-primary">تأیید {faInt(day.bulkCount)} کار آماده (بدون تخفیف)</button></form>
      ) : null}
    </div>
  );
  return (
    <section className="card goal-card cockpit" aria-labelledby="goal-h">
      <div className="card-body" style={{ display: 'grid', gap: 10 }}>
        <div className="today-path-head">
          <h2 id="goal-h">🎯 هدف {HORIZON_FA[s.horizon]} ({s.name})</h2>
          <Link href={`/goal?h=${s.horizon}`} className="muted">جزئیات</Link>
        </div>
        <RevenueCard s={s} owner={owner}/>
        {flash === 'set' && <p className="notice" role="status" style={{ margin: 0 }}>هدف ثبت شد. هر روز همین‌جا می‌بینید کجای راه هستید.</p>}
        {flash === 'high' && <p className="notice" role="status" style={{ margin: 0 }}>هدف ثبت شد؛ ولی بیش از ۱٫۵ برابر سود معمول همان دوره است.</p>}
        {s.goal && v ? (
          <>
            <div className="target-bar" role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={v.pct} aria-label="پیشرفت هدف سود">
              <span style={{ inlineSize: `${v.pct}%` }} />
            </div>
            <p style={{ margin: 0 }}><strong>{v.percent}</strong> {v.headline}</p>
            {s.state !== 'reached' && s.per_day_needed != null && Number(s.days_left) > 0 && (
              <p style={{ margin: 0 }}>امروز برای ماندن روی برنامه: حدود <strong>{toman(s.per_day_needed)}</strong> سود.</p>
            )}
          </>
        ) : owner && p.proposed != null ? (
          <>
            <p style={{ margin: 0 }}>پیشنهاد ما برای این {faInt(s.horizon)} ماه: <strong>{toman(p.proposed)}</strong>{p.growth_pct != null && <> (رشد {pct(p.growth_pct)})</>}.</p>
            <details className="why-fold"><summary>این عدد از کجا آمده؟</summary><p style={{ margin: '6px 0 0' }}>{proposalLine(p)}</p></details>
            <p className="muted" style={{ margin: 0 }}>{GOAL_PROMISE}</p>
            {/* 0177 / 0189: the committed goal first (the default), then the full plan and the store's own past growths */}
            <ul className="goal-options">
              {goalOptions(p, windows).map((o, i) => (
                <li key={o.level}>
                  <form action={profitGoalAction} className="inline-form">
                    <input type="hidden" name="target" value={String(o.target)} />
                    <input type="hidden" name="horizon" value={String(s.horizon)} />
                    <button type="submit" className={`btn${i === 0 ? ' btn-primary' : ''}`}>{o.title}: {toman(o.target)}</button>
                  </form>
                  <span className="muted">{o.evidence}</span>
                </li>
              ))}
            </ul>
            <Link href={`/goal?h=${s.horizon}`} className="muted">دوره یا عدد دیگر</Link>
          </>
        ) : (
          <p className="muted" style={{ margin: 0 }}>{owner ? 'هنوز فروش کافی ثبت نشده که هدفی واقع‌بینانه پیشنهاد شود؛ با ثبت فروش‌ها اینجا پر می‌شود.' : 'هدف را مالک فروشگاه تعیین می‌کند.'}</p>
        )}

        {course && (
          <div className={`cockpit-course ${course.kind}`} aria-label="اصلاح مسیر">
            <strong>اصلاح مسیر این هفته</strong>
            <p style={{ margin: 0 }}>{courseLine(course)}</p>
            {course.kind !== 'ahead' ? (
              <>
                <ol className="goal-steps">
                  {course.picks.map((x) => <li key={x.key}><Link href={x.href}><strong>{x.title}</strong></Link><span className="muted"> · حدود {toman(x.amount)} تا پایان دوره (روزی {toman(x.perDay)}){x.minutes ? ` · ${minutesText(x.minutes)} کار` : ''}</span></li>)}
                </ol>
                {course.kind === 'behind' && course.lower && (
                  <form action={profitGoalAction} className="inline-form">
                    <input type="hidden" name="target" value={String(course.lower)} />
                    <input type="hidden" name="horizon" value={String(s.horizon)} />
                    <button type="submit" className="btn">هدف را {toman(course.lower)} کن</button>
                    <Link href={`/goal?h=${s.horizon}`} className="muted">عدد دیگر</Link>
                  </form>
                )}
              </>
            ) : (
              <>
                {course.kind === 'ahead' && course.fit && <p className="muted" style={{ margin: 0 }}>{course.fit.title}: {course.fit.detail}</p>}
                <form action={profitGoalAction} className="inline-form">
                  <input type="hidden" name="target" value={String(course.raise)} />
                  <input type="hidden" name="horizon" value={String(s.horizon)} />
                  <button type="submit" className="btn">هدف را {toman(course.raise)} کن</button>
                  <Link href={`/goal?h=${s.horizon}`} className="muted">عدد دیگر</Link>
                </form>
              </>
            )}
          </div>
        )}

        <h3 className="cockpit-sub" id="plan-h">{next ? <>برنامه هدف · قدم بعدی <strong>{next}</strong></> : 'برنامه هدف · همه قدم‌ها انجام شد 👏'}</h3>
        <ol className="today-steps">
          {steps.map((x) => (
            <li key={x.key} className={x.done ? 'done' : x.text === next ? 'next' : undefined}>
              <Link href={x.href}><span className="step-mark" aria-hidden>{x.done ? '✓' : ''}</span>{x.text}</Link>
              <span className="muted">{x.note}</span>
              {x.key === 'plan' && (day.items.length > 0 || day.approved) && planStep}
            </li>
          ))}
        </ol>
        {day.review > 0 && (
          <p className="muted" style={{ margin: 0 }}>{faInt(day.review)} پیشنهاد تخفیف‌دار جدا منتظر تصمیم شماست؛ در تأیید یک‌لمسی نیست. <Link href="/#dec-h">بررسی</Link></p>
        )}

        {fx && (
          <div className="cockpit-effects" aria-label="اثر کارها روی هدف">
            <strong>اثر کارهای شما</strong>
            <p style={{ margin: 0 }}>{fx.headline}</p>
            {fx.best && <p className="muted" style={{ margin: 0 }}>{fx.best}</p>}
            {fx.worst && <p className="muted" style={{ margin: 0 }}>{fx.worst} <Link href="/uplift">جزئیات</Link></p>}
            {fx.messages && <p className="muted" style={{ margin: 0 }}>{fx.messages}</p>}
          </div>
        )}

        <details>
          <summary>کف هزینه‌های ثابت این ماه و دوره‌های دیگر هدف</summary>
          <div style={{ display: 'grid', gap: 8, marginBlockStart: 8 }}>
            <TargetCard t={target} owner={owner} embedded />
            <p style={{ margin: 0 }}><Link href="/goal">هدف‌های ۳، ۶ و ۱۲ ماهه و شواهد هر عدد در «هدف درآمد و سود»</Link></p>
          </div>
        </details>
      </div>
    </section>
  );
}
