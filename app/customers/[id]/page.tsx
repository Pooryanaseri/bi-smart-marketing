import {Appointments} from '../../support/appointments';
import Link from 'next/link';
import { customerVipOffers } from '@/modules/products';
import { notFound, redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDateTime, faDec, faInt, faPct, faRiskScore, faToman, faTomanCompact } from '@/lib/format';
import { CHANNEL_LABEL, explainSegment, getCustomerRfmDetail, SEGMENT_META, type ConsentChannel, type Segment } from '@/modules/customer-intelligence';
import { cashOnlyAction, customerTaxAction, creditWalletAction, customerChannelAction, decideReferralAction, inviteReferralAction, redeemPointsAction, returnReasonAction, reverseWalletAction, setChannelConsentAction, clearSmsUndeliverableAction } from '../../actions';
import { FRAUD_FA, getReferralView, INELIGIBLE_FA, REFERRAL_STATUS } from '@/modules/referral';
import { BENEFIT_LABEL, getLoyaltyAccount } from '@/modules/loyalty';
import { getWallet, WALLET_SOURCE_LABEL, WALLET_TX_LABEL } from '@/modules/wallet';
import { FEATURE_FA, getPredictions, MODEL_FA, MODEL_KEYS, raises } from '@/modules/ml';
import { randomUUID } from 'node:crypto';
import { getCustomerSuggestions, RISK_META, STATUS_LABEL, TYPE_LABEL } from '@/modules/suggestions';
import { CHANNEL_FA, CHANNELS, type Channel } from '@/modules/acquisition';
import { REASON_FA, REASONS } from '@/modules/returns';
import { baleEnabled, baleInviteLink } from '@/lib/bale.mjs';
import { Details, Finding, Findings } from '../../finding';

export const dynamic = 'force-dynamic';

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const STATUS: Record<string, { label: string; tone: string; counted: boolean }> = {
  completed: { label: 'تکمیل‌شده', tone: 'success', counted: true },
  returned: { label: 'مرجوعی', tone: 'warning', counted: false },
  cancelled: { label: 'لغوشده', tone: 'danger', counted: false },
  fraudulent: { label: 'تقلبی', tone: 'danger', counted: false },
  invalid: { label: 'نامعتبر', tone: 'danger', counted: false },
};

/** One customer's purchase history (PDF phase 1); RLS keeps it inside the caller's seller. */
const UNDELIVERABLE_FA: Record<string, string> = {
  blocked: 'پیامک تبلیغاتی برای این شماره بسته است', invalid_number: 'شماره نامعتبر', repeated_failure: 'سه پیام پشت‌سرهم تحویل نشد',
};
const BAND_LABEL: Record<string, string> = { high: 'حساسیت بالا', medium: 'حساسیت متوسط', low: 'حساسیت پایین' };
const INCENTIVE_FA: Record<string, string> = {
  discount: 'تخفیف', wallet_credit: 'اعتبار خرید', real_deadline: 'مهلت واقعی', bundle: 'بسته', free_shipping: 'ارسال رایگان',
  service_perk: 'مزیت خدماتی', exclusivity: 'دسترسی انحصاری', vip_service: 'خدمات ویژه', new_product_notice: 'اطلاع محصول جدید', gift_wrap: 'بسته‌بندی هدیه',
};

function consentSummary(c: { consent_sms: boolean; consent_email: boolean; archived: boolean }): string {
  if (c.archived) return 'خارج از بازاریابی';
  const on = (['sms', 'email'] as ConsentChannel[]).filter((ch) => (ch === 'sms' ? c.consent_sms : c.consent_email));  // an old email consent still shows
  return on.length ? `رضایت پیام: ${on.map((ch) => CHANNEL_LABEL[ch]).join(' و ')}` : 'بدون رضایت پیام';
}

