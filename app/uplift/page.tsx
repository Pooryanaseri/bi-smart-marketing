import {labels,effectLevel} from '@/modules/kpi/confidence';
import {campaignVolume} from '@/modules/kpi/volume';
import Link from 'next/link';
import { Help } from '../help';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faSigned, faTomanCompact } from '@/lib/format';
import { actionKindAction, decideCorrectionAction, holdoutAction } from '../actions';
import { getOpenInsights } from '@/modules/insights';
import { Details, Finding, Findings } from '../finding';
import { insightCards } from '../insight-findings';
import { FilterLink } from '../filter-link';
import {
  campaignEfficiencySummary, getCampaignEfficiency, actionKindName, DIMENSION_FA, DIMENSIONS, type Dimension, getCorrections, getExpectationVsRealized, getHoldoutEffect, getScoreboard, getUplift, SCORE_VERDICT_FA, stratumFa, VERDICT_FA,
} from '@/modules/uplift';

export const dynamic = 'force-dynamic';

const pp = (x: number | string | null) => faSigned(x);

/** Uplift analysis and self-correction (PDF §15 learning loop, §21): what worked for whom, and what to change. */
import { Economics } from './economics';
export default async function UpliftPage({ searchParams }: { searchParams: Promise<{ by?: string; view?: string }> }) {
  const claims = await getSessionClaims('/uplift');
  if (!claims) redirect('/');
  const { by, view } = await searchParams;
  const dim: Dimension = (DIMENSIONS as readonly string[]).includes(by ?? '') ? (by as Dimension) : 'objective';
  const asOf = analyticsAsOf();
  const owner = claims.seller_role === 'owner';
  const d = await withTenant(claims, async (db) => ({
    real: owner||claims.seller_role==='support'?await campaignVolume(db,asOf):[],
    overall: (await getUplift(db, asOf, 'overall'))[0], rows: await getUplift(db, asOf, dim),
    exp: await getExpectationVsRealized(db, asOf), corr: await getCorrections(db), hold: await getHoldoutEffect(db, asOf, 30),
    efficiency: view === 'efficiency' ? await getCampaignEfficiency(db) : null, score: await getScoreboard(db), insights: await getOpenInsights(db),
  }));
  const o = d.overall;
  // a headline number only when the effect is established (both bounds above zero); otherwise it is an estimate
  const sure = o?.verdict === 'profitable';

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>اثر واقعی کمپین‌ها</h1>
          <div className="muted">تا {faDate(asOf)} · فقط کمپین‌هایی که پنجره سنجششان تمام شده · گروه آزمون در برابر کنترل</div>
        </div>
        <div className="topbar-actions"><Link href="/kpi" className="btn">عددهای مهم</Link></div>
      </header>
      {!!d.real.length&&<details className="card card-body"><summary>فروش افزایشی هر مخاطب به قیمت ثابت</summary>
        <p>اختلاف میانگین فروش گروه دریافت‌کننده و شاهد در مهلت هر کمپین، با شاخص ۳۰روزه قیمت فهرست تا آخرین روز کامل. حداکثر ۱۲ کمپین اخیر در ۳۶۰ روز. این اعداد فروش هستند و هزینه اجرا از آن‌ها کسر نشده است.</p>
        {d.real.map(row=><p key={row.campaign}>کمپین {row.title} · {labels[effectLevel(row.estimate,row.uncertainty,Math.min(row.treated,row.control))]} · دریافت‌کننده {faInt(row.treated)} · شاهد {faInt(row.control)} · اختلاف اسمی {faTomanCompact(row.nominal)} ·
          {row.estimate==null||row.uncertainty==null?' داده قیمت یا اندازه گروه کافی نیست':<> تعدیل‌شده {faTomanCompact(row.estimate)} · بازه تقریبی ۹۵٪ از {faTomanCompact(row.estimate-row.uncertainty)} تا {faTomanCompact(row.estimate+row.uncertainty)}{Math.abs(row.estimate)<=row.uncertainty&&' · جهت اثر روشن نیست'}</>}</p>)}
        <small>حداقل ۱۰ نفر در هر گروه. تفسیر علّی نیاز به تخصیص تصادفی دارد. ارقام کمپین‌ها را با هم جمع نکنید.</small>
      </details>}

      <Findings id="find-h" empty="هنوز کمپینی با گروه مقایسه آن‌قدر سنجیده نشده که بشود درباره‌اش نتیجه گرفت.">
        {[
          ...insightCards(d.insights, ['scoreboard'], owner, '/uplift'),
          // "pays" only when the whole 95% range is above zero (0107): established, not an estimate
          ...d.score.filter((r) => r.enabled && r.verdict === 'pays').map((r) => {
            const name = actionKindName(r.kind);
            return (
              <Finding key={r.kind} tone="good" title={`«${name}» سود می‌دهد`}
                data={`${faInt(r.positive + r.not_positive)} کمپین با گروه مقایسه سنجیده شد · ${faInt(r.treated)} مشتری پیام گرفتند`}
                analysis="مشتری‌هایی که پیام گرفتند، حتی با بدبینانه‌ترین برآورد، از آن‌هایی که نگرفتند سود بیشتری دادند."
                action={r.kind.startsWith('manual_') ? 'این نوع کمپین را تکرار کنید' : 'ادامه دارد؛ کاری لازم نیست'}
                value={`دست‌کم ${faTomanCompact(r.low_95)} سود افزوده در سال گذشته`} />
            );
          }),
        ]}
      </Findings>

      <section id="efficiency-h">
        {d.efficiency ? <><h2>مقایسه بازده هزینه کمپین‌ها</h2><p>{campaignEfficiencySummary(d.efficiency)}</p></>
          : <FilterLink href="/uplift?view=efficiency#efficiency-h">کدام نوع کمپین به‌ازای هر تومان هزینه سود بیشتری داشته است؟</FilterLink>}
      </section>
      <Details open={view === 'score' || undefined} id="score-h" title="کارنامه سود هر نوع اقدام" extra={<><span className="muted">کمپین‌های ۳۶۵ روز اخیر · آزمون در برابر کنترل</span></>}>
        {d.score.length === 0 ? <p className="notice">هنوز کمپینی سنجیده نشده است. هر کمپین پس از پایان پنجره سنجش اینجا می‌آید.</p> : (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>نوع اقدام</th><th className="num">کمپین سنجیده</th><th className="num">سود اضافه (بازه ۹۵٪)</th><th className="num">هزینه</th><th>نتیجه</th><th>وضعیت</th></tr></thead>
            <tbody>{d.score.map((r) => (
              <tr key={r.kind}>
                <td>{actionKindName(r.kind)}</td>
                <td className="num">{faInt(r.positive + r.not_positive)} از {faInt(r.campaigns)}{r.too_small ? <div className="muted">{faInt(r.too_small)} کوچک</div> : null}</td>
                <td className="num">{r.incremental_net_profit == null ? '—' : <>{faTomanCompact(r.incremental_net_profit)}<div className="muted">{faTomanCompact(r.low_95)} تا {faTomanCompact(r.high_95)}</div></>}</td>
                <td className="num">{faTomanCompact(r.cost)}</td>
                <td><span className={`badge ${r.verdict === 'pays' ? 'success' : r.verdict === 'loses' ? 'danger' : 'neutral'}`}>{SCORE_VERDICT_FA[r.verdict]}</span></td>
                <td className="wrap">{r.kind.startsWith('manual_') ? '—' : r.enabled ? (owner ? (
                  <form action={actionKindAction} className="inline-form">
                    <input type="hidden" name="kind" value={r.kind} /><input type="hidden" name="op" value="off" />
                    <input name="note" placeholder="دلیل خاموش کردن" aria-label={`دلیل خاموش کردن ${r.kind}`} required={false} />
                    <button type="submit" className="btn">خاموش کن</button>
                  </form>) : 'روشن') : (
                  <>خاموش{r.switch_note && <div className="muted">{r.switch_note}</div>}
                    {owner && <form action={actionKindAction}><input type="hidden" name="kind" value={r.kind} /><input type="hidden" name="op" value="on" />
                      <button type="submit" className="btn">روشن کن</button></form>}</>)}</td>
              </tr>
            ))}</tbody>
          </table></div></div>
        )}
        <p className="muted">
          «سود داده» یعنی حتی پایین بازه ۹۵٪ جمع کمپین‌ها بالای صفر است؛ «سود نداده» یعنی بالای بازه زیر صفر است، یا سه کمپین یا بیشتر هیچ‌کدام مثبت نبوده‌اند.
          هیچ نوعی خودکار خاموش نمی‌شود؛ پیشنهادهای نوع خاموش‌شده دیگر فرستاده نمی‌شوند تا دوباره روشنش کنید. کمپین با گروه کوچک‌تر از حداقل («کوچک») در جمع نیست.
        </p>
      </Details>

      <Details id="ov-h" title="همه کمپین‌ها" extra={<><span><Help term="uplift" /> <Help term="ci95" /></span></>}>
        {!o ? <p className="notice">هنوز کمپینی با پنجره سنجش کامل نیست؛ بدون گروه مقایسه هیچ اثری ادعا نمی‌شود.</p> : (
          <div className="kpi-grid">
            <div className="kpi kpi-tile"><div className="kpi-label">افزایش نرخ خرید</div>
              {sure ? <div className="kpi-value">{pp(o.uplift_pp)} واحد درصد</div>
                : <div className="kpi-value muted">هنوز معلوم نیست</div>}
              <div className="kpi-note">{sure ? '' : `برآورد نقطه‌ای ${pp(o.uplift_pp)} واحد درصد؛ `}بازه ۹۵٪: {pp(o.uplift_pp_lo)} تا {pp(o.uplift_pp_hi)}</div></div>
            <div className="kpi kpi-tile"><div className="kpi-label">سود اضافه هر مشتری آزمون</div>
              {sure ? <div className="kpi-value">{faTomanCompact(o.net_per_treated)}</div>
                : <div className="kpi-value muted">هنوز معلوم نیست</div>}
              <div className="kpi-note">پس از هزینه پیام؛ {sure ? '' : `برآورد نقطه‌ای ${faTomanCompact(o.net_per_treated)}؛ `}بازه {faTomanCompact(o.net_lo)} تا {faTomanCompact(o.net_hi)}</div></div>
            <div className="kpi kpi-tile"><div className="kpi-label">حجم شواهد</div><div className="kpi-value">{faInt(o.campaigns)} کمپین</div>
              <div className="kpi-note">{faInt(o.treated)} مشتری آزمون، {faInt(o.control)} کنترل</div></div>
            <div className="kpi kpi-tile"><div className="kpi-label">نتیجه</div><div className="kpi-value">{VERDICT_FA[o.verdict] ?? o.verdict}</div>
              <div className="kpi-note">نرخ خرید: آزمون {faPct(o.conv_treated)}، کنترل {faPct(o.conv_control)}</div></div>
          </div>
        )}
      </Details>

      {/* a store with a few hundred customers rarely gets a clear answer from it, and it withholds every message from
          a share of customers: folded away while off */}
      <details className="advanced" open={d.hold.status !== 'off' || undefined}>
        <summary><h2 id="hold-h">پیشرفته: اثر کل بازاریابی (گروه مقایسه همیشگی)</h2></summary>
        <div className="section-head"><Help term="holdout" />
          <span className="muted">{d.hold.status === 'off' ? 'خاموش' : `${faDec(d.hold.holdout_pct)}٪ مشتریان هیچ پیام بازاریابی نمی‌گیرند`}</span></div>
        {d.hold.status === 'off' && <p className="notice">گروه مقایسه هر کمپین کوچک است و نتیجه‌ها اغلب قطعی نمی‌شوند. با کنار گذاشتن سهمی ثابت و تصادفی از مشتریان (پیشنهاد: ۵٪) از همه کمپین‌ها، اثر واقعی کل بازاریابی روی خرید و سود خالص سنجیده می‌شود.</p>}
        {d.hold.status === 'too_early' && <p className="notice">از شروع گروه مقایسه همیشگی {faDec(d.hold.days_observed ?? 0)} روز گذشته است؛ نتیجه پس از دست‌کم {faInt(d.hold.min_days ?? 7)} روز نمایش داده می‌شود.</p>}
        {d.hold.status === 'insufficient' && <p className="notice">مشتری کافی در دو گروه نیست.</p>}
        {d.hold.status === 'measured' && (
          <div className="kpi-grid">
            <div className="kpi kpi-tile"><div className="kpi-label">تغییر برآوردی نرخ خرید</div>
              <div className="kpi-value">{`${pp(d.hold.uplift_pp ?? null)} واحد درصد`}</div>
              <div className="kpi-note">بازه ۹۵٪: {pp(d.hold.uplift_pp_lo ?? null)} تا {pp(d.hold.uplift_pp_hi ?? null)} · خرید: بازاریابی‌شده {faPct(d.hold.conv_marketed)}، کنترل {faPct(d.hold.conv_holdout)}</div></div>
            <div className="kpi kpi-tile"><div className="kpi-label">تغییر برآوردی سود هر مشتری پس از هزینه پیام</div>
              <div className="kpi-value">{faTomanCompact(d.hold.net_per_marketed)}</div>
              <div className="kpi-note">بازه اطمینان تقریبی ۹۵٪ از {faTomanCompact(d.hold.net_lo)} تا {faTomanCompact(d.hold.net_hi)}</div></div>
            <div className="kpi kpi-tile"><div className="kpi-label">تغییر برآوردی سود کل (حداکثر ۳۰ روز)</div>
              <div className="kpi-value">{faTomanCompact(d.hold.total_incremental_net)}</div>
              <div className="kpi-note">{faInt(d.hold.marketed)} مشتری بازاریابی‌شده، {faInt(d.hold.holdout)} در کنترل · نتیجه: {VERDICT_FA[d.hold.verdict ?? ''] ?? '—'}</div></div>
          </div>
        )}
        {owner && d.hold.status==='measured' && <Economics effect={d.hold}/>}
        {owner && (
          <form action={holdoutAction} className="inline-form" style={{ marginBlockStart: 12 }}>
            <label htmlFor="hold-pct">سهم گروه مقایسه همیشگی (۰ تا ۲۰٪؛ ۰ = خاموش)</label>
            <input id="hold-pct" name="pct" inputMode="numeric" defaultValue={String(d.hold.holdout_pct ?? 0)} />
            <button type="submit" className="btn">ذخیره</button>
            <span className="muted">هر تغییر دوره سنجش را از نو شروع می‌کند.</span>
          </form>
        )}
      </details>

      <Details id="by-h" title="برای چه کسی کار کرد؟" extra={<><nav className="seg-control" aria-label="تفکیک">
            {DIMENSIONS.filter((x) => x !== 'overall').map((x) => (
              <FilterLink key={x} href={`/uplift?by=${x}`} className={`btn${x === dim ? ' btn-primary' : ''}`} aria-current={x === dim ? 'page' : undefined}>{DIMENSION_FA[x]}</FilterLink>
            ))}
          </nav></>}>
        {d.rows.length === 0 ? <p className="notice">داده‌ای برای این تفکیک نیست.</p> : (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>{DIMENSION_FA[dim]}</th><th className="num">کمپین</th><th className="num">آزمون / کنترل</th><th className="num">افزایش نرخ خرید (واحد درصد)</th>
              <th className="num">سود اضافه هر مشتری</th><th>نتیجه</th></tr></thead>
            <tbody>{d.rows.map((r) => (
              <tr key={r.stratum}><td>{stratumFa(r.stratum)}</td><td className="num">{faInt(r.campaigns)}</td><td className="num">{faInt(r.treated)} / {faInt(r.control)}</td>
                <td className="num">{pp(r.uplift_pp)} <span className="muted">({pp(r.uplift_pp_lo)} تا {pp(r.uplift_pp_hi)})</span></td>
                <td className="num">{faTomanCompact(r.net_per_treated)} <span className="muted">({faTomanCompact(r.net_lo)} تا {faTomanCompact(r.net_hi)})</span></td>
                <td>{r.verdict === 'unprofitable' || r.verdict === 'profitable' ? <strong>{VERDICT_FA[r.verdict]}</strong> : VERDICT_FA[r.verdict] ?? r.verdict}</td></tr>
            ))}</tbody>
          </table></div></div>
        )}
        <p className="muted">در هر کمپین، گروه آزمون با گروه مقایسه همان کمپین مقایسه شده و نتیجه کمپین‌ها با وزن n آزمون × n کنترل ÷ مجموع ترکیب شده است؛ خرید ارگانیک به کمپین نسبت داده نمی‌شود. «سودآور» یعنی هم سود خالص پس از هزینه پیام و هم افزایش نرخ خرید با اطمینان ۹۵٪ بالای صفر است؛ «زیان‌ده» یعنی سود خالص با اطمینان ۹۵٪ زیر صفر است. کمتر از حداقل اندازه گروه = «نمونه کم».</p>
      </Details>

      <Details id="exp-h" title="انتظار در برابر واقعیت" extra={<><span className="muted">کمپین‌های مشوق‌دار سنجیده‌شده</span></>}>
        {d.exp.length === 0 ? <p className="notice">هنوز کمپین مشوق‌داری سنجیده نشده است.</p> : (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>کمپین</th><th className="num">افزایش فرض‌شده</th><th className="num">افزایش سنجیده</th><th className="num">سود اضافه مورد انتظار</th><th className="num">سود اضافه واقعی</th></tr></thead>
            <tbody>{d.exp.map((e) => (
              <tr key={e.campaign_id}><td>{e.name}</td><td className="num">{pp(e.assumed_uplift_pp)}</td><td className="num">{pp(e.realized_uplift_pp)}</td>
                <td className="num">{faTomanCompact(e.expected_delta)}</td><td className="num">{faTomanCompact(e.realized_delta)}</td></tr>
            ))}</tbody>
          </table></div></div>
        )}
      </Details>

      <Details id="corr-h" title="اصلاح خودکار پیشنهادی" extra={<><span className="muted">هیچ تغییری بدون تأیید مالک اعمال نمی‌شود</span></>}>
        {d.corr.length === 0 ? <p className="notice">پیشنهادی نیست: شواهد سنجیده‌شده هنوز تغییری را توجیه نمی‌کند.</p> : (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>پیشنهاد</th><th>شواهد</th><th>وضعیت</th><th>اقدام</th></tr></thead>
            <tbody>{d.corr.map((k) => (
              <tr key={k.id}>
                <td className="wrap">{k.kind === 'uplift_cap'
                  ? `سقف افزایش اثبات‌نشده از ${faDec(k.current_value)} به ${faDec(k.proposed_value)} واحد درصد`
                  : `توقف ۹۰ روزه کمپین «${stratumFa(k.stratum.objective)}» برای گروه «${stratumFa(k.stratum.segment)}»`}</td>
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
        <p className="muted">اقدام ناموفق کورکورانه تکرار نمی‌شود. اگر کمپین‌های مشوق‌دار کمتر از فرض اثر داشته‌اند، سقف فرض پایین می‌آید تا دروازه سود واقع‌بینانه‌تر شود؛ اگر یک هدف برای یک گروه با اطمینان زیان‌ده بوده، آن ترکیب ۹۰ روز از مخاطبان کمپین‌ها کنار می‌رود.</p>
      </Details>
    </main>
  );
}
