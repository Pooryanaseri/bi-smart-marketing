import Link from 'next/link';
import { plain } from '@/lib/plain-words.mjs';
import { faInt, faTomanCompact } from '@/lib/format';
import type { InboxItem } from '@/modules/today';
import { decideBundleAction, decideCalibrationAction, decideCampaignAction, decideCorrectionAction, decideInsightAction, decideReferralAction, decideSuggestionAction } from './actions';

const KIND_FA: Record<InboxItem['kind'], string> = {
  campaign: 'کمپین', suggestion: 'پیشنهاد', bundle: 'بسته', correction: 'اصلاح خودکار', calibration: 'تنظیم مرز', referral: 'معرفی', insight: 'از تحلیل‌ها', alert: 'هشدار',
};

// rejecting needs a reason (it is kept and the system learns from it); the usual ones are one tap away
const QUICK_REASONS = ['الان نه', 'مناسب فروشگاه من نیست', 'قبلاً خودم انجام داده‌ام'];

/** One decision per kind: «تأیید» in one tap; «رد…» opens the reasons. Every form returns home (back=/). */
function Decide({ item }: { item: InboxItem }) {
  const action = { campaign: decideCampaignAction, suggestion: decideSuggestionAction, bundle: decideBundleAction,
    correction: decideCorrectionAction, calibration: decideCalibrationAction, referral: decideReferralAction, insight: decideInsightAction, alert: null }[item.kind];
  if (!action) return null;
  const idField = { campaign: 'campaignId', suggestion: 'suggestionId', bundle: 'bundleId', correction: 'correctionId', calibration: 'calibrationId', referral: 'referralId', insight: 'insightId', alert: '' }[item.kind];
  const hidden = (
    <>
      <input type="hidden" name={idField} value={item.id} />
      <input type="hidden" name="back" value="/" />
      {item.customerId && <input type="hidden" name="customerId" value={item.customerId} />}
    </>
  );
  return (
    <div className="today-actions">
      <form action={action}>
        {hidden}
        <button type="submit" name="decision" value="approve" className="btn btn-primary">تأیید</button>
      </form>
      <details className="reject-box">
        <summary className="btn">رد…</summary>
        <div className="reject-reasons">
          {QUICK_REASONS.map((r) => (
            <form key={r} action={action}>
              {hidden}
              <input type="hidden" name="note" value={r} />
              <button type="submit" name="decision" value="reject" className="btn">{r}</button>
            </form>
          ))}
          <form action={action} className="inline-form">
            {hidden}
            <input name="note" required minLength={2} placeholder="دلیل دیگر" aria-label={`دلیل رد: ${item.title}`} />
            <button type="submit" name="decision" value="reject" className="btn">رد</button>
          </form>
        </div>
      </details>
    </div>
  );
}

/** The expected incremental net profit in words: a gain, or a loss the owner should see before saying yes. */
function Profit({ v }: { v: number }) {
  return v >= 0
    ? <span className="today-profit">سود اضافه پیش‌بینی‌شده: <strong>{faTomanCompact(v)}</strong></span>
    : <span className="today-profit loss">زیان پیش‌بینی‌شده: <strong>{faTomanCompact(-v)}</strong></span>;
}

/** Every decision that waits for the owner, then every alert (the «امروز» part of the home page). */
export function Inbox({ items, owner, coached=false, part = 'all' }: { coached?:boolean;items: InboxItem[]; owner: boolean; part?: 'all' | 'decisions' | 'alerts' }) {
  const decisions = items.filter((i) => i.decidable), alerts = items.filter((i) => !i.decidable);
  const dec = (i: InboxItem) => (<li key={`${i.kind}-${i.id}`} className="card"><div className="card-body">
                <div className="today-head">
                  <span className="badge info">{KIND_FA[i.kind]}</span>
                  <strong>{plain(i.title)}</strong>
                </div>
                {i.summary && <p className="today-summary">{i.summary}</p>}
                {i.expectedProfit != null && <Profit v={i.expectedProfit} />}
                <details className="today-more">
                  <summary>جزئیات و اعداد</summary>
                  <p className="muted wrap">{plain(i.detail)} · <Link href={i.link}>صفحه مربوط</Link></p>
                </details>
                {coached&&(i.kind==='suggestion'||i.kind==='campaign')?<Link className="btn" href="/decisions">وضعیت بررسی مربی</Link>:owner ? <Decide item={i} /> : <p className="muted" style={{ margin: 0 }}>فقط مالک فروشگاه تصمیم می‌گیرد.</p>}
              </div></li>);
  const alert = (i: InboxItem) => (<li key={i.id} className="card"><div className="card-body">
                <div className="today-head"><span className="badge warning">{KIND_FA.alert}</span><strong>{plain(i.title)}</strong></div>
                <p className="muted wrap" style={{ margin: '6px 0 0' }}>{plain(i.detail)} · <Link href={i.link}>رسیدگی</Link></p>
              </div></li>);
  return (
    <>
      {part !== 'alerts' && <section className="section" aria-labelledby="dec-h">
        <div className="section-head"><h2 id="dec-h">تصمیم‌ها</h2><span className="muted">پرسودترها اول</span></div>
        {decisions.length === 0 ? <p className="notice">همه تصمیم‌ها گرفته شده است. کار دیگری برای امروز نیست.</p> : (
          <>
            {/* the three most profitable open; the rest one tap away */}
            <ol className="today-list">{decisions.slice(0, 3).map(dec)}</ol>
            {decisions.length > 3 && (
              <details className="fold-more">
                <summary>{faInt(decisions.length - 3)} تصمیم دیگر</summary>
                <ol className="today-list" start={4}>{decisions.slice(3).map(dec)}</ol>
              </details>
            )}
          </>
        )}
      </section>}

      {part !== 'decisions' && <section className="section" aria-labelledby="al-h">
        <div className="section-head"><h2 id="al-h">هشدارها</h2></div>
        {alerts.length === 0 ? <p className="notice">هشداری نیست.</p> : (
          <>
            <ul className="today-list">{alerts.slice(0, owner?1:2).map(alert)}</ul>
            {alerts.length > (owner?1:2) && (
              <details className="fold-more">
                <summary>{faInt(alerts.length - (owner?1:2))} هشدار دیگر</summary>
                <ul className="today-list">{alerts.slice(owner?1:2).map(alert)}</ul>
              </details>
            )}
          </>
        )}
      </section>}
    </>
  );
}