export default async function CustomerPage({ params }: { params: Promise<{ id: string }> }) {
  const claims = await getSessionClaims('/customers');
  if (!claims) redirect('/');
  const { id } = await params;
  if (!UUID_RE.test(id)) notFound();
  if (claims.seller_role==='staff') {
    const summary=await withTenant(claims,async db=>(await db.query(
      `SELECT code,concat_ws(' ',first_name,last_name) AS name,city FROM public.customers
        WHERE id=$1 AND seller_id=app.current_seller_id() AND erased_at IS NULL`,[id])).rows[0]);
    if(!summary) notFound();
    return <main className="shell"><h1>{summary.name||summary.code}</h1>
      <p>{summary.code} · {summary.city}</p><a className="btn" href="/sell">ثبت فروش</a>{' '}
      <a className="btn" href="/inquiries">پیگیری درخواست‌ها</a></main>;
  }
  const asOf = analyticsAsOf();

  const data = await withTenant(claims, async (db) => {
    const c = (await db.query(
      `SELECT id, code, nullif(btrim(concat_ws(' ', first_name, last_name)), '') AS name, city, region,
              consent_sms, consent_email, archived_for_marketing AS archived,
              erased_at IS NOT NULL AS erased, created_at, acquisition_channel, acquisition_source, acquisition_campaign,
              referred_by_customer_id IS NOT NULL AS referred, sms_undeliverable_at, sms_undeliverable_reason, bale_link_code, consent_bale, bale_linked_at, cash_only, tax_id, page_code
         FROM public.customers WHERE id = $1`, [id])).rows[0];
    if (!c) return null;
    const rfm = await getCustomerRfmDetail(db, asOf, id);
    const feedback = (await db.query(`SELECT score, comment, answered_at FROM public.feedback_requests
      WHERE customer_id = $1 AND answered_at IS NOT NULL ORDER BY answered_at DESC LIMIT 5`, [id])).rows;
    const price = (await db.query('SELECT score, band, components, recommended_incentives, evidence FROM public.price_sensitivity_one($1::date, $2)', [asOf, id])).rows[0] ?? null;
    const invoices = (await db.query(
      `SELECT i.id, i.order_number, i.status, i.purchased_at, i.total_amount, i.net_profit - i.wallet_amount AS net_profit, i.wallet_amount, i.discount_amount,
              rr.reason AS return_reason, rr.note AS return_note,
              coalesce(json_agg(json_build_object('sku', p.sku, 'name', p.name, 'quantity', it.quantity, 'unit_price', it.unit_price)
                       ORDER BY p.sku) FILTER (WHERE it.id IS NOT NULL), '[]') AS items
         FROM public.invoices i
         LEFT JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
         LEFT JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
         LEFT JOIN public.return_reasons rr ON rr.seller_id = i.seller_id AND rr.invoice_id = i.id
        WHERE i.customer_id = $1
        GROUP BY i.id, rr.reason, rr.note ORDER BY i.purchased_at DESC LIMIT 100`, [id])).rows;
    const recs = (await db.query('SELECT * FROM public.personal_recommendations($1, $2::date, 5)', [id, asOf])).rows;
    const recEval = (await db.query('SELECT metrics, validated FROM public.recommendation_evaluations ORDER BY as_of DESC LIMIT 1')).rows[0] ?? null;
    return { c, rfm, feedback, price, invoices, recs, recEval, vipOffers: await customerVipOffers(db, id), suggestions: await getCustomerSuggestions(db, id), wallet: await getWallet(db, id), loyalty: await getLoyaltyAccount(db, id), referral: await getReferralView(db, id, asOf), predictions: await getPredictions(db, id) };
  });
  if (!data) notFound();
  const { c, rfm, feedback, price, invoices, suggestions, wallet, loyalty, referral, recs, recEval, vipOffers } = data;
  const predictions = MODEL_KEYS.flatMap((k) => (data.predictions[k] ? [data.predictions[k]] : []));
  const seg = rfm?.segment as Segment | undefined;
  const owner = claims.seller_role === 'owner';
  // cost to serve (migration 0078): lifetime, with which costs the owner has entered
  const c0 = rfm?.evidence?.values?.cost_to_serve;
  const n = (x: unknown) => (x == null ? null : Number(x));
  const cts = c0 ? {
    lifetime_revenue: Number(c0.lifetime_revenue), lifetime_net_profit: Number(c0.lifetime_net_profit), contribution: Number(c0.contribution),
    shipping_charged: n(c0.shipping_charged), shipping_paid: n(c0.shipping_paid), payment_fees: Number(c0.payment_fees),
    orders_without_payment_method: Number(c0.orders_without_payment_method ?? 0), return_costs: Number(c0.return_costs),
    messages: Number(c0.messages), marketing_cost: Number(c0.marketing_cost),
    entered: c0.entered as { shipping: boolean; payment_fee: boolean; cod_fee: boolean; return_cost: boolean },
  } : null;
  const canGrant = claims.seller_role === 'owner';

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>{c.erased ? 'مشتری ناشناس‌شده' : (c.name ?? c.code)}</h1>
          <div className="muted"><bdi dir="ltr">{c.code}</bdi>{c.city ? ` · ${c.city}` : ''} · مشتری از {faDate(c.created_at)} · {consentSummary(c)}</div>
        </div>
        <Link href="/customers" className="btn">همه مشتریان</Link>
      </header>
      {!c.erased&&<Appointments claims={claims} customer={id}/>}

      {vipOffers.map((o) => (
        <p key={o.campaign_id} className="notice" role="status">
          تخفیف مشتریان ویژه (تأییدشده مالک): {faInt(o.pct)}٪ روی {o.products ? o.products.join('، ') : 'همه کالاها'} تا {faDate(o.ends_at)}.
          در «ثبت فروش» خودکار کم می‌شود؛ در فاکتور کامل، مبلغ تخفیف را خودتان وارد کنید.
        </p>
      ))}

      {!c.erased && rfm && seg && (
        <Findings id="find-h" title="این مشتری" empty="">
          {[
            <Finding key="seg" tone={seg === 'At Risk' || seg === 'Churned' ? 'warn' : seg === 'VIP' ? 'good' : undefined} title={SEGMENT_META[seg].label}
              data={`${faInt(rfm.lifetime_orders)} خرید · آخرین خرید ${faInt(rfm.recency_days)} روز پیش${rfm.ipi_days != null && rfm.lifetime_orders >= 3 ? ` · معمولاً هر ${faInt(Math.round(Number(rfm.ipi_days)))} روز` : ''}`}
              analysis={rfm.lifetime_orders >= 3 && rfm.expected_next_purchase
                ? `بر اساس فاصله خریدهایش، خرید بعدی حدود ${faDate(rfm.expected_next_purchase)} انتظار می‌رود.`
                : 'هنوز خرید کافی برای پیش‌بینی زمان خرید بعدی ندارد.'}
              action={SEGMENT_META[seg].action} value={`سود حاصل از فروش به این مشتری: ${faTomanCompact(rfm.net_profit)}`} />,
            cts && cts.contribution < 0 && rfm.lifetime_orders >= 2 && (
              <Finding key="cts" tone="bad" title="با هزینه‌ها زیان‌ده است"
                data={`سود فاکتورها ${faTomanCompact(cts.lifetime_net_profit)} · مرجوعی ${faTomanCompact(cts.return_costs)} · ارسال و کارمزد و پیام`}
                analysis={`پس از همه هزینه‌های خدمت‌رسانی، نتیجه ${faTomanCompact(cts.contribution)} است.`}
                action="خودکار از کمپین‌های تخفیف، هدیه و اعتبار کنار گذاشته می‌شود" />
            ),
            c.cash_only && (
              <Finding key="cash" tone="warn" title="فقط نقدی" data="با تصمیم شما" analysis="نسیه به این مشتری به‌صرفه نبوده است."
                action="کارمند نمی‌تواند به او نسیه بفروشد؛ خودتان می‌توانید" />
            ),
          ]}
        </Findings>
      )}

      {!c.erased && (
        <Details id="consent-h" title="رضایت دریافت پیام">
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>کانال</th><th>وضعیت</th><th>اقدام</th></tr></thead>
            {/* messages go by SMS only (no email sender exists); an email consent given earlier is listed only so it can be withdrawn */}
            <tbody>{(['sms', 'email'] as ConsentChannel[]).filter((ch) => ch === 'sms' || c.consent_email).map((ch) => {
              const on = ch === 'sms' ? c.consent_sms : c.consent_email;
              return (
                <tr key={ch}>
                  <td>{CHANNEL_LABEL[ch]}</td>
                  <td><span className={`badge ${on && !c.archived ? 'success' : 'neutral'}`}>{on && !c.archived ? 'دارد' : 'ندارد'}</span></td>
                  <td className="wrap">
                    {on ? (
                      <form action={setChannelConsentAction}>
                        <input type="hidden" name="customerId" value={c.id} />
                        <input type="hidden" name="channel" value={ch} />
                        <input type="hidden" name="granted" value="false" />
                        <button className="btn" type="submit">لغو رضایت {CHANNEL_LABEL[ch]}</button>
                      </form>
                    ) : c.archived ? (
                      <span className="muted">مشتری از بازاریابی خارج شده؛ رضایت دوباره ثبت نمی‌شود.</span>
                    ) : canGrant ? (
                      <form action={setChannelConsentAction} className="inline-form">
                        <input type="hidden" name="customerId" value={c.id} />
                        <input type="hidden" name="channel" value={ch} />
                        <input type="hidden" name="granted" value="true" />
                        <input className="input" name="evidence" required minLength={5} placeholder="مرجع مدرک (مثلاً فرم امضاشده ۱۴۰۵/۰۷/۱۰)" aria-label={`مرجع مدرک رضایت ${CHANNEL_LABEL[ch]}`} />
                        <button className="btn" type="submit">ثبت رضایت با مدرک</button>
                      </form>
                    ) : (
                      <span className="muted">فقط مالک با مدرک می‌تواند رضایت را ثبت کند.</span>
                    )}
                  </td>
                </tr>
              );
            })}</tbody>
          </table></div></div>
          {c.sms_undeliverable_at && (
            <div className="notice" style={{ marginBlockStart: 8 }}>
              پیامک به این شماره نمی‌رسد ({UNDELIVERABLE_FA[c.sms_undeliverable_reason] ?? c.sms_undeliverable_reason}، از {faDate(c.sms_undeliverable_at)})؛
              تا وقتی شماره عوض نشده، در کمپین‌ها و پیشنهادهای پیامکی نیست.
              {canGrant && (
                <form action={clearSmsUndeliverableAction} style={{ display: 'inline' }}>
                  <input type="hidden" name="customerId" value={c.id} />
                  {' '}<button className="btn" type="submit">مشتری می‌گوید پیامک می‌رسد؛ دوباره امتحان کن</button>
                </form>
              )}
            </div>
          )}
          <p className="muted" style={{ marginBlockStart: 8 }}>
            صفحه شخصی مشتری (کیف پول، امتیاز، خریدها؛ فقط برای خود او بفرستید):{' '}
            <bdi dir="ltr"><code>{`${(process.env.APP_BASE_URL ?? '').replace(/\/$/, '')}/m/${c.page_code}`}</code></bdi>
          </p>
          {baleEnabled() && (
            <p className="muted" style={{ marginBlockStart: 8 }}>
              بله: {c.consent_bale ? `وصل است (از ${faDate(c.bale_linked_at)})` : 'وصل نیست'}
              {!c.consent_bale && baleInviteLink(c.bale_link_code) && <> · پیوند دعوت برای مشتری: <bdi dir="ltr"><code>{baleInviteLink(c.bale_link_code)}</code></bdi></>}
            </p>
          )}
          <div className="muted" style={{ marginBlockStart: 8 }}>
            فروش نسیه: {c.cash_only ? <><span className="badge warning">فقط نقدی</span> کارمند نمی‌تواند به او نسیه بفروشد؛ مالک می‌تواند.</> : 'آزاد'}
            {owner && (
              <form action={cashOnlyAction} style={{ display: 'inline' }}>
                <input type="hidden" name="customerId" value={c.id} />
                <input type="hidden" name="op" value={c.cash_only ? 'off' : 'on'} />
                {' '}<button className="btn" type="submit">{c.cash_only ? 'برداشتن محدودیت' : 'فقط نقدی شود'}</button>
              </form>
            )}
          </div>
          {owner && (
            <form action={customerTaxAction} className="inline-form muted" style={{ marginBlockStart: 8 }}>
              <input type="hidden" name="customerId" value={c.id} />
              <label>کد ملی یا اقتصادی (برای فاکتور مالیاتی نوع اول، اختیاری)
                {' '}<input name="tax_id" defaultValue={c.tax_id ?? ''} inputMode="numeric" maxLength={14} dir="ltr" style={{ inlineSize: 150, flex: 'none' }} />
              </label>
              <button className="btn" type="submit">ثبت</button>
            </form>
          )}
          <p className="muted" style={{ marginBlockStart: 8 }}>هر کمپین فقط به مشتریانی می‌رود که برای همان کانال رضایت دارند. لینک لغو در پیامک فقط رضایت پیامک را برمی‌دارد.</p>
        </Details>
      )}

      {feedback.length > 0 && (
        <Details id="fb-h" title="نظر پس از خرید">
          <ul className="today-list">{feedback.map((f: { score: number; comment: string | null; answered_at: string }) => (
            <li key={String(f.answered_at)}>{faInt(f.score)} از ۵ · {faDate(f.answered_at)}{f.comment && <div className="muted">«{f.comment}»</div>}</li>
          ))}</ul>
        </Details>
      )}

      <Details id="loyalty-h" title="باشگاه مشتریان" extra={<>{loyalty && <span className="muted">رده {loyalty.tier_name ?? '—'}{loyalty.tier_expires_at ? ` تا ${faDate(loyalty.tier_expires_at)}` : ''}</span>}</>}>
        {!loyalty ? (
          <p className="notice">هنوز امتیازی محاسبه نشده است (محاسبه شبانه وفاداری فقط خریدهای معتبرِ گذشته از بازه مرجوعی را امتیاز می‌دهد).</p>
        ) : (
          <div className="card"><div className="card-body">
            <p className="muted" style={{ marginBlockStart: 0 }}>
              مشتری فقط یک پاداش دارد: اعتبار خرید (تومان). امتیاز باشگاه برای رده است و هر شب، وقتی به حداقل تبدیل
              ({faInt(loyalty.program?.min_redeem_points ?? 0)} امتیاز) رسید، خودکار به اعتبار خرید تبدیل می‌شود.
            </p>
            <div className="sales-stats">
              <div className="kpi"><div className="kpi-label">امتیاز در راه اعتبار</div><div className="kpi-value">{faInt(loyalty.points_balance)}</div>
                {loyalty.program && <div className="kpi-note">ارزش {faToman(loyalty.points_balance * loyalty.program.point_value_toman)}</div>}</div>
              <div className="kpi"><div className="kpi-label">امتیاز کل از ابتدا</div><div className="kpi-value">{faInt(loyalty.lifetime_points)}</div></div>
              <div className="kpi"><div className="kpi-label">امتیاز دوره رده</div><div className="kpi-value">{faInt(loyalty.qualifying_points)}</div>
                {loyalty.next_tier && <div className="kpi-note">تا رده {loyalty.next_tier.name}: {faInt(Math.max(0, loyalty.next_tier.min_points - loyalty.qualifying_points))} امتیاز</div>}</div>
            </div>
            <p className="muted" style={{ marginBlock: '8px 0' }}>
              مزایای رده: {[...Object.keys(BENEFIT_LABEL).filter((k) => loyalty.benefits[k] === true).map((k) => BENEFIT_LABEL[k]),
                ...(Number(loyalty.benefits.points_multiplier ?? 1) > 1 ? [`${faDec(loyalty.benefits.points_multiplier as number)} برابر امتیاز`] : [])].join('، ') || 'امتیاز پایه'}
            </p>
            {loyalty.program && loyalty.points_balance >= loyalty.program.min_redeem_points && !c.erased && (
              <form action={redeemPointsAction} className="inline-form" style={{ marginBlockStart: 12 }}>
                <input type="hidden" name="customerId" value={c.id} />
                <input type="hidden" name="key" value={randomUUID()} />
                <input className="input" name="points" required inputMode="numeric" placeholder={`امتیاز (دست‌کم ${faInt(loyalty.program.min_redeem_points)})`} aria-label="امتیاز برای تبدیل" style={{ flexBasis: 160 }} />
                <button className="btn" type="submit">تبدیل همین حالا به اعتبار خرید</button>
              </form>
            )}
          </div></div>
        )}
      </Details>

      {referral && !c.erased && (
        <Details id="ref-h" title="معرفی دوستان" extra={<><span className="muted">{referral.code ? <>کد معرفی: <bdi dir="ltr">{referral.code}</bdi></> : 'کد معرفی ندارد'}
              {referral.referredBy ? ` · معرفی‌شده توسط ${referral.referredBy.referrer_code}` : ''}</span></>}>
          <div className="card"><div className="card-body">
            {referral.ineligible.length > 0 ? (
              <p className="muted" style={{ marginBlock: 0 }}>از این مشتری درخواست معرفی نمی‌شود: {referral.ineligible.map((x) => INELIGIBLE_FA[x] ?? x).join('، ')}.</p>
            ) : referral.invite ? (
              <p className="muted" style={{ marginBlock: 0 }}>دعوت معرفی در {faDate(referral.invite.created_at)} تأیید شد ({STATUS_LABEL[referral.invite.status as keyof typeof STATUS_LABEL] ?? referral.invite.status}); از مسیر کمپین و با رعایت رضایت و ساعت سکوت ارسال می‌شود.</p>
            ) : canGrant ? (
              <form action={inviteReferralAction} className="inline-form">
                <input type="hidden" name="customerId" value={c.id} />
                <span>مشتری واجد شرایط است (دست‌کم دو خرید، راضی، بدون شکایت باز، با رضایت پیامک).</span>
                <button className="btn" type="submit">تأیید و ارسال دعوت معرفی</button>
              </form>
            ) : <p className="muted" style={{ marginBlock: 0 }}>واجد شرایط است؛ دعوت را مالک تأیید می‌کند.</p>}
            {referral.referrals.length > 0 && (
              <div className="table-wrap" style={{ marginBlockStart: 12 }}><table className="table-stack">
                <thead><tr><th>معرفی‌شده</th><th>وضعیت</th><th>امتیاز تقلب</th><th>اقدام</th></tr></thead>
                <tbody>{referral.referrals.map((r) => (
                  <tr key={r.id}>
                    <td><bdi dir="ltr">{r.referee_code}</bdi><div className="muted" style={{ fontSize: 12 }}>{faDate(r.created_at)}</div></td>
                    <td><span className={`badge ${REFERRAL_STATUS[r.status]?.tone ?? 'neutral'}`}>{REFERRAL_STATUS[r.status]?.label ?? r.status}</span></td>
                    <td>{faInt(r.fraud_score)}{(r.fraud_reasons as string[]).length > 0 && <div className="muted" style={{ fontSize: 12 }}>{(r.fraud_reasons as string[]).map((x) => FRAUD_FA[x] ?? x).join('، ')}</div>}</td>
                    <td>{r.status === 'review' && canGrant ? (
                      <form action={decideReferralAction} className="inline-form">
                        <input type="hidden" name="referralId" value={r.id} /><input type="hidden" name="customerId" value={c.id} />
                        <input className="input" name="note" placeholder="یادداشت (برای رد لازم)" aria-label="یادداشت بازبینی" style={{ flexBasis: 120 }} />
                        <button className="btn" name="decision" value="approve" type="submit">تأیید</button>
                        <button className="btn btn-danger" name="decision" value="reject" type="submit">رد</button>
                      </form>
                    ) : '—'}</td>
                  </tr>
                ))}</tbody>
              </table></div>
            )}
          </div></div>
        </Details>
      )}

      <Details id="acq-h" title="منبع جذب" extra={<><span className="muted">{c.acquisition_channel ? CHANNEL_FA[c.acquisition_channel as Channel] : c.referred ? `${CHANNEL_FA.referral} (از برنامه معرفی)` : CHANNEL_FA.unknown}
            {c.acquisition_source ? ` · منبع: ${c.acquisition_source}` : ''}{c.acquisition_campaign ? ` · کمپین: ${c.acquisition_campaign}` : ''}</span></>}>
        {owner && !c.erased && (
          <form action={customerChannelAction} className="inline-form">
            <input type="hidden" name="customerId" value={id} />
            <label htmlFor="acq-channel">اصلاح کانال</label>
            <select id="acq-channel" name="channel" defaultValue={c.acquisition_channel ?? ''}>
              <option value="">نامعلوم</option>
              {CHANNELS.map((ch) => <option key={ch} value={ch}>{CHANNEL_FA[ch]}</option>)}
            </select>
            <button type="submit" className="btn">ذخیره</button>
            <Link href="/acquisition" className="muted">هزینه جذب کانال‌ها</Link>
          </form>
        )}
      </Details>

      <Details id="wallet-h" title="اعتبار خرید" extra={<><span className="muted">موجودی: <strong>{faToman(wallet.balance)}</strong></span></>}>
        <div className="card">
          {wallet.transactions.length === 0 ? <div className="empty">تراکنشی ثبت نشده است.</div> : (
            <div className="table-wrap"><table className="table-stack">
              <thead><tr><th>زمان</th><th>نوع</th><th className="num">مبلغ</th><th className="num">موجودی پس از آن</th><th>انقضا / باقی‌مانده</th><th>دلیل</th>{canGrant && <th>اقدام</th>}</tr></thead>
              <tbody>{wallet.transactions.map((t) => (
                <tr key={t.id}>
                  <td>{faDateTime(t.createdAt)}</td>
                  <td>{WALLET_TX_LABEL[t.type]}<div className="muted" style={{ fontSize: 12 }}>{WALLET_SOURCE_LABEL[t.source] ?? t.source}</div></td>
                  <td className="num">{faToman(t.amount)}<div className="muted" style={{ fontSize: 12 }}>{t.direction > 0 ? 'افزایش موجودی' : 'کاهش موجودی'}</div></td>
                  <td className="num">{faToman(t.balanceAfter)}</td>
                  <td>{t.type === 'credit' ? <>{t.expiresAt ? faDate(t.expiresAt) : 'بدون انقضا'}<div className="muted" style={{ fontSize: 12 }}>باقی‌مانده {faToman(t.remaining ?? 0)}</div></> : '—'}</td>
                  <td className="wrap">{t.reason}</td>
                  {canGrant && <td>{(t.type === 'debit' || (t.type === 'credit' && (t.remaining ?? 0) > 0)) && !t.reversed ? (
                    <form action={reverseWalletAction} className="inline-form">
                      <input type="hidden" name="customerId" value={c.id} />
                      <input type="hidden" name="txId" value={t.id} />
                      <input type="hidden" name="key" value={randomUUID()} />
                      <input className="input" name="reason" required minLength={3} placeholder="دلیل" aria-label="دلیل برگشت" style={{ flexBasis: 100 }} />
                      <button className="btn" type="submit">{t.type === 'debit' ? 'بازپرداخت' : 'برگشت'}</button>
                    </form>
                  ) : t.reversed ? <span className="muted">برگشت خورده</span> : null}</td>}
                </tr>
              ))}</tbody>
            </table></div>
          )}
          {canGrant && !c.erased && (
            <form action={creditWalletAction} className="inline-form" style={{ padding: 12, borderBlockStart: '1px solid var(--border)' }}>
              <input type="hidden" name="customerId" value={c.id} />
              <input type="hidden" name="key" value={randomUUID()} />
              <input className="input" name="amount" required inputMode="numeric" placeholder="مبلغ (تومان)" aria-label="مبلغ شارژ به تومان" style={{ flexBasis: 140 }} />
              <input className="input" name="reason" required minLength={3} placeholder="دلیل (مثلاً جبران تأخیر ارسال)" aria-label="دلیل شارژ" />
              <select className="input" name="expiresInDays" aria-label="مهلت استفاده" defaultValue="30" style={{ flex: '0 0 auto' }}>
                <option value="30">مهلت ۳۰ روز</option><option value="60">مهلت ۶۰ روز</option><option value="90">مهلت ۹۰ روز</option><option value="0">بدون انقضا</option>
              </select>
              <button className="btn btn-primary" type="submit">افزودن اعتبار خرید</button>
            </form>
          )}
        </div>
        <p className="muted" style={{ marginBlockStart: 8 }}>برداشت هنگام خرید، از اعتباری که زودتر منقضی می‌شود؛ مانده منقضی‌شده هر شب از موجودی خارج می‌شود. هر تراکنش در ثبت ممیزی است.</p>
      </Details>

      {rfm && seg ? (
        <section className="section">
          <p className="muted">تاریخ مبنای تحلیل مشتری {faDate(asOf)}</p>
          <div className="sales-stats">
            <div className="kpi"><div className="kpi-label">گروه</div><div className="kpi-value" style={{ fontSize: 20 }}>{SEGMENT_META[seg].label}</div><div className="kpi-note" title="امتیاز از ۵">تازگی {faInt(rfm.r_score)} · دفعات {faInt(rfm.f_score)} · مبلغ {faInt(rfm.m_score)}</div></div>
            <div className="kpi"><div className="kpi-label">آخرین خرید</div><div className="kpi-value">{faInt(rfm.recency_days)} روز</div></div>
            <div className="kpi"><div className="kpi-label">خرید در بازه / کل</div><div className="kpi-value">{faInt(rfm.frequency)} / {faInt(rfm.lifetime_orders)}</div></div>
            <div className="kpi"><div className="kpi-label">سود حاصل از فروش (بازه)</div><div className="kpi-value">{faTomanCompact(rfm.net_profit)}</div></div>
            <div className="kpi"><div className="kpi-label">امتیاز خطر از دست دادن مشتری</div><div className="kpi-value">{faRiskScore(rfm.churn_probability)}</div><div className="kpi-note">از آخرین خرید {faInt(rfm.recency_days)} روز گذشته است.{rfm.ipi_days != null && <> فاصلهٔ مرجع خرید {faDec(rfm.ipi_days)} روز است.</>}</div></div>
            <div className="kpi"><div className="kpi-label">خرید بعدی مورد انتظار</div><div className="kpi-value" style={{ fontSize: 18 }}>{faDate(rfm.expected_next_purchase)}</div></div>
          </div>
          <p className="muted" style={{ marginBlockStart: 8 }}>
            {explainSegment({ segment: seg, rScore: rfm.r_score, fScore: rfm.f_score, mScore: rfm.m_score, recencyDays: rfm.recency_days, frequency: rfm.frequency }, faInt)}
            {' '}اقدام پیشنهادی: {SEGMENT_META[seg].action}
          </p>
          {cts && (
            <details className="evidence" style={{ marginBlockStart: 8 }}>
              <summary>
                سود واقعی پس از هزینه‌ها (کل دوره): <strong>{faTomanCompact(cts.contribution)}</strong>
                {cts.contribution < 0 && rfm.lifetime_orders >= 2 ? ' · زیان‌ده: در کمپین‌های تخفیف، هدیه و اعتبار شرکت داده نمی‌شود' : ''}
                {' '}· ارزش عمر مشتری: {faTomanCompact(rfm.clv)}
              </summary>
              <ul>
                <li>سود حاصل از فروش فاکتورها: {faTomanCompact(cts.lifetime_net_profit)} (از فروش {faTomanCompact(cts.lifetime_revenue)})</li>
                <li>ارسال: {cts.shipping_paid == null ? 'هزینه ارسال وارد نشده' : `دریافتی ${faTomanCompact(cts.shipping_charged)} − پرداختی ${faTomanCompact(cts.shipping_paid)}`}</li>
                <li>کارمزد پرداخت: {faTomanCompact(cts.payment_fees)}{!cts.entered.payment_fee && !cts.entered.cod_fee ? ' (کارمزدها وارد نشده)' : ''}
                  {cts.orders_without_payment_method > 0 ? ` · ${faInt(cts.orders_without_payment_method)} فاکتور بدون روش پرداخت (بی‌کارمزد حساب شد)` : ''}</li>
                <li>مرجوعی‌ها: {cts.entered.return_cost ? faTomanCompact(cts.return_costs) : 'هزینه مرجوعی وارد نشده'}</li>
                <li>پیام‌های بازاریابی: {faInt(cts.messages)} پیام، {faTomanCompact(cts.marketing_cost)}</li>
                <li>حاشیه سود: ناخالص {faPct(rfm.evidence?.values?.avg_margin)} · پس از هزینه‌ها {faPct(rfm.evidence?.values?.contribution_margin)}{owner ? <> · <Link href="/settings#cost-h">تنظیم هزینه‌ها</Link></> : null}</li>
              </ul>
            </details>
          )}
        </section>
      ) : (
        <p className="notice">این مشتری هنوز خرید معتبری ندارد، پس گروه ندارد.</p>
      )}

      {predictions.length > 0 && (
        <Details id="ch-h" title="پیش‌بینی‌ها" extra={<><span className="muted">محاسبه {faDate(predictions[0].as_of)} · {predictions.every((p) => p.source === 'rule_fallback') ? 'مدل‌ها تا داده کافی غیرفعال‌اند؛ این‌ها از قاعده‌اند' : 'از مدل فعال یا قاعده'} · <Link href="/models">جزئیات مدل‌ها</Link></span></>}>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>پیش‌بینی</th><th className="num">مقدار</th><th>منبع</th><th>مهم‌ترین عوامل</th></tr></thead>
            <tbody>{predictions.map((p) => (
              <tr key={p.model_key}>
                <td>{p.model_key === 'churn_logreg' ? 'امتیاز خطر از دست دادن مشتری' : MODEL_FA[p.model_key].title}</td>
                <td className="num">{p.model_key === 'churn_logreg' ? faRiskScore(p.probability) : p.probability != null ? faPct(p.probability) : faTomanCompact(Number(p.predicted_value))}</td>
                <td>{p.source === 'model' ? <>مدل <bdi dir="ltr">{p.model_version}</bdi></> : 'قاعده (مدل فعال نیست)'}</td>
                <td className="wrap">{p.source === 'model'
                  ? (p.explanation.top_contributions ?? []).map((t) => `${FEATURE_FA[t.feature] ?? t.feature} ${raises(t) ? '↑' : '↓'}`).join('، ')
                  : MODEL_FA[p.model_key].rule}</td>
              </tr>
            ))}</tbody>
          </table></div></div>
          <p className="muted">↑ یعنی آن عامل مقدار پیش‌بینی را بالا برده و ↓ پایین. امتیاز خطر از دست دادن مشتری قاعده‌محور: {rfm?.churn_probability == null ? '—' : faRiskScore(rfm.churn_probability)}. ارزش ۱۸۰ روزه سود خالص مورد انتظار است، نه فروش.</p>
        </Details>
      )}

      {price && (
        <Details id="ps-h" title="حساسیت قیمت" extra={<><span className="muted">{price.band === 'unknown' ? 'سابقه کافی نیست' : `${faDec(price.score)} از ۱۰۰ · ${BAND_LABEL[price.band as string]}`}</span></>}>
          {price.band === 'unknown' ? (
            <p className="notice">برای امتیاز دست‌کم {faInt(price.evidence.min_orders)} خرید معتبر لازم است؛ این مشتری {faInt(price.evidence.orders)} خرید دارد.</p>
          ) : (
            <div className="card"><div className="card-body">
              <ul className="plain-list">
                <li>خرید تخفیف‌دار: {faPct(price.components.discount_ratio)} ({faInt(price.evidence.discounted_orders)} از {faInt(price.evidence.orders)} سفارش) · خرید تمام‌قیمت: {faInt(price.evidence.orders - price.evidence.discounted_orders)} سفارش</li>
                <li>میانگین تخفیف در خریدهای تخفیف‌دار: {faDec(price.components.discount_depth_pct)}٪ (سقف تخفیف فروشگاه {faDec(price.evidence.max_discount_pct)}٪)</li>
                <li>واکنش به اعتبار خرید: {price.components.wallet_reaction === null ? 'اعتباری دریافت نکرده' : `${faPct(price.components.wallet_reaction)} از اعتبار دریافتی خرج شده`}</li>
                <li className="muted">واکنش به ارسال رایگان و بسته: هنوز ثبت نمی‌شود.</li>
              </ul>
              <p style={{ marginBlockEnd: 0 }}>مشوق مناسب: {(price.recommended_incentives as string[]).map((x) => INCENTIVE_FA[x] ?? x).join('، ')}.
                {' '}تخفیف یا شارژ فقط وقتی سود اضافه مثبت باشد.</p>
            </div></div>
          )}
        </Details>
      )}

      {suggestions.length > 0 && (
        <section className="section" aria-labelledby="cs-h">
          <div className="section-head"><h2 id="cs-h">پیشنهادهای هوشمند این مشتری</h2></div>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>نوع</th><th>توضیح</th><th className="num">سود خالص مورد انتظار</th><th>ریسک</th><th>وضعیت</th></tr></thead>
            <tbody>{suggestions.map((g) => (
              <tr key={g.id}>
                <td>{TYPE_LABEL[g.type] ?? g.type}</td>
                <td className="wrap">{g.description}</td>
                <td className="num">{faTomanCompact(g.expectedNetProfit)}</td>
                <td><span className={`badge ${RISK_META[g.risk].tone}`}>{RISK_META[g.risk].label}</span></td>
                <td>{STATUS_LABEL[g.status]}</td>
              </tr>
            ))}</tbody>
          </table></div></div>
        </section>
      )}

      {!c.erased && recs.length > 0 && (
        <Details id="pr-h" title="کالاهای پیشنهادی برای این مشتری" extra={<><span className="muted">{recEval?.validated ? 'روش در آزمون اخیر از «پرفروش‌ترین‌ها» بهتر بوده است' : 'هنوز اعتبارسنجی نشده: فقط به‌عنوان ایده'}</span></>}>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th>کالا</th><th>چرا</th><th className="num">موجودی</th></tr></thead>
            <tbody>{recs.map((r) => (
              <tr key={r.product_id}><td>{r.product_name} <bdi dir="ltr" className="muted">{r.sku}</bdi></td>
                <td className="wrap">چون «{r.because_product}» را خریده است؛ {faInt(r.co_customers)} مشتری هر دو را خریده‌اند</td>
                <td className="num">{faInt(r.on_hand)}</td></tr>
            ))}</tbody>
          </table></div></div>
          {recEval && <p className="muted">آزمون اخیر: از {faInt(recEval.metrics.test_customers)} مشتری بازگشتی، {faPct(recEval.metrics.hit_rate_personal)} یکی از ۵ پیشنهاد شخصی را در ۶۰ روز بعد خریدند؛ با ۵ کالای پرفروش {faPct(recEval.metrics.hit_rate_popularity)}.</p>}
        </Details>
      )}

      <Details id="hist-h" title="تاریخچه خرید" extra={<><span className="muted">{faInt(invoices.length)} فاکتور</span></>}>
        <div className="card">
          {invoices.length === 0 ? <div className="empty">فاکتوری ثبت نشده است.</div> : (
            <div className="table-wrap"><table className="table-stack">
              <thead><tr><th>زمان</th><th>شماره</th><th>وضعیت</th><th className="num">مبلغ</th><th className="num">سود حاصل از فروش</th><th>اقلام</th></tr></thead>
              <tbody>{invoices.map((i) => {
                const st = STATUS[i.status] ?? { label: i.status, tone: 'info', counted: false };
                return (
                  <tr key={i.id}>
                    <td>{faDateTime(i.purchased_at)}</td>
                    <td><bdi dir="ltr">{i.order_number}</bdi></td>
                    <td>
                      <span className={`badge ${st.tone}`}>{st.label}</span>{!st.counted && <div className="muted" style={{ fontSize: 12 }}>در تحلیل خرید حساب نمی‌شود</div>}
                      {i.status === 'returned' && (
                        <form action={returnReasonAction} className="inline-form" style={{ marginBlockStart: 6 }}>
                          <input type="hidden" name="customerId" value={c.id} />
                          <input type="hidden" name="invoiceId" value={i.id} />
                          <select name="reason" defaultValue={i.return_reason ?? ''} aria-label={`دلیل مرجوعی فاکتور ${i.order_number}`}>
                            <option value="">دلیل ثبت نشده</option>
                            {REASONS.map((r) => <option key={r} value={r}>{REASON_FA[r]}</option>)}
                          </select>
                          <input name="note" defaultValue={i.return_note ?? ''} maxLength={200} placeholder="توضیح" aria-label="توضیح مرجوعی" style={{ flex: '1 1 8em' }} />
                          <button type="submit" className="btn">ثبت دلیل</button>
                        </form>
                      )}
                    </td>
                    <td className="num">{faTomanCompact(i.total_amount)}</td>
                    <td className="num">{faTomanCompact(i.net_profit)}{Number(i.wallet_amount) > 0 && <div className="muted" style={{ fontSize: 12 }}>پس از {faTomanCompact(i.wallet_amount)} اعتبار خرید</div>}</td>
                    <td className="wrap">{(i.items as { name: string; quantity: number }[]).map((it) => `${it.name} × ${faInt(it.quantity)}`).join('، ')}</td>
                  </tr>
                );
              })}</tbody>
            </table></div>
          )}
        </div>
      </Details>
    </main>
  );
}
