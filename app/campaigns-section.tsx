import Link from "next/link";
import { decideCampaignAction, dispatchCampaignAction } from './actions';
import { Details } from './finding';
import { Help } from './help';
import { sentText, smsParts } from '@/lib/sms.mjs';
import { faDate, faDec, faInt, faPct, faToman, faTomanCompact } from '@/lib/format';
import {
  campaignNextStep, CHANNEL_LABEL, DISPATCH_NOTICE, OBJECTIVE_LABEL, OUTCOME_META, outcomeMeta, REASON_LABEL, type CampaignPower, STATUS_META, TRIGGER_LABEL,
  type Campaign, type IncentiveEstimate, type MeasurementEvidence,
} from '@/modules/action-engine';
import { SEGMENT_META, type Segment } from '@/modules/customer-intelligence';

export function CampaignsSection({ campaigns, messagingEnabled, canDecide, canDispatch=canDecide, ready=[], notice, smsCost = 100, withLink = false }: {
  campaigns: Campaign[];
  messagingEnabled: boolean;
  smsCost?: number;
  withLink?: boolean;
  canDecide: boolean; canDispatch?: boolean; ready?:string[];
  notice?: string | null;
}) {
  return (
    <Details id="campaigns-h" title="کمپین‌ها و اقدام‌های بازاریابی" extra={<><span className={`badge ${messagingEnabled ? 'success' : 'danger'}`}>
          {messagingEnabled ? 'ارسال پیام فعال است' : 'ارسال پیام خاموش است (کلید قطع اضطراری)'}
        </span></>}>
      {canDecide&&<Link href="/decisions">بررسی پیشنهادها و نظر مربی</Link>}
      {notice && DISPATCH_NOTICE[notice] && (
        <p className="notice" role="status" style={{ marginBlockEnd: 12 }}>{DISPATCH_NOTICE[notice]}</p>
      )}
      {campaigns.length === 0 ? (
        <div className="card"><div className="empty">هنوز کمپینی تعریف نشده است.</div></div>
      ) : (
        <div className="campaigns">
          {campaigns.map((c) => <CampaignCard key={c.id} c={c} canDispatch={canDispatch&&(canDecide||ready.includes(c.id))} canDecide={canDecide||ready.includes(c.id)} smsCost={smsCost} withLink={withLink} />)}
        </div>
      )}
    </Details>
  );
}

