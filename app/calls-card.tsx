import { toman } from '@/lib/explain.mjs';
import { faInt } from '@/lib/format';
import { callScript, messageLinks, messageScript, type CallResults, type CallRow } from '@/modules/calls';
import { callAction } from './actions';

/**
 * «۵ تماس امروز» on the home page: five regulars who are late, why each one, what to say, and one tap afterwards.
 * Calling is hard? (0155) the same customer gets a ready personal message, opened in the seller's own SMS or WhatsApp
 * with the text written; nothing is sent until they press send. Nothing to set up; the list refreshes every day.
 */
export function CallsCard({ list, results, store }: { list: CallRow[]; results: CallResults; store: string }) {
  if (list.length === 0 && results.calls === 0 && results.messages === 0) return null;
  const row = (c: CallRow) => {
    const msg = messageLinks(c.phone, messageScript(c.name, store, c.favourite));
    return (<li key={c.customer_id}>
              <div className="calls-row">
                <div>
                  <strong>{c.name}</strong> <span className="muted">({c.code})</span>
                  <div className="muted">
                    {faInt(c.days_since)} روز است نیامده (معمولاً هر {faInt(c.usual_days)} روز)؛ در سال {toman(c.year_spend)} خرید و {toman(c.year_profit)} سود
                  </div>
                </div>
                <div className="calls-reach">
                  <a className="btn btn-primary" href={`tel:${c.phone}`}>تماس</a>
                  <a className="btn" href={msg.sms}>پیامک</a>
                  <a className="btn" href={msg.whatsapp} target="_blank" rel="noopener noreferrer">واتس‌اپ</a>
                </div>
              </div>
              <details>
                <summary>چه بگویم؟</summary>
                <p className="story-text">{callScript(c.name, store, c.favourite)}</p>
              </details>
              <form action={callAction} className="calls-outcomes">
                <input type="hidden" name="customer" value={c.customer_id} />
                <span className="muted">بعد از تماس یا پیام:</span>
                <button className="btn" name="outcome" value="messaged">پیام فرستادم</button>
                <button className="btn" name="outcome" value="will_buy">می‌آید / می‌خرد</button>
                <button className="btn" name="outcome" value="reached">صحبت شد</button>
                <button className="btn" name="outcome" value="no_answer">جواب نداد</button>
                <details className="calls-more">
                  <summary>سایر</summary>
                  <button className="btn" name="outcome" value="not_interested">نمی‌خواهد</button>
                  <button className="btn" name="outcome" value="wrong_number">شماره اشتباه</button>
                </details>
              </form>
            </li>
    );
  };
  return (
    <section className="card calls-card" aria-labelledby="calls-h">
      <div className="card-body" style={{ display: 'grid', gap: 10 }}>
        <div className="section-head">
          <h2 id="calls-h" style={{ margin: 0 }}>📞 {faInt(list.length)} تماس امروز</h2>
          <span className="muted">مشتریان همیشگی که دیر کرده‌اند · تماس سخت است؟ پیام آماده بفرستید</span>
        </div>
        {list.length === 0 && <p className="muted" style={{ margin: 0 }}>امروز کسی برای تماس نمانده است.</p>}
        {/* the first call open, the rest one tap away (a short home page on the phone) */}
        <ol className="calls-list">{list.slice(0, 1).map(row)}</ol>
        {list.length > 1 && (
          <details className="fold-more">
            <summary>{faInt(list.length - 1)} تماس دیگر</summary>
            <ol className="calls-list" start={2}>{list.slice(1).map(row)}</ol>
          </details>
        )}
        {(results.calls > 0 || results.messages > 0) && (
          <p className="muted" style={{ margin: 0 }}>
            ۳۰ روز اخیر: {faInt(results.calls)} تماس و {faInt(results.messages)} پیام، {faInt(results.reached)} نفر جواب دادند و {faInt(results.buyers)} نفر ظرف ۱۴ روز خرید کردند
            {results.buyers > 0 ? ` (سود خالص ${toman(results.net_profit)})` : ''}. شاید بعضی بدون تماس هم می‌آمدند؛ این عدد اثر خالص تماس نیست.
          </p>
        )}
      </div>
    </section>
  );
}
