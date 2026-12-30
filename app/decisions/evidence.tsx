import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import {
  explain,
  getDataStatus,
  getOpenInsights,
  getRecentInsights,
  insightNextStep,
  measuredText,
  STATUS_FA,
} from '@/modules/insights';
import { undoInsightAction } from '../actions';
import { insightCards } from '../insight-findings';

const UNDOABLE = new Set(['set_price', 'markdown', 'pause_reorder', 'pause_action_kind', 'cash_only']);

/** Data → analysis → action → value, for each finding of the nightly analyses (0112-0113). */
export default async function Evidence() {
  const claims = await getSessionClaims('/insights');
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const { open, recent, status } = await withTenant(claims, async (db) => ({
    open: await getOpenInsights(db),
    recent: await getRecentInsights(db, 30),
    status: await getDataStatus(db),
  }));

  return (
    <section id="evidence">
      <h2>یافته‌های خودکار و نتیجه اقدام‌ها</h2>
      <small>هر شب به‌روز می‌شود.</small>
      {status.stale && (
        <p className="notice danger-notice">
          دو هفته است فاکتوری ثبت نشده؛ تا فاکتورها برسند، پیشنهادی ساخته نمی‌شود.
        </p>
      )}

      <section className="section" aria-labelledby="now-h">
        <div className="section-head">
          <h2 id="now-h">پیشنهادها</h2>
        </div>
        {open.length === 0 ? (
          <p className="notice">پیشنهادی نیست.</p>
        ) : (
          <>
            <p className="muted">
              ابتدا موارد نیازمند تأیید شما می‌آیند. در هر دسته، مبلغ برآوردی بیشتر بالاتر است. دوره اثر هر
              پیشنهاد را هم ببینید.
            </p>
            <ol className="today-list">
              {insightCards(
                open,
                ['pricing', 'dead_stock', 'product_pnl', 'scoreboard', 'buy_plan', 'credit', 'competitors'],
                owner,
              )}
            </ol>
          </>
        )}
        {status.held > 0 && (
          <p className="muted">{faInt(status.held)} مورد دیگر به‌خاطر داده ناکافی پیشنهاد نشد.</p>
        )}
      </section>

      {recent.length > 0 && (
        <section className="section" aria-labelledby="done-h">
          <div className="section-head">
            <h2 id="done-h">انجام‌شده‌ها و نتیجه</h2>
          </div>
          <div className="card">
            <div className="table-wrap">
              <table className="table-stack">
                <thead>
                  <tr>
                    <th scope="col">اقدام</th>
                    <th scope="col">وضعیت</th>
                    <th scope="col">ارزش مورد انتظار</th>
                    <th scope="col">نتیجه سنجش</th>
                    <th scope="col">قدم بعدی شما</th>
                    {owner && <th scope="col" />}
                  </tr>
                </thead>
                <tbody>
                  {recent.map((i) => {
                    const e = explain(i);
                    return (
                      <tr key={i.id}>
                        <td className="wrap">
                          {e.title}
                          <div className="muted">{e.action}</div>
                        </td>
                        <td>
                          {STATUS_FA[i.status]}
                          {i.status === 'done' && !i.decided_by ? ' (خودکار)' : ''}
                          <div className="muted">{faDate(i.executed_at ?? i.decided_at)}</div>
                        </td>
                        <td>{i.status === 'done' ? e.value : '—'}</td>
                        <td>{measuredText(i)}</td>
                        <td>{insightNextStep(i)}</td>
                        {owner && (
                          <td>
                            {i.status === 'done' && UNDOABLE.has(i.action) && (
                              <form action={undoInsightAction} className="inline-form">
                                <input type="hidden" name="insightId" value={i.id} />
                                <input
                                  name="note"
                                  required
                                  placeholder="چرا؟"
                                  aria-label="دلیل برگرداندن"
                                  style={{ inlineSize: 100 }}
                                />
                                <button type="submit" className="btn">
                                  برگرداندن
                                </button>
                              </form>
                            )}
                          </td>
                        )}
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          </div>
        </section>
      )}
    </section>
  );
}
