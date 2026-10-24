import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import {
  actionText, evidenceText, FEATURE_FA, FINDING_FA, getCycle, getLatestRuns, getOpenInsights, getRecentInsights, heldText, STATUS_FA, valueText, type Insight,
} from '@/modules/insights';
import { decideInsightAction, undoInsightAction } from '../actions';

export const dynamic = 'force-dynamic';

const AUTOMATION_FA: Record<Insight['automation'], { text: string; tone: string }> = {
  auto: { text: 'خودکار', tone: 'success' },
  approval: { text: 'با تأیید شما', tone: 'warning' },
  info: { text: 'یادداشت', tone: 'neutral' },
};
const UNDOABLE = new Set(['set_price', 'markdown', 'pause_reorder', 'pause_action_kind', 'cash_only']);

function Subject({ i }: { i: Insight }) {
  const name = i.subject_name ?? (i.subject_type === 'store' ? 'کل فروشگاه' : i.subject_key);
  if (i.subject_type === 'customer' && i.subject_id) return <Link href={`/customers/${i.subject_id}`}>{name}</Link>;
  return <>{name}</>;
}

/** Data → analysis → insight → decision → value for every analysis that can call for an action (migration 0112). */
export default async function InsightsPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const { cycle, open, recent, runs } = await withTenant(claims, async (db) => ({
    cycle: await getCycle(db, 90), open: await getOpenInsights(db), recent: await getRecentInsights(db, 40), runs: await getLatestRuns(db),
  }));
  const runOf = new Map(runs.map((r) => [r.feature, r]));
  const stale = runs.some((r) => (r.held.stale_data ?? 0) > 0);
  const byFeature = new Map(cycle.map((c) => [c.feature, c]));
  const waiting = open.filter((i) => i.automation === 'approval');
  const notes = open.filter((i) => i.automation === 'info');

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>از داده تا ارزش</h1>
          <div className="muted">هر تحلیل به یک بینش، هر بینش به یک تصمیم و هر تصمیم به ارزشی سنجیده می‌رسد · هر شب خودکار</div>
        </div>
        <div className="topbar-actions"><Link href="/today" className="btn">امروز چه کنم؟</Link><Link href="/" className="btn">داشبورد</Link></div>
      </header>

      <section className="section" aria-labelledby="cycle-h">
        <div className="section-head"><h2 id="cycle-h">چرخه هر قابلیت</h2><span className="muted">۹۰ روز گذشته</span></div>
        <p className="muted" style={{ marginBlockStart: 0 }}>
          هیچ بینشی بدون داده کافی به شما نمی‌رسد: هر قابلیت حداقل داده خودش را دارد (تازگی داده، تعداد فروش، بازه اطمینان) و موردی که
          از آن رد نشود کنار گذاشته می‌شود و فقط تعداد و دلیلش زیر همان قابلیت می‌آید. ارزش مورد انتظار با برآورد محتاطانه (بدترین حالت) نشان داده می‌شود.
          اقدام‌های کم‌خطر و برگشت‌پذیر خودکار انجام می‌شوند. تغییر قیمت، تخفیف، توقف خرید کالا و محدود کردن نسیه به تأیید شما نیاز دارند، چون
          اشتباهشان به مشتری یا پول نقد می‌رسد. هر اقدام انجام‌شده بعد از ۲۸ روز (نسیه: ۶۰ روز) سنجیده می‌شود و تا سنجیده نشده تکرار نمی‌شود.
        </p>
        {stale && <p className="notice danger-notice">۱۴ روز است فاکتور معتبری ثبت نشده؛ تا داده تازه برسد، تحلیل‌های فروش بینشی نمی‌سازند. ورود فاکتورها را بررسی کنید.</p>}
        <div className="cycle-grid">
          {(Object.keys(FEATURE_FA) as (keyof typeof FEATURE_FA)[]).filter((f) => owner || f !== 'credit').map((f) => {
            const t = FEATURE_FA[f], c = byFeature.get(f), run = f === 'customers' ? undefined : runOf.get(f);
            const decided = c ? [c.auto_done ? `${faInt(c.auto_done)} خودکار` : null, c.approved ? `${faInt(c.approved)} تأییدشده` : null,
              c.open_approval ? `${faInt(c.open_approval)} منتظر شما` : null, c.rejected ? `${faInt(c.rejected)} ردشده` : null,
              c.undone ? `${faInt(c.undone)} برگشتی` : null].filter(Boolean).join(' · ') : '';
            return (
              <article key={f} className="card"><div className="card-body">
                <h3 style={{ margin: 0 }}><Link href={t.link}>{t.title}</Link></h3>
                {c?.last_seen && <div className="muted">آخرین: {faDate(c.last_seen)}</div>}
                <dl className="cycle-steps">
                  <dt>۱. داده</dt><dd>{t.data}</dd>
                  <dt>۲. تحلیل</dt><dd>{t.analysis}</dd>
                  {run && <><dt>داده کافی؟</dt><dd>
                    {run.checked === 0 ? 'موردی برای بررسی نبود' : `${faInt(run.checked)} مورد بررسی شد، ${faInt(run.raised)} با داده کافی`}
                    {run.checked > run.raised && <div className="muted">کنار گذاشته: {heldText(run.held)}</div>}
                  </dd></>}
                  <dt>۳. بینش</dt><dd>{c?.findings ? `${faInt(c.findings)} یافته` : 'یافته‌ای نیست'}{c && c.expired > 0 && <span className="muted"> · {faInt(c.expired)} دیگر صادق نبود</span>}</dd>
                  <dt>۴. تصمیم</dt><dd>{t.decision}{decided && <div className="muted">{decided}</div>}</dd>
                  <dt>۵. ارزش</dt><dd>{t.value}
                    {c && (c.expected_value != null || c.measured_value != null) && (
                      <div className="muted">
                        {c.expected_value != null && `مورد انتظار ${valueText(c.expected_value, null)}`}
                        {c.measured_value != null && `${c.expected_value != null ? ' · ' : ''}سنجیده ${valueText(c.measured_value, null)} (${faInt(c.measured)} مورد)`}
                      </div>
                    )}</dd>
                </dl>
              </div></article>
            );
          })}
        </div>
      </section>

      <section className="section" aria-labelledby="wait-h">
        <div className="section-head"><h2 id="wait-h">منتظر تصمیم شما</h2>
          <span className="muted">{waiting.length ? `${faInt(waiting.length)} مورد، به ترتیب ارزش مورد انتظار` : 'موردی نیست'}</span></div>
        {waiting.length === 0 ? <p className="notice">تصمیمی از تحلیل‌ها منتظر نیست.</p> : (
          <ol className="today-list">
            {waiting.map((i) => (
              <li key={i.id} className="card"><div className="card-body" style={{ display: 'grid', gap: 6 }}>
                <div className="today-head">
                  <span className="badge info">{FEATURE_FA[i.feature].title}</span>
                  <strong><Subject i={i} />: {FINDING_FA[i.finding] ?? i.finding}</strong>
                </div>
                <div className="muted">داده و تحلیل: {evidenceText(i)}</div>
                <div>پیشنهاد: <b>{actionText(i)}</b> · ارزش مورد انتظار: {valueText(i.expected_value, i.value_basis)}</div>
                <div className="muted">از {faDate(i.first_seen)} · آخرین سنجش {faDate(i.last_seen)}</div>
                {owner ? (
                  <form action={decideInsightAction} className="inline-form today-actions">
                    <input type="hidden" name="insightId" value={i.id} />
                    <input name="note" placeholder="دلیل (برای رد لازم)" aria-label={`دلیل تصمیم: ${i.subject_name ?? ''}`} />
                    <button type="submit" name="decision" value="approve" className="btn btn-primary">تأیید و اجرا</button>
                    <button type="submit" name="decision" value="reject" className="btn">رد</button>
                  </form>
                ) : <p className="muted" style={{ margin: 0 }}>تصمیم با مالک فروشگاه است.</p>}
              </div></li>
            ))}
          </ol>
        )}
      </section>

      {notes.length > 0 && (
        <section className="section" aria-labelledby="notes-h">
          <div className="section-head"><h2 id="notes-h">برای بررسی</h2></div>
          <ul className="today-list">
            {notes.map((i) => (
              <li key={i.id} className="card"><div className="card-body">
                <span className="badge neutral">{FEATURE_FA[i.feature].title}</span> {FINDING_FA[i.finding] ?? i.finding}: {evidenceText(i)} ·{' '}
                <Link href={FEATURE_FA[i.feature].link}>دیدن جزئیات</Link>
              </div></li>
            ))}
          </ul>
        </section>
      )}

      <section className="section" aria-labelledby="done-h">
        <div className="section-head"><h2 id="done-h">تصمیم‌ها و ارزش سنجیده</h2><span className="muted">۴۰ مورد اخیر</span></div>
        {recent.length === 0 ? <p className="notice">هنوز اقدامی انجام نشده است.</p> : (
          <div className="card"><div className="table-wrap"><table>
            <thead><tr><th scope="col">بینش</th><th scope="col">اقدام</th><th scope="col">چگونه</th><th scope="col">وضعیت</th><th scope="col">ارزش مورد انتظار</th><th scope="col">ارزش سنجیده</th>{owner && <th scope="col" />}</tr></thead>
            <tbody>{recent.map((i) => (
              <tr key={i.id}>
                <td><Subject i={i} /><div className="muted">{FINDING_FA[i.finding] ?? i.finding}</div></td>
                <td className="wrap">{actionText(i)}</td>
                <td><span className={`badge ${AUTOMATION_FA[i.automation].tone}`}>{i.decided_by ? 'تأیید شما' : AUTOMATION_FA[i.automation].text}</span></td>
                <td>{STATUS_FA[i.status]}{(i.executed_at ?? i.decided_at) && <div className="muted">{faDate(i.executed_at ?? i.decided_at)}</div>}
                  {i.decision_note && <div className="muted wrap">«{i.decision_note}»</div>}</td>
                <td>{valueText(i.expected_value, i.value_basis)}</td>
                <td className="wrap">{i.measured_value != null ? valueText(i.measured_value, String(i.measurement?.basis ?? '')) : i.measured_at
                  ? <span className="muted">{String(i.measurement?.verdict === 'too_few_sales' ? 'فروش کم برای قضاوت' : i.measurement?.reason ?? 'سنجش مستقیم ممکن نیست')}</span>
                  : i.status === 'done' ? <span className="muted">در انتظار سنجش</span> : '—'}</td>
                {owner && <td>{i.status === 'done' && UNDOABLE.has(i.action) && (
                  <form action={undoInsightAction} className="inline-form">
                    <input type="hidden" name="insightId" value={i.id} />
                    <input name="note" required placeholder="دلیل" aria-label="دلیل برگرداندن" style={{ inlineSize: 110 }} />
                    <button type="submit" className="btn">برگرداندن</button>
                  </form>
                )}</td>}
              </tr>
            ))}</tbody>
          </table></div></div>
        )}
      </section>
    </main>
  );
}