function CampaignCard({ c, canDecide, canDispatch, smsCost, withLink }: { c: Campaign; canDispatch:boolean; canDecide: boolean; smsCost: number; withLink: boolean }) {
  const status = STATUS_META[c.status];
  const audience = c.risk?.audience;
  const estimate = c.risk?.incentive_estimate;
  return (
    <article className="card campaign">
      <div className="card-body">
        <header className="campaign-head">
          <div>
            <h3>{c.name}</h3>
            <div className="muted">
              {OBJECTIVE_LABEL[c.objective] ?? c.objective} · {CHANNEL_LABEL[c.channel] ?? c.channel} ·
              مخاطب: {c.segments.map((s) => SEGMENT_META[s as Segment]?.label ?? s).join('، ')}
              {c.discountPct > 0 ? ` · تخفیف ${faInt(c.discountPct)}٪` : ''}
              {c.walletAmount ? ` · اعتبار خرید ${faToman(c.walletAmount)} (${faInt(c.walletValidDays)} روز)` : ''}
            </div>
          </div>
          <span className={`badge ${status.tone}`}>{status.label}</span>
        </header>

        <blockquote className="message">{c.message}</blockquote>
        {c.channel === 'sms' && ['draft', 'pending_approval', 'approved'].includes(c.status) && (
          <MessagePreview message={c.message} treated={c.risk?.audience?.treatment ?? null} smsCost={smsCost} withLink={withLink} />
        )}

        {audience && (
          <div className="chips">
            <span>گروه آزمون: {faInt(audience.treatment)}</span>
            <span>گروه مقایسه ({faInt(c.controlGroupPct)}٪): {faInt(audience.control)}</span>
            <span>کنار گذاشته (بدون رضایت و…): {faInt(audience.excluded)}</span>
            {c.risk?.risk_score !== undefined && <span>امتیاز ریسک: {faDec(c.risk.risk_score)} از ۱۰۰</span>}
          </div>
        )}
        {c.risk?.measurable === false && ['pending_approval', 'approved', 'running'].includes(c.status) && (
          <div className="notice warn-notice">
            هشدار: هر گروه دست‌کم {faInt(c.risk.thresholds?.min_group_size ?? null)} مشتری لازم دارد تا اثر کمپین قابل‌سنجش باشد.
            با این مخاطب، نتیجه «نمونه ناکافی» خواهد بود؛ مخاطب یا درصد گروه مقایسه را بازبینی کنید.
          </div>
        )}

        {c.risk?.power && ['pending_approval', 'approved'].includes(c.status) && <PowerNote p={c.risk.power} />}

        {c.decisionNote === 'regate_non_incremental_profit' && c.status === 'approved' && (
          <div className="notice warn-notice">
            <strong>ارسال متوقف ماند: </strong>{REASON_LABEL[c.decisionNote]}
            {c.risk?.regate && <EstimateDetails e={c.risk.regate} />}
          </div>
        )}
        {c.decisionNote && c.status === 'draft' && (
          <div className="notice danger-notice">
            <strong>ارسال برای تأیید رد شد: </strong>{REASON_LABEL[c.decisionNote] ?? c.decisionNote}
            {estimate && <EstimateDetails e={estimate} />}
          </div>
        )}

        {c.status === 'pending_approval' && (
          <div className="approval">
            <p className="muted" style={{ margin: 0 }}>
              نیاز به تأیید انسانی به دلیل: {(c.risk?.approval_triggers ?? []).map((t) => TRIGGER_LABEL[t] ?? t).join('، ')}
            </p>
            {estimate && <EstimateDetails e={estimate} />}
            {canDecide ? (
              <form action={decideCampaignAction} className="decide">
                <input type="hidden" name="campaignId" value={c.id} />
                <label className="sr-only" htmlFor={`note-${c.id}`}>توضیح تصمیم</label>
                <input id={`note-${c.id}`} name="note" className="input" placeholder="توضیح (برای رد کردن الزامی است)" />
                <button className="btn btn-primary" name="decision" value="approve" type="submit">تأیید و آماده‌سازی ارسال</button>
                <button className="btn" name="decision" value="reject" type="submit">رد کمپین</button>
              </form>
            ) : (
              <p className="notice">تأیید کمپین اشتراکی در صف بررسی مربی انجام می‌شود.</p>
            )}
          </div>
        )}

        {c.status === 'approved' && (
          canDispatch ? (
            <form action={dispatchCampaignAction} className="decide">
              <input type="hidden" name="campaignId" value={c.id} />
              <button className="btn btn-primary" type="submit">شروع ارسال به گروه آزمون</button>
              <span className="muted">گروه مقایسه پیامی دریافت نمی‌کند تا اثر واقعی کمپین سنجیده شود.</span>
            </form>
          ) : (
            <p className="notice">ارسال فقط توسط مالک با تأیید معتبر همین نسخه امکان دارد.</p>
          )
        )}

        {c.measurement && c.outcome && <Measurement m={c.measurement} outcome={c.outcome} />}

        {c.startsAt && (
          <div className="muted" style={{ marginBlockStart: 8 }}>
            شروع: {faDate(c.startsAt)} · در صف: {faInt(c.logs.queued)} · ارسال‌شده: {faInt(c.logs.sent)} ·
            تحویل‌شده: {faInt(c.logs.delivered)} · کلیک: {faInt(c.logs.clicked)} · ناموفق: {faInt(c.logs.failed)} · مسدودشده (رضایت/سقف/لغو): {faInt(c.logs.suppressed)}
          </div>
        )}
      </div>
    </article>
  );
}

