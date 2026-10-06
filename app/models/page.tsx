import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faDateTime, faDec, faInt, faPct } from '@/lib/format';
import { decisionFa, FEATURE_FA, listModels, listRuns, MODEL_STATUS_FA, type Metric } from '@/modules/ml';

export const dynamic = 'force-dynamic';

const RUN_FA: Record<string, string> = { train: 'آموزش', score: 'امتیازدهی', evaluate: 'ارزیابی زنده' };

function MetricRow({ label, m }: { label: string; m: Metric | null | undefined }) {
  if (!m) return null;
  return <tr><td>{label}</td><td className="num">{faDec(m.auc)}</td><td className="num">{faDec(m.brier)}</td><td className="num">{faDec(m.log_loss)}</td><td className="num">{faInt(m.n)}</td></tr>;
}

/** Model registry (PDF §21): champion / challengers, validation vs the rule, calibration, drift and latency. */
export default async function ModelsPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const { models, runs } = await withTenant(claims, async (db) => ({ models: await listModels(db), runs: await listRuns(db) }));
  const champion = models.find((m) => m.status === 'champion');
  const lastScore = runs.find((r) => r.run_type === 'score');
  const lastEval = runs.find((r) => r.run_type === 'evaluate');

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>مدل‌های پیش‌بینی</h1>
          <div className="muted">مدل ریزش ۹۰ روزه · رگرسیون لجستیک با قهرمان/چالشگر · جایگزین: قاعده RFM</div>
        </div>
        <div className="topbar-actions"><Link href="/kpi" className="btn">شاخص‌ها</Link><Link href="/" className="btn">داشبورد</Link></div>
      </header>

      <section className="section" aria-labelledby="st-h">
        <div className="section-head"><h2 id="st-h">وضعیت فعلی</h2></div>
        <div className="kpi-grid">
          <div className="kpi kpi-tile"><div className="kpi-label">منبع پیش‌بینی</div>
            <div className="kpi-value">{champion ? 'مدل' : 'قاعده RFM'}</div>
            <div className="kpi-note">{champion ? <bdi dir="ltr">{champion.version}</bdi> : 'هنوز مدلی بهتر از قاعده نشده یا داده کافی نیست'}</div></div>
          <div className="kpi kpi-tile"><div className="kpi-label">آخرین امتیازدهی</div>
            <div className="kpi-value">{lastScore ? `${faInt(lastScore.duration_ms ?? 0)} میلی‌ثانیه` : '—'}</div>
            <div className="kpi-note">{lastScore ? `${faInt(lastScore.rows)} مشتری · ${faDate(lastScore.as_of)}` : 'هنوز اجرا نشده'}</div></div>
          <div className="kpi kpi-tile"><div className="kpi-label">رانش امتیازها (PSI)</div>
            <div className="kpi-value">{lastScore?.psi == null ? '—' : faDec(lastScore.psi)}</div>
            <div className="kpi-note">{lastScore?.psi == null ? 'قاعده جایگزین مبنای رانش ندارد'
              : lastScore.drift_flag ? 'رانش: جمعیت امروز با جمعیت اعتبارسنجی فرق دارد؛ آموزش دوباره و بازبینی لازم است' : 'پایدار (کمتر از ۰٫۲)'}</div></div>
          <div className="kpi kpi-tile"><div className="kpi-label">ارزیابی زنده</div>
            <div className="kpi-value">{lastEval ? faDec(Number(lastEval.detail.mae)) : '—'}</div>
            <div className="kpi-note">{lastEval ? `میانگین خطای مطلق؛ پیش‌بینی ${faDate(String(lastEval.detail.predicted_on))}، ریزش واقعی ${faPct(Number(lastEval.detail.observed_churn_rate))}`
              : 'هنوز پیش‌بینی‌ای ۹۰ روز قدیمی نشده است'}</div></div>
        </div>
      </section>

      {models.length === 0 && <p className="notice">هنوز مدلی آموزش داده نشده است. Job آموزش هفتگی (<bdi dir="ltr">npm run job:train-churn</bdi>) آن را می‌سازد.</p>}

      {models.map((m) => {
        const v = m.metrics.validation;
        return (
          <section key={m.id} className="section" aria-label={m.version}>
            <div className="section-head"><h2><bdi dir="ltr">{m.version}</bdi> · {MODEL_STATUS_FA[m.status] ?? m.status}</h2>
              <span className="muted">آموزش {faDateTime(m.trained_at)}</span></div>
            <div className="card"><div className="card-body">
              <p>{decisionFa(m)}</p>
              <p className="muted">هدف: نبود خرید معتبر تکمیل‌شده در {faInt(m.horizon_days)} روز پس از روز برش · تقسیم زمانی: دو برش ماهانه آخر برای اعتبارسنجی · ردیف آموزش {faInt(Number(m.training.train_rows ?? 0))} · اعتبارسنجی {faInt(Number(m.training.validation_rows ?? 0))}</p>
              {v && (
                <div className="table-wrap"><table>
                  <thead><tr><th>روی داده اعتبارسنجی</th><th className="num">AUC (بالاتر بهتر)</th><th className="num">Brier (پایین‌تر بهتر)</th><th className="num">Log loss</th><th className="num">تعداد</th></tr></thead>
                  <tbody>
                    <MetricRow label="این مدل" m={v.model} />
                    <MetricRow label="قاعده RFM (مبنا)" m={v.rule_baseline} />
                    <MetricRow label="قهرمان قبلی" m={v.previous_champion} />
                  </tbody>
                </table></div>
              )}
              {m.metrics.calibration && m.metrics.calibration.length > 0 && (
                <details className="evidence"><summary>کالیبراسیون (احتمال پیش‌بینی‌شده در برابر ریزش واقعی)</summary>
                  <div className="table-wrap"><table>
                    <thead><tr><th>بازه احتمال</th><th className="num">میانگین پیش‌بینی</th><th className="num">ریزش واقعی</th><th className="num">تعداد</th></tr></thead>
                    <tbody>{m.metrics.calibration.map((b) => (
                      <tr key={b.from}><td>{faPct(b.from)} تا {faPct(b.to)}</td><td className="num">{faPct(b.predicted)}</td><td className="num">{faPct(b.observed)}</td><td className="num">{faInt(b.n)}</td></tr>
                    ))}</tbody>
                  </table></div>
                </details>
              )}
              {m.coefficients && (
                <details className="evidence"><summary>ضرایب (روی ویژگی‌های استانداردشده)</summary>
                  <ul className="plain-list">{Object.entries(m.coefficients.weights).sort(([, a], [, b]) => Math.abs(b) - Math.abs(a)).map(([f, w]) => (
                    <li key={f}>{FEATURE_FA[f] ?? f}: {w > 0 ? 'افزایش' : 'کاهش'} ریسک ({faDec(Math.abs(w))})</li>
                  ))}</ul>
                </details>
              )}
            </div></div>
          </section>
        );
      })}

      {runs.length > 0 && (
        <section className="section" aria-labelledby="rn-h">
          <div className="section-head"><h2 id="rn-h">اجراهای اخیر</h2></div>
          <div className="card"><div className="table-wrap"><table>
            <thead><tr><th>نوع</th><th>روز تحلیل</th><th className="num">ردیف</th><th className="num">مدت</th><th className="num">PSI</th><th>زمان</th></tr></thead>
            <tbody>{runs.map((r, i) => (
              <tr key={i}><td>{RUN_FA[r.run_type] ?? r.run_type}</td><td>{faDate(r.as_of)}</td><td className="num">{faInt(r.rows)}</td>
                <td className="num">{r.duration_ms == null ? '—' : `${faInt(r.duration_ms)} میلی‌ثانیه`}</td>
                <td className="num">{r.psi == null ? '—' : `${faDec(r.psi)}${r.drift_flag ? ' (رانش)' : ''}`}</td><td>{faDateTime(r.created_at)}</td></tr>
            ))}</tbody>
          </table></div></div>
        </section>
      )}
      <p className="muted">ویژگی‌ها در SQL و نقطه‌به‌نقطه از فاکتورهای معتبر ساخته می‌شوند (GR-08)؛ مدل فقط وقتی جایگزین قاعده می‌شود که روی داده اعتبارسنجی زمانی هم AUC بهتر و هم Brier بدتر‌نشده داشته باشد (GR-09).</p>
    </main>
  );
}
