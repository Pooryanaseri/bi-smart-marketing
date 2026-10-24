import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { explain, FEATURE_LINK, getDataStatus, getOpenInsights, getRecentInsights, measuredText, STATUS_FA, type Insight } from '@/modules/insights';
import { decideInsightAction, undoInsightAction } from '../actions';

export const dynamic = 'force-dynamic';

const UNDOABLE = new Set(['set_price', 'markdown', 'pause_reorder', 'pause_action_kind', 'cash_only']);

/** One finding: data, analysis, action, value. */
function Card({ i, owner }: { i: Insight; owner: boolean }) {
  const e = explain(i);
  return (
    <li className="card"><div className="card-body">
      <strong>{e.title}</strong>
      <dl className="cycle-steps">
        <dt>داده</dt><dd>{e.data}</dd>
        <dt>تحلیل</dt><dd>{e.analysis} <Link href={FEATURE_LINK[i.feature]} className="muted">جزئیات</Link></dd>
        <dt>اقدام</dt><dd><b>{e.action}</b></dd>
        <dt>ارزش</dt><dd>{e.value}</dd>
      </dl>
      {i.automation === 'approval' && (owner ? (
        <form action={decideInsightAction} className="inline-form today-actions" style={{ marginBlockStart: 10 }}>
          <input type="hidden" name="insightId" value={i.id} />
          <button type="submit" name="decision" value="approve" className="btn btn-primary">انجام بده</button>
          <input name="note" placeholder="اگر رد می‌کنید، چرا؟" aria-label={`دلیل رد: ${e.title}`} />
          <button type="submit" name="decision" value="reject" className="btn">رد</button>
        </form>
      ) : <p className="muted" style={{ margin: '8px 0 0' }}>تصمیم با مالک است.</p>)}
    </div></li>
  );
}

/** Data → analysis → action → value, for each finding of the nightly analyses (0112-0113). */
export default async function InsightsPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const { open, recent, status } = await withTenant(claims, async (db) => ({
    open: await getOpenInsights(db), recent: await getRecentInsights(db, 30), status: await getDataStatus(db),
  }));

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>از داده تا ارزش</h1>
          <div className="muted">هر شب خودکار به‌روز می‌شود</div>
        </div>
        <div className="topbar-actions"><Link href="/today" className="btn">امروز چه کنم؟</Link></div>
      </header>

      {status.stale && <p className="notice danger-notice">دو هفته است فاکتوری ثبت نشده؛ تا فاکتورها برسند، پیشنهادی ساخته نمی‌شود.</p>}

      <section className="section" aria-labelledby="now-h">
        <div className="section-head"><h2 id="now-h">پیشنهادها</h2></div>
        {open.length === 0 ? <p className="notice">پیشنهادی نیست.</p> : (
          <ol className="today-list">{open.map((i) => <Card key={i.id} i={i} owner={owner} />)}</ol>
        )}
        {status.held > 0 && <p className="muted">{faInt(status.held)} مورد دیگر به‌خاطر داده ناکافی پیشنهاد نشد.</p>}
      </section>

      {recent.length > 0 && (
        <section className="section" aria-labelledby="done-h">
          <div className="section-head"><h2 id="done-h">انجام‌شده‌ها و نتیجه</h2></div>
          <div className="card"><div className="table-wrap"><table>
            <thead><tr><th scope="col">اقدام</th><th scope="col">وضعیت</th><th scope="col">ارزش مورد انتظار</th><th scope="col">ارزش واقعی</th>{owner && <th scope="col" />}</tr></thead>
            <tbody>{recent.map((i) => {
              const e = explain(i);
              return (
                <tr key={i.id}>
                  <td className="wrap">{e.title}<div className="muted">{e.action}</div></td>
                  <td>{STATUS_FA[i.status]}{i.status === 'done' && !i.decided_by ? ' (خودکار)' : ''}<div className="muted">{faDate(i.executed_at ?? i.decided_at)}</div></td>
                  <td>{i.status === 'done' ? e.value : '—'}</td>
                  <td>{measuredText(i)}</td>
                  {owner && <td>{i.status === 'done' && UNDOABLE.has(i.action) && (
                    <form action={undoInsightAction} className="inline-form">
                      <input type="hidden" name="insightId" value={i.id} />
                      <input name="note" required placeholder="چرا؟" aria-label="دلیل برگرداندن" style={{ inlineSize: 100 }} />
                      <button type="submit" className="btn">برگرداندن</button>
                    </form>
                  )}</td>}
                </tr>
              );
            })}</tbody>
          </table></div></div>
        </section>
      )}
    </main>
  );
}