function EstimateDetails({ e }: { e: NonNullable<Campaign['risk']>['incentive_estimate'] & object }) {
  return (
    <details className="evidence" style={{ marginBlockStart: 8 }}>
      <summary>محاسبه سود اضافه مورد انتظار: {faTomanCompact(e.expected_delta_net_profit)}</summary>
      <ul>
        <li>{faInt(e.treated_customers)} مشتری در گروه آزمون؛ احتمال خرید بدون پیشنهاد در پنجره: {faPct(e.avg_organic_purchase_probability)}</li>
        <li>افزایش احتمال خرید به‌کاررفته: {faDec(e.expected_uplift_pp)} واحد درصد · {e.wallet_credit
          ? <>اعتبار خرید: {faToman(e.wallet_credit)} برای هر مشتری؛ اعتبار مورد انتظارِ خرج‌شده (خریداران ارگانیک هم خرج می‌کنند): {faTomanCompact(e.expected_credit_spent ?? 0)}</>
          : <>تخفیف: {faInt(e.discount_pct ?? 0)}٪</>}</li>
        {e.uplift && <UpliftSource u={e.uplift} />}
        <li>میانگین سبد: {faTomanCompact(e.avg_order_value)} · حاشیه سود: {faPct(e.avg_margin)}</li>
        <li>سود مورد انتظار با پیشنهاد {faTomanCompact(e.expected_profit_with_offer)} − بدون پیشنهاد {faTomanCompact(e.expected_profit_without_offer)}{e.wallet_credit ? <> − اعتبار خرج‌شده {faTomanCompact(e.expected_credit_spent ?? 0)}</> : null} − هزینه پیام {faTomanCompact(e.message_cost)}</li>
      </ul>
    </details>
  );
}

/** GR-09: say where the uplift came from — measured history or an unproven claim. */
function UpliftSource({ u }: { u: NonNullable<IncentiveEstimate['uplift']> }) {
  if (u.source === 'measured') {
    return (
      <li>
        منبع: {faInt(u.measured_campaigns)} کمپین سنجیده‌شده همین فروشگاه با همین نوع مشوق — خرید گروه آزمون {faPct(u.treatment?.conversion_rate ?? null)} در برابر
        کنترل {faPct(u.control?.conversion_rate ?? null)} (افزایش {faDec(u.measured_uplift_pp ?? null)} واحد؛ کران پایین ۹۵٪: {faDec(u.lower95_uplift_pp ?? null)}).
        عدد واردشده ({faDec(u.asserted_uplift_pp)}) فقط می‌تواند آن را کمتر کند.
      </li>
    );
  }
  return (
    <li>
      منبع: هنوز کمپین سنجیده‌شده‌ای با این نوع مشوق نیست؛ عدد واردشده ({faDec(u.asserted_uplift_pp)}) با سقف {faDec(u.cap_pp ?? null)} واحد محدود شد.
      اگر این کمپین با گروه مقایسه کافی سنجیده شود، کمپین‌های بعدی با همین مشوق به‌جای این فرض از نتیجه واقعی آن استفاده می‌کنند.
    </li>
  );
}

/** What the customer receives (with the opt-out link), its SMS parts and the real message cost (item 12). */
function MessagePreview({ message, treated, smsCost, withLink }: { message: string; treated: number | null; smsCost: number; withLink: boolean }) {
  const text = sentText(message, undefined, withLink);
  const p = smsParts(text), alone = smsParts(message);
  return (
    <details className="evidence">
      <summary>پیش‌نمایش پیامک: {faInt(p.chars)} نویسه · {faInt(p.parts)} بخش{treated != null ? ` · هزینه حدود ${faTomanCompact(treated * p.parts * smsCost)}` : ''}</summary>
      <pre className="sms-preview">{text}</pre>
      <p className="muted" style={{ margin: 0 }}>
        پیامک فارسی تا ۷۰ نویسه یک بخش است و بیشتر از آن هر ۶۷ نویسه یک بخش. {withLink ? 'پیوند کوتاه فروشگاه و پیوند لغو اشتراک که برای هر مشتری جداگانه ساخته می‌شوند' : 'پیوند لغو اشتراک که برای هر مشتری جداگانه ساخته می‌شود'}
        {' '}{faInt(p.chars - alone.chars)} نویسه اضافه می‌کند. اگر سرویس پیامک شما هر بخش را جدا حساب کند، هزینه هر پیام {faInt(p.parts)} برابر
        {' '}{faTomanCompact(smsCost)} است{treated != null ? ` و برای ${faInt(treated)} مشتری گروه آزمون حدود ${faTomanCompact(treated * p.parts * smsCost)}` : ''}.
        برآورد سود کمپین فعلاً هزینه هر پیام را یک‌بخشی حساب می‌کند.
      </p>
    </details>
  );
}

