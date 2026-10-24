import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faInt, faTomanCompact } from '@/lib/format';
import { getInbox, type InboxItem } from '@/modules/today';
import { decideBundleAction, decideCalibrationAction, decideCampaignAction, decideCorrectionAction, decideInsightAction, decideReferralAction, decideSuggestionAction } from '../actions';

export const dynamic = 'force-dynamic';

const KIND_FA: Record<InboxItem['kind'], string> = {
  campaign: 'کمپین', suggestion: 'پیشنهاد', bundle: 'باندل', correction: 'اصلاح خودکار', calibration: 'تنظیم آستانه', referral: 'معرفی', insight: 'از تحلیل‌ها', alert: 'هشدار',
};

/** One decision form per kind; every form returns here (back=/today). A rejection needs a reason. */
function Decide({ item }: { item: InboxItem }) {
  const action = { campaign: decideCampaignAction, suggestion: decideSuggestionAction, bundle: decideBundleAction,
    correction: decideCorrectionAction, calibration: decideCalibrationAction, referral: decideReferralAction, insight: decideInsightAction, alert: null }[item.kind];
  if (!action) return null;
  const idField = { campaign: 'campaignId', suggestion: 'suggestionId', bundle: 'bundleId', correction: 'correctionId', calibration: 'calibrationId', referral: 'referralId', insight: 'insightId', alert: '' }[item.kind];
  return (
    <form action={action} className="inline-form today-actions">
      <input type="hidden" name={idField} value={item.id} />
      <input type="hidden" name="back" value="/today" />
      {item.customerId && <input type="hidden" name="customerId" value={item.customerId} />}
      <input name="note" placeholder="دلیل (برای رد لازم)" aria-label={`دلیل تصمیم: ${item.title}`} />
      <button type="submit" name="decision" value="approve" className="btn btn-primary">تأیید</button>
      <button type="submit" name="decision" value="reject" className="btn">رد</button>
    </form>
  );
}

/** "Today": every decision that waits for the owner and every alert, in one place. */
export default async function TodayPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const owner = claims.seller_role === 'owner';
  const items = await withTenant(claims, (db) => getInbox(db, asOf));
  const decisions = items.filter((i) => i.decidable), alerts = items.filter((i) => !i.decidable);

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>امروز چه کنم؟</h1>
          <div className="muted">{faDate(asOf)} · {decisions.length ? `${faInt(decisions.length)} تصمیم منتظر شماست` : 'تصمیمی منتظر نیست'}{alerts.length ? ` · ${faInt(alerts.length)} هشدار` : ''}</div>
        </div>
        <div className="topbar-actions"><Link href="/" className="btn">داشبورد</Link><Link href="/settings" className="btn">تنظیمات</Link></div>
      </header>

      <section className="section" aria-labelledby="dec-h">
        <div className="section-head"><h2 id="dec-h">تصمیم‌ها</h2><span className="muted">به ترتیب سود خالص افزایشی مورد انتظار</span></div>
        {decisions.length === 0 ? <p className="notice">همه تصمیم‌ها گرفته شده است. کار دیگری برای امروز نیست.</p> : (
          <ol className="today-list">
            {decisions.map((i) => (
              <li key={`${i.kind}-${i.id}`} className="card"><div className="card-body">
                <div className="today-head">
                  <span className="badge info">{KIND_FA[i.kind]}</span>
                  <strong>{i.title}</strong>
                  {i.expectedProfit != null && <span className="muted">سود خالص افزایشی مورد انتظار: {faTomanCompact(i.expectedProfit)}</span>}
                </div>
                <p className="muted wrap" style={{ margin: '6px 0' }}>{i.detail} · <Link href={i.link}>جزئیات و شواهد</Link></p>
                {owner ? <Decide item={i} /> : <p className="muted" style={{ margin: 0 }}>فقط مالک فروشگاه تصمیم می‌گیرد.</p>}
              </div></li>
            ))}
          </ol>
        )}
      </section>

      <section className="section" aria-labelledby="al-h">
        <div className="section-head"><h2 id="al-h">هشدارها</h2></div>
        {alerts.length === 0 ? <p className="notice">هشداری نیست.</p> : (
          <ul className="today-list">
            {alerts.map((i) => (
              <li key={i.id} className="card"><div className="card-body">
                <div className="today-head"><span className="badge warning">{KIND_FA.alert}</span><strong>{i.title}</strong></div>
                <p className="muted wrap" style={{ margin: '6px 0 0' }}>{i.detail} · <Link href={i.link}>رسیدگی</Link></p>
              </div></li>
            ))}
          </ul>
        )}
      </section>
    </main>
  );
}
