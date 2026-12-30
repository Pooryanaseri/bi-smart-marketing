import Link from 'next/link';
import { Details, Finding, Findings } from '../finding';
import { Help } from '../help';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faDateTime, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import { modelReadiness, READINESS_FA } from '@/modules/ml/readiness.mjs';
import { decisionFa, FEATURE_FA, getUpliftModel, listModels, listRuns, MODEL_FA, MODEL_KEYS, MODEL_STATUS_FA, type Metric, type ModelRow } from '@/modules/ml';

export const dynamic = 'force-dynamic';

const RUN_FA: Record<string, string> = { train: 'آموزش', score: 'امتیازدهی', evaluate: 'ارزیابی زنده' };

function MetricRow({ label, m, money }: { label: string; m: Metric | null | undefined; money: boolean }) {
  if (!m) return null;
  return money
    ? <tr><td>{label}</td><td className="num">{faTomanCompact(m.mae ?? 0)}</td><td className="num">{m.spearman == null ? '—' : faDec(m.spearman)}</td>
        <td className="num">{m.top_decile_capture == null ? '—' : faPct(m.top_decile_capture)}</td><td className="num">{faTomanCompact(m.mean_predicted ?? 0)} / {faTomanCompact(m.mean_actual ?? 0)}</td><td className="num">{faInt(m.n)}</td></tr>
    : <tr><td>{label}</td><td className="num">{faDec(m.auc ?? 0)}</td><td className="num">{faDec(m.brier ?? 0)}</td><td className="num">{faDec(m.log_loss ?? 0)}</td><td className="num">{faInt(m.n)}</td></tr>;
}

function ModelCard({ m }: { m: ModelRow }) {
  const v = m.metrics.validation;
  const money = MODEL_FA[m.model_key]?.kind === 'linear_log';
  const show = (x: number) => (money ? faTomanCompact(x) : faPct(x));
  return (
    <div className="card" style={{ marginBlockEnd: 12 }}><div className="card-body">
      <div className="section-head"><h3><bdi dir="ltr">{m.version}</bdi> · {MODEL_STATUS_FA[m.status] ?? m.status}</h3>
        <span className="muted">آموزش {faDateTime(m.trained_at)}</span></div>
      <p>{decisionFa(m)}</p>
      <p className="muted">تقسیم زمانی: دو برش ماهانه آخر برای اعتبارسنجی · ردیف آموزش {faInt(Number(m.training.train_rows ?? 0))} · اعتبارسنجی {faInt(Number(m.training.validation_rows ?? 0))}</p>
      {v && (
        <div className="table-wrap"><table className="table-stack">
          {money
            ? <thead><tr><th>روی داده اعتبارسنجی</th><th className="num">خطای مطلق (پایین‌تر بهتر)</th><th className="num">Spearman (ترتیب)</th><th className="num">سهم دهک برتر</th><th className="num">میانگین پیش‌بینی / واقعی</th><th className="num">تعداد</th></tr></thead>
            : <thead><tr><th>روی داده اعتبارسنجی</th><th className="num">AUC (بالاتر بهتر)</th><th className="num">Brier (پایین‌تر بهتر)</th><th className="num">Log loss</th><th className="num">تعداد</th></tr></thead>}
          <tbody>
            <MetricRow label="این مدل" m={v.model} money={money} />
            <MetricRow label="قاعده (مبنا)" m={v.rule_baseline} money={money} />
            <MetricRow label="قهرمان قبلی" m={v.previous_champion} money={money} />
          </tbody>
        </table></div>
      )}
      {m.metrics.calibration && m.metrics.calibration.length > 0 && (
        <details className="evidence"><summary>کالیبراسیون (پیش‌بینی در برابر واقعیت)</summary>
          <div className="table-wrap"><table className="table-stack">
            <thead><tr><th>بازه پیش‌بینی</th><th className="num">میانگین پیش‌بینی</th><th className="num">میانگین واقعی</th><th className="num">تعداد</th></tr></thead>
            <tbody>{m.metrics.calibration.map((b) => (
              <tr key={b.from}><td>{show(b.from)} تا {show(b.to)}</td><td className="num">{show(b.predicted)}</td><td className="num">{show(b.observed)}</td><td className="num">{faInt(b.n)}</td></tr>
            ))}</tbody>
          </table></div>
        </details>
      )}
      {m.coefficients && (
        <details className="evidence"><summary>ضرایب (روی ویژگی‌های استانداردشده{money ? '؛ هدف: لگاریتم سود' : ''})</summary>
          <ul className="plain-list">{Object.entries(m.coefficients.weights).sort(([, a], [, b]) => Math.abs(b) - Math.abs(a)).map(([f, w]) => (
            <li key={f}>{FEATURE_FA[f] ?? f}: {w > 0 ? 'افزایش' : 'کاهش'} ({faDec(Math.abs(w))})</li>
          ))}</ul>
        </details>
      )}
    </div></div>
  );
}