/** Sample size before launch (0042): can this audience show the effect we hope for? Advice, not a block. */
function PowerNote({ p }: { p: CampaignPower }) {
  const src = p.planning_uplift_source === 'measured_point_estimate' ? 'برآورد کمپین‌های قبلی همین هدف' : 'فرض تنظیمات';
  if (p.verdict === 'adequate') {
    return <p className="muted">حجم نمونه کافی است: کوچک‌ترین اثری که این آزمون می‌تواند ببیند {faDec(p.mde_pp)} واحد درصد است و اثر مورد انتظار ({src}) {faDec(p.planning_uplift_pp)} واحد درصد.</p>;
  }
  if (p.verdict === 'underpowered') {
    return (
      <div className="notice warn-notice">
        <Help term="mde" />{' '}
        حجم نمونه کم است: با این مخاطب فقط اثری بزرگ‌تر از {faDec(p.mde_pp)} واحد درصد دیده می‌شود، ولی اثر مورد انتظار ({src}) {faDec(p.planning_uplift_pp)} واحد درصد است.
        نتیجه به احتمال زیاد «قطعی نیست» خواهد شد. برای دیدن این اثر حدود {faInt(p.needed_audience)} مشتری (آزمون و کنترل با همین نسبت) لازم است؛
        مخاطب را بزرگ‌تر یا پنجره سنجش را بلندتر کنید، یا آگاهانه به‌عنوان آزمایش کوچک اجرا کنید.
      </div>
    );
  }
  if (p.verdict === 'no_expected_effect') {
    return <p className="muted">اثری برای این کمپین پیش‌بینی نمی‌شود (اثر اندازه‌گیری‌شده قبلی صفر یا منفی بوده است)؛ کوچک‌ترین اثر قابل‌دیدن {faDec(p.mde_pp)} واحد درصد.</p>;
  }
  return null;
}

