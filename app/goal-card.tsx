import Link from 'next/link';
import { toman } from '@/lib/explain.mjs';
import { goalSteps, goalVerdict, proposalLine } from '@/lib/goal.mjs';
import type { GoalStatus } from '@/modules/goals';
import { profitGoalAction } from './actions';

/**
 * «هدف سود این ماه» on the home page. Without a goal: the proposal from the store's own numbers and one tap to accept
 * it (owner). With one: how far the month got, whether it is ahead or behind, where it ends at this pace, and today's
 * steps ranked by the profit they can add. The evidence is on /goal.
 */
export function GoalCard({ s, owner, callsToday, flash }: { s: GoalStatus; owner: boolean; callsToday: number; flash?: string }) {
  const p = s.proposal;
  const v = goalVerdict(s);
  const steps = goalSteps(p, { callsToday }).slice(0, 3);
  if (!s.goal && (!owner || p.proposed == null)) {
    if (!owner) return null;
    return (
      <section className="card goal-card" aria-labelledby="goal-h">
        <div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <h2 id="goal-h" style={{ margin: 0 }}>🏁 هدف سود {s.month_name}</h2>
          <p style={{ margin: 0 }}>هنوز فروش کافی ثبت نشده که هدفی واقع‌بینانه پیشنهاد شود. با ثبت فروش‌ها، اینجا هدف سود ماه و راه رسیدن به آن را می‌بینید.</p>
        </div>
      </section>
    );
  }
  return (
    <section className={`card goal-card${v ? ` ${v.tone}` : ''}`} aria-labelledby="goal-h">
      <div className="card-body" style={{ display: 'grid', gap: 8 }}>
        <h2 id="goal-h" style={{ margin: 0 }}>🏁 هدف سود {s.month_name}{s.goal && <>: {toman(s.goal.target)}</>}</h2>
        {flash === 'set' && <p className="notice" role="status" style={{ margin: 0 }}>هدف این ماه ثبت شد. هر روز همین‌جا می‌بینید کجای راه هستید.</p>}
        {flash === 'high' && <p className="notice" role="status" style={{ margin: 0 }}>هدف ثبت شد؛ ولی بیش از ۱٫۵ برابر سود معمول یک ماه شماست. رسیدن به آن بیشتر از ابزارهای اپ می‌خواهد.</p>}
        {!s.goal ? (
          <>
            <p style={{ margin: 0 }}>{proposalLine(p)}</p>
            <p style={{ margin: 0, fontSize: 17 }}>پیشنهاد ما برای سود خالص این ماه: <strong>{toman(p.proposed)}</strong></p>
            {Number(s.profit_so_far) >= Number(p.proposed) && (
              <p className="muted" style={{ margin: 0 }}>سود این ماه تا امروز {toman(s.profit_so_far)} است و همین حالا از این عدد جلوترید؛ در «عدد دیگر» هدف بالاتری بگذارید.</p>
            )}
            <form action={profitGoalAction} className="inline-form">
              <input type="hidden" name="target" value={String(p.proposed)} />
              <button type="submit" className="btn btn-primary">همین را هدف بگذار</button>
              <Link href="/goal" className="btn">از کجا آمده؟ / عدد دیگر</Link>
            </form>
          </>
        ) : v && (
          <>
            <div className="target-bar" role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={v.pct} aria-label="پیشرفت هدف ماه">
              <span style={{ inlineSize: `${v.pct}%` }} />
            </div>
            <p style={{ margin: 0 }}>{v.headline}</p>
            {v.detail && <p className="muted" style={{ margin: 0 }}>{v.detail}</p>}
            {v.projection != null && s.state !== 'reached' && (
              <p className="muted" style={{ margin: 0 }}>با همین روند، تا آخر ماه حدود {toman(v.projection)} سود خالص می‌ماند.</p>
            )}
          </>
        )}
        {steps.length > 0 && s.state !== 'reached' && (
          <ol className="goal-steps">
            {steps.map((x) => (
              <li key={x.key}>
                <Link href={x.href}><strong>{x.title}</strong></Link>
                {x.monthly > 0 && <span className="muted"> · تا {toman(x.monthly)} سود در ماه</span>}
              </li>
            ))}
          </ol>
        )}
        {s.goal && <p style={{ margin: 0 }}><Link href="/goal">جزئیات هدف، شواهد هر عدد و کارنامه ماه‌های قبل</Link></p>}
      </div>
    </section>
  );
}
