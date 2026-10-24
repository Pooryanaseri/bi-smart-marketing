import { explain, FEATURE_LINK, type Feature, type Insight } from '@/modules/insights';
import { decideInsightAction } from './actions';
import { Finding } from './finding';

/** The nightly cycle's open findings for some features, as cards; the owner decides on the spot (GR-07). */
export function insightCards(insights: Insight[], features: Feature[], owner: boolean, back?: string) {
  return insights.filter((i) => features.includes(i.feature)).map((i) => {
    const e = explain(i);
    return (
      <Finding key={i.id} title={e.title} data={e.data} analysis={e.analysis} action={e.action} value={e.value} link={back ? undefined : FEATURE_LINK[i.feature]}
        tone={i.finding === 'below_cost' || i.finding === 'loss' || i.finding === 'bounced' || i.finding === 'loses' ? 'bad' : 'warn'}>
        {i.automation === 'approval' && (owner ? (
          <form action={decideInsightAction} className="inline-form today-actions">
            <input type="hidden" name="insightId" value={i.id} />
            {back && <input type="hidden" name="back" value={back} />}
            <button type="submit" name="decision" value="approve" className="btn btn-primary">انجام بده</button>
            <input name="note" placeholder="اگر رد می‌کنید، چرا؟" aria-label={`دلیل رد: ${e.title}`} />
            <button type="submit" name="decision" value="reject" className="btn">رد</button>
          </form>
        ) : <span className="muted">تصمیم با مالک است.</span>)}
      </Finding>
    );
  });
}
