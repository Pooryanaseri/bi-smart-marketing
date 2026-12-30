import Link from 'next/link';
import { plain } from '@/lib/plain-words.mjs';
import { faDateTime, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import { SEGMENT_META, type Segment } from '@/modules/customer-intelligence';
import { INCENTIVE_LABEL, LADDER, REASON_CODE_FA, RISK_META, STATUS_LABEL, TONE_LABEL, TYPE_LABEL, type Journey, type Suggestion } from '@/modules/suggestions';
import { CHANNEL_FA as INQ_CHANNEL_FA } from '@/modules/inquiries';
import { decideSuggestionAction } from './actions';

/** Decision & Action Engine (PDF §14): every open suggestion with its evidence (GR-09). */
export function SuggestionsSection({ items, summary, outcomes, journey, canDecide, ready=[] }: {
  ready?:string[];
  items: Suggestion[]; summary: { type: string; status: string; n: number }[];
  outcomes: { treated: number; treatedBuyers: number; control: number; controlBuyers: number; treatedNetProfit: number };
  journey: Journey;
  canDecide: boolean;
}) {
  const noAction = summary.filter((s) => s.type === 'no_action').reduce((a, s) => a + s.n, 0);
  const pending = items.filter((s) => s.status === 'pending_approval').length;
  return (
    <section className="section" aria-labelledby="sugg-h">
      <div className="section-head">
        <h2 id="sugg-h">پیشنهادهای هوشمند</h2>
        {canDecide&&<Link href="/decisions">بررسی و تأیید پیشنهادها</Link>}
        <span className="muted">
          {faInt(items.length)} باز · {faInt(pending)} منتظر تأیید · {faInt(noAction)} «بدون اقدام» با دلیل در ۷ روز اخیر
        </span>
      </div>
      {outcomes.treated + outcomes.control > 0 && (
        <p className="notice" role="status" style={{ marginBlockEnd: 12 }}>
          نتیجه ۷روزه پیشنهادهای اجراشده در ۳۰ روز اخیر: {faInt(outcomes.treatedBuyers)} خرید از {faInt(outcomes.treated)} مشتری پیام‌گرفته
          ({faPct(outcomes.treated ? outcomes.treatedBuyers / outcomes.treated : null)}) در برابر {faInt(outcomes.controlBuyers)} از {faInt(outcomes.control)} مشتری گروه مقایسه
          ({faPct(outcomes.control ? outcomes.controlBuyers / outcomes.control : null)}). فقط تفاوت این دو اثر پیام است، نه کل خریدها.
        </p>
      )}
      <JourneyNote j={journey} />
      {items.length === 0 ? (
        <div className="card"><div className="empty">پیشنهاد بازی نیست. محاسبه شبانه پیشنهادها را از گروه‌ها، موجودی و قواعد سبد خرید می‌سازد.</div></div>
      ) : (
        <div className="card"><div className="table-wrap"><table className="sugg-table table-stack">
          <thead><tr><th>پیشنهاد</th><th>هدف</th><th>کانال و لحن</th><th className="num">سود خالص مورد انتظار</th><th>وضعیت</th><th>چرا؟</th></tr></thead>
          <tbody>{items.slice(0, VISIBLE).map((s) => <SuggestionRow key={s.id} s={s} canDecide={canDecide||ready.includes(s.id)} />)}</tbody>
        </table></div>
        {items.length > VISIBLE && (
          <details className="evidence" style={{ padding: '8px 12px' }}>
            <summary>نمایش {faInt(items.length - VISIBLE)} پیشنهاد دیگر</summary>
            <div className="table-wrap"><table className="sugg-table table-stack">
              <tbody>{items.slice(VISIBLE).map((s) => <SuggestionRow key={s.id} s={s} canDecide={canDecide||ready.includes(s.id)} />)}</tbody>
            </table></div>
          </details>
        )}
        </div>
      )}
    </section>
  );
}

const VISIBLE = 10;

/** First -> second purchase journey (0083): when the reminder goes and what it did against its control group. */
function JourneyNote({ j }: { j: Journey }) {
  const g = j.gap;
  const sp = j.steps.second_purchase;
  return (
    <p className="muted" style={{ marginBlockEnd: 12 }}>
      سفر خرید دوم: خوشامد یک بار؛ یادآوری خرید دوم {faInt(g.days)} روز پس از اولین خرید
      {g.source === 'median'
        ? ` (میانه فاصله خرید اول تا دوم در ${faInt(g.second_purchases)} مشتری این فروشگاه)`
        : ' (پیش‌فرض؛ هنوز کمتر از ۲۰ خرید دوم ثبت شده)'}
      {g.repeat_rate_180d !== null && `؛ ${faPct(g.repeat_rate_180d)} از ${faInt(g.repeat_cohort)} خریدار اول ظرف ۱۸۰ روز دوباره خریده‌اند`}.
      {sp && sp.treatment.measured > 0 && sp.control.measured > 0 &&
        ` در ۱۸۰ روز اخیر: خرید ${faPct(sp.treatment.rate)} در گروه پیام‌گرفته (${faInt(sp.treatment.measured)} نفر) در برابر ${faPct(sp.control.rate)} در گروه مقایسه (${faInt(sp.control.measured)} نفر)؛ نمونه کوچک اثر قطعی نیست.`}
    </p>
  );
}

export function SuggestionRow({ s, canDecide }: { s: Suggestion; canDecide: boolean }) {
  return (
    <tr>
              <td>
                <div><span className="badge info">{TYPE_LABEL[s.type] ?? s.type}</span> {plain(s.title)}</div>
                <div className="muted wrap" style={{ fontSize: 12 }}>{plain(s.description)}</div>
              </td>
              <td>
                {s.customerId
                  ? <Link href={`/customers/${s.customerId}`}>{s.customerName ?? s.customerCode}</Link>
                  : s.productName}
              </td>
              <td className="wrap" style={{ fontSize: 13 }}>
                {s.channel === 'dashboard' ? 'هشدار در اپ' : s.channel === 'sms' ? 'پیامک' : '—'}{s.tone !== 'neutral' && ` · ${TONE_LABEL[s.tone]}`}
                <div className="muted">{INCENTIVE_LABEL[s.incentive]}</div>
              </td>
              <td className="num">{s.engine === 'inventory' ? '—' : faTomanCompact(s.expectedNetProfit)}</td>
              <td>
                <span className={`badge ${RISK_META[s.risk].tone}`}>{RISK_META[s.risk].label}</span>
                <div className="muted" style={{ fontSize: 12 }}>{s.status==='pending_approval'&&canDecide?'منتظر تصمیم نهایی مالک':STATUS_LABEL[s.status]}</div>
                {s.status === 'pending_approval' && canDecide && (
                  <form action={decideSuggestionAction} className="decide" style={{ marginBlockStart: 6 }}>
                    <input type="hidden" name="suggestionId" value={s.id} />
                    <input name="note" className="input" placeholder="توضیح (برای رد الزامی)" aria-label="توضیح تصمیم" />
                    <button className="btn btn-primary" name="decision" value="approve" type="submit">تأیید</button>
                    <button className="btn" name="decision" value="reject" type="submit">رد</button>
                  </form>
                )}
              </td>
              <td className="wrap"><Evidence s={s} /></td>
            </tr>
  );
}

function Evidence({ s }: { s: Suggestion }) {
  const r = s.reason as Record<string, unknown> & { uplift?: Record<string, unknown>; ladder?: { step: number; previous_failures: number }; rule?: Record<string, unknown> };
  // next best action (0081) and the dead-stock markdown plan (0080)
  const nba = r.next_best_action as { candidates: { action: string; allowed: boolean; expected_net_profit: number | null }[] } | null | undefined;
  const plan = r.markdown_plan as { stages: { depth_pct: number; days: number }[]; expected_delta_net_profit: number } | null | undefined;
  // first -> second purchase journey and VIP cadence (0083)
  const repl = r.replenishment as { days_since: number; quantity: number; cycle: { days: number; source: string; median_days: number | null; cv: number | null; intervals: number } } | null | undefined;
  const cart = r.checkout as { items: number; total_amount: number; margin: number | null; started_at: string; payment_failed: boolean } | null | undefined;
  const inq = r.inquiry as { channel: string; outcome: string; on_hand_now: number; in_stock_then?: boolean | null; offer_after_days?: number } | null | undefined;
  const disc = r.discount as { discount_pct: number; set_by?: string; organic_purchase_probability: number; purchase_probability_with_discount: number } | null | undefined;
  const journey = r.journey as { step?: number; days_since_first_purchase?: number; typical_gap?: { days: number }; cadence_days?: number } | null | undefined;
  return (
    <details className="evidence">
      <summary>شواهد</summary>
      <ul>
        {'segment' in r && <li>گروه {SEGMENT_META[r.segment as Segment]?.label ?? String(r.segment)} (امتیاز از ۵ — تازگی خرید {faInt(r.r_score as number)}، دفعات {faInt(r.f_score as number)}، مبلغ {faInt(r.m_score as number)})</li>}
        {r.uplift && (
          <li>
            افزایش احتمال خرید: {faPct(Number(r.uplift.used_uplift_pp) / 100)}{' '}
            {r.uplift.source === 'measured' ? `(سنجیده در ${faInt(r.uplift.measured_campaigns as number)} کمپین)` : '(اثبات‌نشده؛ پیش‌فرض تنظیمات)'}
          </li>
        )}
        {r.rule && <li>قاعده سبد خرید: اطمینان {faPct(Number(r.rule.confidence))}، بالابری {faDec(r.rule.lift as number)}، نمونه {faInt(r.rule.sample_size as number)}</li>}
        {'aov' in r && r.aov !== null && <li>میانگین سبد {faTomanCompact(r.aov as number)} · حاشیه {faPct(r.margin as number)} · هزینه پیام {faTomanCompact(r.message_cost as number)}</li>}
        {repl && (
          <li>آخرین خرید این کالا {faInt(repl.days_since)} روز پیش؛ دوره خرید دوباره {faInt(repl.cycle.days)} روز
            {repl.cycle.source === 'owner' ? ' (تعیین‌شده توسط مالک)' : ` (میانه ${faInt(repl.cycle.intervals)} خرید دوباره، پراکندگی ${faDec(repl.cycle.cv ?? 0)})`}
            · سود هر واحد {faTomanCompact(r.unit_profit as number)} · موجودی {faInt(r.on_hand as number)}</li>
        )}
        {cart && (
          <li>سفارش {faInt(cart.items)} قلمی به ارزش {faTomanCompact(cart.total_amount)} در {faDateTime(cart.started_at)} شروع شد
            {cart.payment_failed ? ' و پرداختش ناموفق بود' : ' و پرداخت نشد'}؛ سود این سبد {faTomanCompact(cart.margin ?? 0)}</li>
        )}
        {inq && (
          <li>استعلام {(INQ_CHANNEL_FA as Record<string, string>)[inq.channel] ?? inq.channel}
            {inq.in_stock_then === false ? '؛ آن زمان ناموجود بود' : inq.in_stock_then === true ? '؛ آن زمان موجود بود' : ''}
            {inq.offer_after_days ? `؛ پیشنهاد ${faInt(inq.offer_after_days)} روز پس از استعلام` : ''} · موجودی اکنون {faInt(inq.on_hand_now)}</li>
        )}
        {disc?.set_by === 'owner' && (
          <li>تخفیف {faInt(disc.discount_pct)}٪ (تعیین مالک): احتمال خرید بدون تخفیف {faPct(disc.organic_purchase_probability)}، با تخفیف {faPct(disc.purchase_probability_with_discount)}؛ همه خریداران تخفیف می‌گیرند</li>
        )}
        {journey?.step === 0 && <li>سفر خرید دوم، مرحله ۱ از ۲: خوشامد (فقط یک بار)</li>}
        {journey?.step === 1 && journey.typical_gap && (
          <li>سفر خرید دوم، مرحله ۲ از ۲: {faInt(journey.days_since_first_purchase ?? 0)} روز از اولین خرید گذشته؛ فاصله معمول خرید دوم {faInt(journey.typical_gap.days)} روز. پس از این پیام، یادآوری دیگری نمی‌رود.</li>
        )}
        {journey?.cadence_days && <li>پیام خدمت ویژه حداکثر هر {faInt(journey.cadence_days)} روز یک بار</li>}
        {r.ladder && <li>پله {faInt(r.ladder.step + 1)} از نردبان پیگیری ({LADDER[r.ladder.step]})؛ {faInt(r.ladder.previous_failures)} اقدام ناموفق قبلی</li>}
        {'days_no_sale' in r && <li>{faInt(r.days_no_sale as number)} روز بدون فروش · موجودی {faInt(r.on_hand as number)} · ارزش {faTomanCompact(r.stock_value as number)}</li>}
        {nba && (
          <li>بهترین اقدام از میان گزینه‌ها (بیشترین سود اضافه):{' '}
            {nba.candidates.map((c) => `${INCENTIVE_LABEL[c.action] ?? c.action}: ${c.allowed ? (c.expected_net_profit == null ? '—' : faTomanCompact(c.expected_net_profit)) : 'مجاز نیست'}`).join(' · ')}
          </li>
        )}
        {plan && (
          <li>تخفیف پله‌ای: {plan.stages.length === 0 ? 'هیچ پله سودآوری نیست' : plan.stages.map((st) => `${faInt(st.depth_pct)}٪ برای ${faInt(st.days)} روز`).join('، سپس ')}
            {plan.stages.length > 0 && ` · سود اضافه مورد انتظار ${faTomanCompact(plan.expected_delta_net_profit)}`}</li>
        )}
        {typeof r.formula === 'string' && <li dir="ltr" style={{ textAlign: 'end' }}>{String(r.formula)}</li>}
        <li>اطمینان: {faPct(s.confidence)} · دلیل: {REASON_CODE_FA[s.reasonCode] ?? s.reasonCode}</li>
      </ul>
    </details>
  );
}
