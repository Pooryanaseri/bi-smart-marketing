import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faSigned, faTomanCompact } from '@/lib/format';
import { decideCorrectionAction } from '../actions';
import {
  DIMENSION_FA, DIMENSIONS, type Dimension, getCorrections, getExpectationVsRealized, getUplift, stratumFa, VERDICT_FA,
} from '@/modules/uplift';

export const dynamic = 'force-dynamic';

const pp = (x: number | string | null) => faSigned(x);

/** Uplift analysis and self-correction (PDF §15 learning loop, §21): what worked for whom, and what to change. */
export default async function UpliftPage({ searchParams }: { searchParams: Promise<{ by?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const { by } = await searchParams;
  const dim: Dimension = (DIMENSIONS as readonly string[]).includes(by ?? '') ? (by as Dimension) : 'objective';
  const asOf = analyticsAsOf();
  const owner = claims.seller_role === 'owner';
  const d = await withTenant(claims, async (db) => ({
    overall: (await getUplift(db, asOf, 'overall'))[0], rows: await getUplift(db, asOf, dim),
    exp: await getExpectationVsRealized(db, asOf), corr: await getCorrections(db),
  }));
  const o = d.overall;
  // a headline number only when the effect is established (both bounds above zero); otherwise it is an estimate
  const sure = o?.verdict === 'profitable';

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>اثر واقعی کمپین‌ها (Uplift)</h1>
          <div className="muted">تا {faDate(asOf)} · فقط کمپین‌هایی که پنجره سنجششان تمام شده · گروه آزمون در برابر کنترل</div>
        </div>
        <div className="topbar-actions"><Link href="/kpi" className="btn">شاخص‌ها</Link><Link href="/" className="btn">داشبورد</Link></div>
      </header>

      <section className="section" aria-labelledby="ov-h">
        <div className="section-head"><h2 id="ov-h">همه کمپین‌ها</h2></div>
        {!o ? <p className="notice">هنوز کمپینی با پنجره سنجش کامل نیست؛ بدون گروه کنترل هیچ اثری ادعا نمی‌شود.</p> : (
          <div className="kpi-grid">
            <div className="kpi kpi-tile"><div className="kpi-label">افزایش نرخ خرید</div>
              {sure ? <div className="kpi-value">{pp(o.uplift_pp)} واحد درصد</div>
                : <div className="kpi-value muted">هنوز معلوم نیست</div>}
              <div className="kpi-note">{sure ? '' : `برآورد نقطه‌ای ${pp(o.uplift_pp)} واحد درصد؛ `}بازه ۹۵٪: {pp(o.uplift_pp_lo)} تا {pp(o.uplift_pp_hi)}</div></div>
            <div className="kpi kpi-tile"><div className="kpi-label">سود خالص افزایشی هر مشتری آزمون</div>
              {sure ? <div className="kpi-value">{faTomanCompact(o.net_per_treated)}</div>
                : <div className="kpi-value muted">هنوز معلوم نیست</div>}
              <div className="kpi-note">پس از هزینه پیام؛ {sure ? '' : `برآورد نقطه‌ای ${faTomanCompact(o.net_per_treated)}؛ `}بازه {faTomanCompact(o.net_lo)} تا {faTomanCompact(o.net_hi)}</div></div>
            <div className="kpi kpi-tile"><div className="kpi-label">حجم شواهد</div><div className="kpi-value">{faInt(o.campaigns)} کمپین</div>
              <div className="kpi-note">{faInt(o.treated)} مشتری آزمون، {faInt(o.control)} کنترل</div></div>
            <div className="kpi kpi-tile"><div className="kpi-label">نتیجه</div><div className="kpi-value">{VERDICT_FA[o.verdict] ?? o.verdict}</div>
              <div className="kpi-note">نرخ خرید: آزمون {faPct(o.conv_treated)}، کنترل {faPct(o.conv_control)}</div></div>
          </div>
        )}
      </section>

      <section className="section" aria-labelledby="by-h">
        <div className="section-head"><h2 id="by-h">برای چه کسی کار کرد؟</h2>
          <nav className="seg-control" aria-label="تفکیک">
            {DIMENSIONS.filter((x) => x !== 'overall').map((x) => (
              <Link key={x} href={`/uplift?by=${x}`} className={`btn${x === dim ? ' btn-primary' : ''}`} aria-current={x === dim ? 'page' : undefined}>{DIMENSION_FA[x]}</Link>
            ))}
          </nav></div>
        {d.rows.length === 0 ? <p className="notice">داده‌ای برای این تفکیک نیست.</p> : (
          <div className="card"><div className="table-wrap"><table>
            <thead><tr><th>{DIMENSION_FA[dim]}</th><th className="num">کمپین</th><th className="num">آزمون / کنترل</th><th className="num">افزایش نرخ خرید (واحد درصد)</th>
              <th className="num">سود خالص افزایشی هر مشتری</th><th>نتیجه</th></tr></thead>
            <tbody>{d.rows.map((r) => (
              <tr key={r.stratum}><td>{stratumFa(r.stratum)}</td><td className="num">{faInt(r.campaigns)}</td><td className="num">{faInt(r.treated)} / {faInt(r.control)}</td>
                <td className="num">{pp(r.uplift_pp)} <span className="muted">({pp(r.uplift_pp_lo)} تا {pp(r.uplift_pp_hi)})</span></td>
                <td className="num">{faTomanCompact(r.net_per_treated)} <span className="muted">({faTomanCompact(r.net_lo)} تا {faTomanCompact(r.net_hi)})</span></td>
                <td>{r.verdict === 'unprofitable' || r.verdict === 'profitable' ? <strong>{VERDICT_FA[r.verdict]}</strong> : VERDICT_FA[r.verdict] ?? r.verdict}</td></tr>
            ))}</tbody>
          </table></div></div>
        )}
        <p className="muted">در هر کمپین، گروه آزمون با گروه کنترل همان کمپین مقایسه شده و نتیجه کمپین‌ها با وزن n آزمون × n کنترل ÷ مجموع ترکیب شده است؛ خرید ارگانیک به کمپین نسبت داده نمی‌شود. «سودآور» یعنی هم سود خالص پس از هزینه پیام و هم افزایش نرخ خرید با اطمینان ۹۵٪ بالای صفر است؛ «زیان‌ده» یعنی سود خالص با اطمینان ۹۵٪ زیر صفر است. کمتر از حداقل اندازه گروه = «نمونه کم».</p>
      </section>

      <section className="section" aria-labelledby="exp-h">
        <div className="section-head"><h2 id="exp-h">انتظار در برابر واقعیت</h2><span className="muted">کمپین‌های مشوق‌دار سنجیده‌شده</span></div>
        {d.exp.length === 0 ? <p className="notice">هنوز کمپین مشوق‌داری سنجیده نشده است.</p> : (
          <div className="card"><div className="table-wrap"><table>
            <thead><tr><th>کمپین</th><th className="num">افزایش فرض‌شده</th><th className="num">افزایش سنجیده</th><th className="num">ΔNetProfit مورد انتظار</th><th className="num">ΔNetProfit واقعی</th></tr></thead>
            <tbody>{d.exp.map((e) => (
              <tr key={e.campaign_id}><td>{e.name}</td><td className="num">{pp(e.assumed_uplift_pp)}</td><td className="num">{pp(e.realized_uplift_pp)}</td>
                <td className="num">{faTomanCompact(e.expected_delta)}</td><td className="num">{faTomanCompact(e.realized_delta)}</td></tr>
            ))}</tbody>
          </table></div></div>
        )}
      </section>

      <section className="section" aria-labelledby="corr-h">
        <div className="section-head"><h2 id="corr-h">اصلاح خودکار پیشنهادی</h2><span className="muted">هیچ تغییری بدون تأیید مالک اعمال نمی‌شود</span></div>
        {d.corr.length === 0 ? <p className="notice">پیشنهادی نیست: شواهد سنجیده‌شده هنوز تغییری را توجیه نمی‌کند.</p> : (
          <div className="card"><div className="table-wrap"><table>
            <thead><tr><th>پیشنهاد</th><th>شواهد</th><th>وضعیت</th><th>اقدام</th></tr></thead>
            <tbody>{d.corr.map((k) => (
              <tr key={k.id}>
                <td className="wrap">{k.kind === 'uplift_cap'
                  ? `سقف افزایش اثبات‌نشده از ${faDec(k.current_value)} به ${faDec(k.proposed_value)} واحد درصد`
                  : `توقف ۹۰ روزه کمپین «${stratumFa(k.stratum.objective)}» برای سگمنت «${stratumFa(k.stratum.segment)}»`}</td>
                <td className="wrap">{k.kind === 'uplift_cap'
                  ? `افزایش سنجیده کمپین‌های مشوق‌دار ${pp(k.evidence.uplift_pp)} (حداکثر ${pp(k.evidence.uplift_pp_hi)}) از ${faInt(k.evidence.campaigns)} کمپین`
                  : `سود خالص هر مشتری ${faTomanCompact(k.evidence.net_per_treated)} (حداکثر ${faTomanCompact(k.evidence.net_hi)}) از ${faInt(k.evidence.campaigns)} کمپین`}</td>
                <td>{k.status === 'proposed' ? 'در انتظار مالک' : k.status === 'applied' ? `اعمال‌شده${k.valid_until ? ` تا ${faDate(k.valid_until)}` : ''}` : `ردشده: ${k.decision_note ?? ''}`}</td>
                <td>{owner && k.status === 'proposed' && (
                  <form action={decideCorrectionAction} className="inline-form">
                    <input type="hidden" name="correctionId" value={k.id} />
                    <input name="note" placeholder="دلیل (برای رد لازم)" aria-label="دلیل" />
                    <button type="submit" name="decision" value="approve" className="btn btn-primary">اعمال</button>
                    <button type="submit" name="decision" value="reject" className="btn">رد</button>
                  </form>)}</td>
              </tr>
            ))}</tbody>
          </table></div></div>
        )}
        <p className="muted">PDF §۱۵: اقدام ناموفق کورکورانه تکرار نمی‌شود. اگر کمپین‌های مشوق‌دار کمتر از فرض اثر داشته‌اند، سقف فرض پایین می‌آید تا دروازه سود (GR-06) واقع‌بینانه‌تر شود؛ اگر یک هدف برای یک سگمنت با اطمینان زیان‌ده بوده، آن ترکیب ۹۰ روز از مخاطبان کمپین‌ها کنار می‌رود (علت ثبت‌شده: uplift_suppressed).</p>
      </section>
    </main>
  );
}