/** In use, or not yet: with the data it still needs (the training job refuses to train below these minimums). */
function Readiness({ r }: { r: ReturnType<typeof modelReadiness> }) {
  return (
    <div style={{ display: 'grid', gap: 4, minInlineSize: 180 }}>
      <span className={`badge ${r.state === 'active' ? 'success' : 'neutral'}`}>{READINESS_FA[r.state]}</span>
      {r.progress.map((p) => (
        <span key={p.label} className="muted">{p.label}: {faInt(Math.min(p.have, p.need))} از {faInt(p.need)}{p.have >= p.need ? ' ✓' : ''}</span>
      ))}
    </div>
  );
}

/** Model registry (PDF §21): champion / challengers per model, validation vs the rule, calibration, drift and latency. */
export default async function ModelsPage() {
  const claims = await getSessionClaims('/models');
  if (!claims) redirect('/');
  const operator=await withTenant(claims,async db=>(await db.query('SELECT app.is_operator() ok')).rows[0].ok);
  if(!operator)return <main className="shell"><h1>رفتار خرید مشتریان</h1>
    <p>برای بررسی مشتریانی که احتمال دارد برنگردند و فرصت‌های خرید دوباره، گروه مشتریان را انتخاب کنید.</p>
    <Link className="btn" href="/customers">مشتریان و رفتار خرید</Link>
    <Link className="btn" href="/customers/groups">گروه‌بندی مشتریان</Link>
  </main>;
  const { models, runs, uplift } = await withTenant(claims, async (db) => ({ models: await listModels(db), runs: await listRuns(db), uplift: await getUpliftModel(db) }));

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>مدل‌های پیش‌بینی</h1>
          <div className="muted">رفتن مشتری، خرید ۳۰ روز آینده و ارزش ۱۸۰ روزه · قهرمان/چالشگر در برابر قاعده · بدون قهرمان، قاعده جایگزین است</div>
        </div>
        <div className="topbar-actions"><Link href="/kpi" className="btn">عددهای مهم</Link></div>
      </header>
      <Findings id="find-h" empty="">
        {MODEL_KEYS.map((k) => {
          const ready = modelReadiness(models.filter((m) => m.model_key === k), MODEL_FA[k].kind);
          const score = runs.find((r) => r.model_key === k && r.run_type === 'score' && r.rows > 0);
          const need = ready.progress.filter((p) => p.have < p.need).map((p) => `${p.label}: ${faInt(p.have)} از ${faInt(p.need)}`).join(' · ');
          if (ready.state === 'active' && score?.drift_flag) return (
            <Finding key={k} tone="warn" title={`${MODEL_FA[k].title}: مشتری‌های امروز با گذشته فرق دارند`}
              data={`${faInt(score.rows)} مشتری امتیاز گرفتند`} analysis="مدل روی جمعیتی آموزش دیده که با امروز فرق دارد؛ دقتش ممکن است کم شده باشد."
              action="آموزش هفتگی خودکار دوباره انجام می‌شود؛ تا آن زمان به پیش‌بینی‌ها کمتر تکیه کنید" />
          );
          if (ready.state === 'active') return (
            <Finding key={k} tone="good" title={`${MODEL_FA[k].title}: فعال`} data={score ? `${faInt(score.rows)} مشتری امتیاز گرفتند` : 'آماده امتیازدهی'}
              analysis="روی داده‌ای که ندیده بود از قاعده ساده بهتر پیش‌بینی کرد." action="پیش‌بینی‌های مشتری‌ها خودکار از این مدل می‌آید" />
          );
          return (
            <Finding key={k} title={`${MODEL_FA[k].title}: هنوز با قاعده`} data={need || 'داده هست، ولی مدل هنوز از قاعده بهتر نشده'}
              analysis={ready.state === 'rules_better' ? 'مدل آموزش دید ولی از قاعده ساده (تازگی، دفعات و مبلغ خرید و فاصله خریدها) بهتر نبود.' : 'برای مدلی که بشود به آن اعتماد کرد، داده کافی نیست.'}
              action="کاری لازم نیست؛ تا آن زمان قاعده کار می‌کند و آموزش هر هفته خودکار دوباره امتحان می‌شود" />
          );
        })}
      </Findings>

      <Details id="st-h" title="وضعیت فعلی" extra={<><span><Help term="auc" /> <Help term="psi" /></span></>}>
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th>مدل</th><th>وضعیت</th><th>منبع پیش‌بینی</th><th className="num">آخرین امتیازدهی</th><th className="num">رانش (PSI)</th><th>ارزیابی زنده</th></tr></thead>
          <tbody>{MODEL_KEYS.map((k) => {
            const champion = models.find((m) => m.model_key === k && m.status === 'champion');
            const ready = modelReadiness(models.filter((m) => m.model_key === k), MODEL_FA[k].kind);
            // a same-day re-run stores nothing new (idempotent): show the run that scored
            const score = runs.find((r) => r.model_key === k && r.run_type === 'score' && r.rows > 0) ?? runs.find((r) => r.model_key === k && r.run_type === 'score');
            const ev = runs.find((r) => r.model_key === k && r.run_type === 'evaluate');
            return (
              <tr key={k}>
                <td>{MODEL_FA[k].title}</td>
                <td><Readiness r={ready} /></td>
                <td>{champion ? <>مدل <bdi dir="ltr">{champion.version}</bdi></> : 'قاعده'}</td>
                <td className="num">{score ? `${faInt(score.rows)} مشتری · ${faInt(score.duration_ms ?? 0)} میلی‌ثانیه` : '—'}</td>
                <td className="num">{score?.psi == null ? '—' : `${faDec(score.psi)}${score.drift_flag ? ' (رانش)' : ''}`}</td>
                <td>{ev ? `خطای مطلق ${MODEL_FA[k].kind === 'linear_log' ? faTomanCompact(Number(ev.detail.mae)) : faDec(Number(ev.detail.mae))}؛ پیش‌بینی ${faDate(String(ev.detail.predicted_on))}`
                  : `هنوز پیش‌بینی‌ای به اندازه افق قدیمی نشده`}</td>
              </tr>
            );
          })}</tbody>
        </table></div></div>
        <p className="muted">رانش ۰٫۲ یا بیشتر یعنی جمعیت امروز با جمعیت اعتبارسنجی مدل فرق دارد؛ آموزش دوباره و بازبینی لازم است.</p>
      </Details>

      <Details id="up-h" title="مدل اثر پیام" extra={<><Help term="qini" />
          <span className="muted">{uplift.champion ? <>مدل فعال <bdi dir="ltr">{uplift.champion.version}</bdi></> : 'بدون مدل فعال: کمپین‌ها با قاعده گروه هدف می‌گیرند'}</span></>}>
        {!uplift.champion && <Readiness r={modelReadiness(uplift.latest ? [{ ...uplift.latest }] : [], 'uplift')} />}
        <p className="muted">به جای ارسال به همه یک گروه، پیش‌بینی می‌کند پیام رفتار کدام مشتری را واقعاً تغییر می‌دهد (احتمال خرید با پیام منهای بدون پیام). فقط وقتی فعال می‌شود که روی کمپین‌های اخیر بهتر از انتخاب تصادفی باشد (ضریب Qini با اطمینان بالای صفر)، و فقط برای کمپینی که حداقل اثر پیش‌بینی‌شده را بخواهد.</p>
        {uplift.latest ? (
          <div className="card"><div className="card-body">
            <div>آخرین آموزش: {MODEL_STATUS_FA[uplift.latest.status] ?? uplift.latest.status} · {faDate(uplift.latest.trained_at)}</div>
            <div className="muted wrap"><bdi dir="ltr">{uplift.latest.decision_reason}</bdi></div>
            {uplift.scores.customers > 0 && <div>{faInt(uplift.scores.customers)} مشتری امتیاز گرفته‌اند: {faInt(uplift.scores.positive)} با اثر مثبت، {faInt(uplift.scores.negative)} با اثر منفی (پیام برایشان مضر پیش‌بینی می‌شود).</div>}
          </div></div>
        ) : <p className="notice">آموزش هنوز کامل نشده است. داده لازم: دست‌کم ۲۰۰ مشتری آزمون و ۱۰۰ کنترل از کمپین‌های سنجیده‌شده.</p>}
      </Details>

      {models.length === 0 && <p className="notice">هنوز مدلی آموزش داده نشده است. اگر پس از به‌روزرسانی هفتگی همچنان داده‌ای نیست، به مدیر اطلاع دهید.</p>}

      {MODEL_KEYS.filter((k) => models.some((m) => m.model_key === k)).map((k) => (
        <Details key={k} id={`m-${k}`} title={`جزئیات ${MODEL_FA[k].title}`}>
          <p className="muted">هدف: {MODEL_FA[k].target} · مبنا و جایگزین: {MODEL_FA[k].rule}</p>
          {models.filter((m) => m.model_key === k).slice(0, 3).map((m) => <ModelCard key={m.id} m={m} />)}
        </Details>
      ))}

      {runs.length > 0 && (
        <Details id="rn-h" title="اجراهای اخیر">
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>مدل</th><th>نوع</th><th>روز تحلیل</th><th className="num">ردیف</th><th className="num">مدت</th><th className="num">PSI</th><th>زمان</th></tr></thead>
            <tbody>{runs.map((r, i) => (
              <tr key={i}><td>{MODEL_FA[r.model_key]?.title ?? r.model_key}</td><td>{RUN_FA[r.run_type] ?? r.run_type}</td><td>{faDate(r.as_of)}</td><td className="num">{faInt(r.rows)}</td>
                <td className="num">{r.duration_ms == null ? '—' : `${faInt(r.duration_ms)} میلی‌ثانیه`}</td>
                <td className="num">{r.psi == null ? '—' : `${faDec(r.psi)}${r.drift_flag ? ' (رانش)' : ''}`}</td><td>{faDateTime(r.created_at)}</td></tr>
            ))}</tbody>
          </table></div></div>
        </Details>
      )}
      <p className="muted">ویژگی‌ها در SQL و نقطه‌به‌نقطه از فاکتورهای معتبر ساخته می‌شوند. مدل فقط وقتی جایگزین قاعده می‌شود که روی داده اعتبارسنجی زمانی در همه معیارها بهتر باشد؛ مدل ارزش مشتری در طول زمان باید پرارزش‌ترین ۱۰٪ مشتریان را هم دست‌کم به خوبی قاعده پیدا کند.</p>
    </main>
  );
}
