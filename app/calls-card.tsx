import { toman } from '@/lib/explain.mjs';
import { faDate, faInt } from '@/lib/format';
import { messageLinks, messageScript, type CallResults, type getCalls } from '@/modules/calls';
import { callAction } from './actions';

/**
 * «پیام شخصی امروز» on the home page: up to five regulars who have not come for longer than usual, why each one, and a
 * ready personal message opened in the seller's own SMS or WhatsApp with the text written (0155); nothing is sent until
 * they press send. One tap records it, and the answer if one comes. No phone calls: a message is easier for the seller.
 */
export function CallsCard({ list, results, store, own = null }: { list: Awaited<ReturnType<typeof getCalls>>['list']; results: CallResults; store: string; own?: string | null }) {
  if (list.length === 0 && results.calls === 0 && results.messages === 0) return null;
  const row = (c: typeof list[number]) => {
    const msg = messageLinks(c.phone, messageScript(c.name, store, c.favourite, own));
    return (<li key={c.customer_id}>
              <div className="calls-row">
                <div>
                  <strong>{c.name}</strong> <span className="muted">({c.code})</span>
                  <div className="muted">
                    {faInt(c.days_since)} روز است نیامده (معمولاً هر {faInt(c.usual_days)} روز)؛ در سال {toman(c.year_spend)} خرید و {toman(c.year_profit)} سود
                  </div>
                  {c.history?.last_personal_at && <div className="muted">آخرین پیگیری ثبت‌شده: {faDate(c.history.last_personal_at)}</div>}
                  {c.history?.last_sent_at && <div className="muted">آخرین پیام تبلیغاتی ارسال‌شده: {faDate(c.history.last_sent_at)}</div>}
                  {c.history?.pending_campaign && <div className="muted">یک پیام تبلیغاتی برای این مشتری در صف ارسال است.</div>}
                </div>
                <div className="calls-reach">
                  <a className="btn btn-primary" href={msg.sms}>پیامک</a>
                  <a className="btn" href={msg.whatsapp} target="_blank" rel="noopener noreferrer">واتس‌اپ</a>
                </div>
              </div>
              <details>
                <summary>متن پیام</summary>
                <p className="story-text">{messageScript(c.name, store, c.favourite, own)}</p>
              </details>
              <form action={callAction} className="calls-outcomes">
                <input type="hidden" name="customer" value={c.customer_id} />
                <button className="btn" name="outcome" value="messaged">پیام فرستادم</button>
                <details className="calls-more">
                  <summary>جواب داد</summary>
                  <button className="btn" name="outcome" value="will_buy">می‌آید / می‌خرد</button>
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
          <h2 id="calls-h" style={{ margin: 0 }}>💬 پیام به {faInt(list.length)} مشتری همیشگی</h2>
          <span className="muted">کسانی که مدتی بیشتر از معمولشان نیامده‌اند · متن آماده است، از گوشی خودتان بفرستید</span>
        </div>
        {list.length === 0 && <p className="muted" style={{ margin: 0 }}>امروز کسی نمانده است.</p>}
        {/* the first one open, the rest one tap away (a short home page on the phone) */}
        <ol className="calls-list">{list.slice(0, 1).map(row)}</ol>
        {list.length > 1 && (
          <details className="fold-more">
            <summary>{faInt(list.length - 1)} نفر دیگر</summary>
            <ol className="calls-list" start={2}>{list.slice(1).map(row)}</ol>
          </details>
        )}
        {(results.calls > 0 || results.messages > 0) && (
          <p className="muted" style={{ margin: 0 }}>
            ۳۰ روز اخیر: {faInt(results.messages + results.calls)} پیام، {faInt(results.buyers)} نفر ظرف ۱۴ روز خرید کردند
            {results.buyers > 0 ? ` (سود خالص ${toman(results.net_profit)})` : ''}. شاید بعضی بدون پیام هم می‌آمدند؛ این عدد اثر خالص پیام نیست.
          </p>
        )}
      </div>
    </section>
  );
}
