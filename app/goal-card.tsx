import Link from 'next/link';
import { toman } from '@/lib/explain.mjs';
import { goalSteps, goalVerdict, HORIZON_FA, pct, proposalLine } from '@/lib/goal.mjs';
import type { GoalStatus } from '@/modules/goals';
import { profitGoalAction } from './actions';

/**
 * «هدف سود» on the home page. This month: without a goal, the proposal from the store's own numbers and one tap to
 * accept it (owner); with one, how far the month got in % against the % of time gone, ahead or behind, the growth
 * aimed and at today's pace, and today's steps ranked by profit. Below it, the 3-, 6- and 12-month goals in one line
 * each. The evidence is on /goal.
 */
export function GoalCard({ plan, owner, callsToday, flash, target, planItems = 0 }: {
  plan: GoalStatus[]; owner: boolean; callsToday: number; flash?: string; target?: React.ReactNode; planItems?: number;
}) {
  const s = plan[0];
  const p = s.proposal;
  const v = goalVerdict(s);
  const steps = goalSteps(p, { callsToday }).slice(0, 4);
  const longer = plan.slice(1).filter((x) => x.goal || (owner && x.proposal.proposed != null));
  if (!s.goal && (!owner || p.proposed == null)) {
    if (!owner) return target ? <section className="card goal-card" aria-label={`هدف ${s.name}`}><div className="card-body">{target}</div></section> : null;
    return (
      <section className="card goal-card" aria-labelledby="goal-h">
        <div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <h2 id="goal-h" style={{ margin: 0 }}>🏁 هدف سود {s.name}</h2>
          <p style={{ margin: 0 }}>هنوز فروش کافی ثبت نشده که هدفی واقع‌بینانه پیشنهاد شود. با ثبت فروش‌ها، اینجا هدف سود و راه رسیدن به آن را می‌بینید.</p>
          {target}
        </div>
      </section>
    );
  }
  return (
    <section className={`card goal-card${v ? ` ${v.tone}` : ''}`} aria-labelledby="goal-h">
      <div className="card-body" style={{ display: 'grid', gap: 8 }}>
        <h2 id="goal-h" style={{ margin: 0 }}>🏁 هدف سود {s.name}{s.goal && <>: {toman(s.goal.target)}</>}</h2>
        {flash === 'set' && <p className="notice" role="status" style={{ margin: 0 }}>هدف ثبت شد. هر روز همین‌جا می‌بینید کجای راه هستید.</p>}
        {flash === 'high' && <p className="notice" role="status" style={{ margin: 0 }}>هدف ثبت شد؛ ولی بیش از ۱٫۵ برابر سود معمول همان دوره است. رسیدن به آن بیشتر از ابزارهای اپ می‌خواهد.</p>}
        {!s.goal ? (
          <>
            <p style={{ margin: 0 }}>{proposalLine(p)}</p>
            <p style={{ margin: 0, fontSize: 17 }}>پیشنهاد ما برای سود خالص این ماه: <strong>{toman(p.proposed)}</strong>{p.growth_pct != null && <> (رشد {pct(p.growth_pct)})</>}</p>
            {Number(s.profit_so_far) >= Number(p.proposed) && (
              <p className="muted" style={{ margin: 0 }}>سود این ماه تا امروز {toman(s.profit_so_far)} است و همین حالا از این عدد جلوترید؛ در «عدد دیگر» هدف بالاتری بگذارید.</p>
            )}
            <form action={profitGoalAction} className="inline-form">
              <input type="hidden" name="target" value={String(p.proposed)} />
              <input type="hidden" name="horizon" value="1" />
              <button type="submit" className="btn btn-primary">همین را هدف بگذار</button>
              <Link href="/goal" className="btn">از کجا آمده؟ / عدد دیگر</Link>
            </form>
          </>
        ) : v && (
          <>
            <div className="target-bar" role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={v.pct} aria-label="پیشرفت هدف ماه">
              <span style={{ inlineSize: `${v.pct}%` }} />
            </div>
            <p style={{ margin: 0 }}><strong>{v.percent}</strong></p>
            <p style={{ margin: 0 }}>{v.headline}</p>
            {v.detail && <p className="muted" style={{ margin: 0 }}>{v.detail}</p>}
            {v.projection != null && s.state !== 'reached' && (
              <p className="muted" style={{ margin: 0 }}>با همین روند، تا آخر ماه حدود {toman(v.projection)} سود خالص می‌ماند ({pct(v.projectedPct)} هدف).</p>
            )}
            {(v.growth || v.yoy) && <p className="muted" style={{ margin: 0 }}>{v.growth} {v.yoy}</p>}
          </>
        )}
        {target}
        {/* with a day plan below, today's actions live there; the tools' list only when there is nothing ready today */}
        {planItems > 0 && s.state !== 'reached' ? (
          <p style={{ margin: 0 }}><Link href="/#plan-h">کارهای امروز برای این هدف: «برنامه امروز»</Link></p>
        ) : steps.length > 0 && s.state !== 'reached' && (
          <ol className="goal-steps">
            {steps.map((x) => (
              <li key={x.key}>
                <Link href={x.href}><strong>{x.title}</strong></Link>
                {x.monthly > 0 ? <span className="muted"> · تا {toman(x.monthly)} سود در ماه</span>
                  : x.once > 0 ? <span className="muted"> · حدود {toman(x.once)} سود یک‌باره</span> : null}
              </li>
            ))}
          </ol>
        )}
        {longer.length > 0 && (
          <ul className="goal-horizons" aria-label="هدف‌های بلندتر">
            {longer.map((x) => {
              const bar = x.goal ? Math.min(100, Math.max(0, Math.round(Number(x.achieved_pct ?? 0)))) : 0;
              return (
                <li key={x.horizon}>
                  <Link href={`/goal?h=${x.horizon}`}><strong>{HORIZON_FA[x.horizon]}</strong> <span className="muted">({x.name})</span></Link>
                  {x.goal ? (
                    <>
                      <span>هدف {toman(x.goal.target)}{x.goal.growth_pct != null && <> · رشد {pct(x.goal.growth_pct)}</>}</span>
                      <div className="target-bar thin" role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={bar} aria-label={`پیشرفت هدف ${HORIZON_FA[x.horizon]}`}>
                        <span style={{ inlineSize: `${bar}%` }} />
                      </div>
                      <span className="muted">{pct(x.achieved_pct)} هدف رسیده · {pct(x.time_pct)} زمان گذشته</span>
                    </>
                  ) : (
                    <span className="muted">پیشنهاد: {toman(x.proposal.proposed)}{x.proposal.growth_pct != null && <> (رشد {pct(x.proposal.growth_pct)})</>} · <Link href={`/goal?h=${x.horizon}`}>ثبت هدف</Link></span>
                  )}
                </li>
              );
            })}
          </ul>
        )}
        {s.goal && <p style={{ margin: 0 }}><Link href="/goal">جزئیات هدف، شواهد هر عدد و کارنامه دوره‌های قبل</Link></p>}
      </div>
    </section>
  );
}