function Measurement({ m, outcome }: { m: MeasurementEvidence; outcome: keyof typeof OUTCOME_META }) {
  const meta = outcomeMeta(outcome, m.delta_net_profit);
  const ci = m.delta_net_profit_95;
  const sure = outcome === 'positive';
  const rows: [string, (g: MeasurementEvidence['treatment']) => string][] = [
    ['مشتری', (g) => faInt(g.customers)],
    ['خرید کرده‌اند', (g) => `${faInt(g.converters)} (${faPct(g.conversion_rate)})`],
    ['سود خالص در پنجره', (g) => faTomanCompact(g.net_profit)],
    ['میانگین سود هر مشتری', (g) => faTomanCompact(g.mean_net_profit)],
  ];
  return (
    <div className="measure">
      <div className="measure-head">
        <span className={`badge ${meta.tone}`}>{meta.label}</span>
        {sure
          ? <span className="measure-delta">سود اضافه: {faTomanCompact(m.delta_net_profit)}</span>
          : <span className="measure-delta muted">برآورد نقطه‌ای سود اضافه: {faTomanCompact(m.delta_net_profit)}</span>}
        {ci ? <span className="muted">بازه ۹۵٪: {faTomanCompact(ci[0])} تا {faTomanCompact(ci[1])}</span> : null}
      </div>
      <div className="table-wrap">
        <table className="ab">
          <thead><tr><th>شاخص (پنجره {faInt(m.window.days)} روزه)</th><th className="num">گروه آزمون</th><th className="num">گروه مقایسه</th></tr></thead>
          <tbody>
            {rows.map(([label, f]) => (
              <tr key={label}><td>{label}</td><td className="num">{f(m.treatment)}</td><td className="num">{f(m.control)}</td></tr>
            ))}
          </tbody>
        </table>
      </div>
      <p className="muted" style={{ marginBlockEnd: 0 }}>
        سود اضافه = {faInt(m.treatment.customers)} × (میانگین آزمون − میانگین کنترل) = {faTomanCompact(m.incremental_net_profit)}،
        منهای هزینه پیام {faTomanCompact(m.message_cost)}{m.wallet_cost ? <> و اعتبار خرید خرج‌شده {faTomanCompact(m.wallet_cost)}</> : null}. خریدهای ارگانیک گروه مقایسه از اثر کمپین کم شده است.
        {m.significant_95
          ? ` تفاوت نرخ خرید در سطح ۹۵٪ معنادار است (z = ${faDec(m.conversion_z_score)}).`
          : ` تفاوت نرخ خرید هنوز در سطح ۹۵٪ معنادار نیست (z = ${faDec(m.conversion_z_score)}).`}
        {outcome === 'not_positive' && !(Number(m.delta_net_profit) > 0) ? ' این اقدام نباید کورکورانه تکرار شود؛ ابتدا علت را بررسی کنید.' : ''}
        {outcome === 'not_positive' && Number(m.delta_net_profit) > 0 ? ' «مثبت» فقط وقتی گفته می‌شود که هم سود خالص و هم افزایش نرخ خرید با اطمینان ۹۵٪ بالای صفر باشند.' : ''}
      </p>
      <p><strong>قدم بعدی شما</strong> · {campaignNextStep(outcome, m.delta_net_profit)}</p>
      {m.variants && <Variants v={m.variants} />}
    </div>
  );
}

const WINNER_FA = {
  a: 'متن الف بهتر بود', b: 'متن ب بهتر بود', no_difference: 'تفاوت معناداری نیست', pending: 'پنجره سنجش هنوز تمام نشده', insufficient_sample: 'نمونه کافی نیست',
} as const;

/** A/B of the wording inside the treatment group (migration 0082). */
function Variants({ v }: { v: NonNullable<MeasurementEvidence['variants']> }) {
  const ci = v.mean_net_profit_b_minus_a_95;
  return (
    <div style={{ marginBlockStart: 12 }}>
      <div className="measure-head"><strong>آزمون متن پیام</strong>
        <span className={`badge ${v.winner === 'a' || v.winner === 'b' ? 'success' : 'neutral'}`}>{WINNER_FA[v.winner]}</span></div>
      <div className="table-wrap"><table className="ab">
        <thead><tr><th>متن</th><th className="num">مشتری</th><th className="num">خرید کرده‌اند</th><th className="num">میانگین سود هر مشتری</th></tr></thead>
        <tbody>{(['a', 'b'] as const).map((k) => (
          <tr key={k}>
            <td className="wrap"><strong>{k === 'a' ? 'الف' : 'ب'}:</strong> {v[k].text}</td>
            <td className="num">{faInt(v[k].customers)}</td>
            <td className="num">{faInt(v[k].converters)} ({faPct(v[k].conversion_rate)})</td>
            <td className="num">{faTomanCompact(v[k].mean_net_profit)}</td>
          </tr>
        ))}</tbody>
      </table></div>
      <p className="muted" style={{ marginBlockEnd: 0 }}>
        ب منهای الف: نرخ خرید z = {faDec(v.conversion_z_b_minus_a)}، میانگین سود {faTomanCompact(v.mean_net_profit_b_minus_a)}
        {ci ? ` (بازه ۹۵٪: ${faTomanCompact(ci[0])} تا ${faTomanCompact(ci[1])})` : ''}.
        برنده فقط وقتی اعلام می‌شود که هم نرخ خرید و هم سود با اطمینان ۹۵٪ به نفع آن باشند. هر دو متن هزینه پیامک یکسانی دارند.
      </p>
    </div>
  );
}
