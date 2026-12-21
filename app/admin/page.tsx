import {openStoreMonitor} from '../oversight/store/actions';
import Link from 'next/link';
import { randomUUID } from 'node:crypto';
import { notFound, redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { isoToJalali } from '@/lib/jalali.mjs';
import { FEE_STATUS_FA, MONTHS, SUPPORT_FA } from '@/lib/billing.mjs';
import { INDUSTRIES } from '@/lib/business-profile.mjs';
import { amOperator, operatorAppErrors, operatorGoalKpi, operatorState, operatorStores, STATE_FA } from '@/modules/billing';
import { industryOptions, kitOf } from '@/lib/industry-kits.mjs';
import { authProvider } from '@/lib/local-auth.mjs';
import { operatorCreateStoreAction, operatorStoreAction, operatorCouponAction, operatorDurationAction, operatorGoalSettingsAction, operatorLinesAction, operatorPlanAction, operatorSizeBandAction, operatorWaiveFeeAction } from '../actions';

export const dynamic = 'force-dynamic';

const jalali = (iso: string) => { const j = isoToJalali(new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date(iso))); return `${j.jy}/${String(j.jm).padStart(2, '0')}/${String(j.jd).padStart(2, '0')}`; };
const PAY_FA: Record<string, string> = { pending: 'نیمه‌کاره', paid: 'پرداخت‌شده', failed: 'ناموفق' };

/** The app's operator (0119): price, discounts by length, discount codes, and how the stores stand. Not a store page. */
export default async function AdminPage({ searchParams }: { searchParams: Promise<Record<string, string | undefined>> }) {
  const claims = await getSessionClaims('/admin');
  if (!claims) redirect('/');
  const sp = await searchParams;
  const q = (sp.q ?? '').trim().slice(0, 80);
  const r = await withTenant(claims, async (db) => ((await amOperator(db))
    ? { s: await operatorState(db), kpi: await operatorGoalKpi(db), errors: await operatorAppErrors(db, 24), stores: await operatorStores(db, q || null) } : null));
  if (!r) notFound();
  const { s, kpi, errors, stores } = r;
  const local = authProvider() === 'local';
  const priced = s.plans.filter((p) => p.monthly_toman && p.key !== 'assisted_quarter');

  return (
    <main className="shell">
      <header className="topbar">
        <div><h1>مدیریت سرویس</h1><div className="muted">قیمت اشتراک، تخفیف‌ها و وضعیت فروشگاه‌ها · هر تغییر ثبت می‌شود</div></div>
      </header>
      <Link className="btn btn-primary" href="/kimia-team">مدیریت تیم کیمیا</Link>{' '}
      <Link className="btn" href="/oversight">پایش عملکرد، شکایات و تعیین سرپرست</Link>

      <section className="section" aria-labelledby="stores-h">
        <div className="section-head"><h2 id="stores-h">فروشگاه‌ها</h2><span className="muted">دریافتی ۳۰ روز اخیر: {faInt(Number(s.paid_30d_rial) / 10)} تومان</span></div>
        <div className="card"><div className="card-body inline-form">
          {Object.entries(s.stores).map(([k, n]) => <span key={k} className="badge neutral">{STATE_FA[k as keyof typeof STATE_FA] ?? k}: {faInt(n)}</span>)}
        </div></div>
        {sp.store === 'made' && <p className="notice" role="status">فروشگاه ساخته شد. رمز اولیه حساب تازه را خصوصی به مالک بدهید؛ در اولین ورود رمز شخصی تعیین می‌کند.</p>}
        {sp.store === 'same' && <p className="notice" role="status">این فرم قبلاً فرستاده شده بود؛ فروشگاه دوباره ساخته نشد.</p>}
        {sp.store === 'saved' && <p className="notice" role="status">ذخیره شد.</p>}

        {/* 0198: a new store from here (the local login: the owner signs in with this mobile or email) */}
        <details className="card" style={{ marginBlockStart: 12 }} open={stores.length === 0 && !q}>
          <summary className="card-body"><strong>ساختن فروشگاه تازه</strong></summary>
          <div className="card-body" style={{ paddingBlockStart: 0 }}>
            {!local ? <p className="notice">ساختن فروشگاه از اینجا فقط با ورود داخلی اپ (AUTH_PROVIDER=local) کار می‌کند.</p> : (
              <form action={operatorCreateStoreAction} className="sell-form">
                <input type="hidden" name="idempotency_key" value={randomUUID()} />
                <label>نام فروشگاه<input name="name" required minLength={2} maxLength={80} /></label>
                <label>صنف
                  <select name="industry" required defaultValue="">
                    <option value="" disabled>انتخاب کنید</option>
                    {industryOptions().map((g) => <optgroup key={g.group} label={g.group}>{g.options.map((o) => <option key={o.value} value={o.value}>{o.icon} {o.label}</option>)}</optgroup>)}
                  </select>
                </label>
                <label>شهر (اختیاری)<input name="city" maxLength={60} /></label>
                <label>شماره همراه مالک<input name="owner_phone" inputMode="tel" dir="ltr" placeholder="09121234567" /></label>
                <label>ایمیل مالک (اختیاری؛ اگر شماره نیست)<input name="owner_email" type="email" dir="ltr" /></label>
                <label>رمز اولیه مالک جدید (حداقل ۱۵ نویسه)<input name="owner_password" type="password" minLength={15} maxLength={512} dir="ltr" autoComplete="new-password"/></label>
                <fieldset style={{ border: 0, padding: 0, margin: 0, display: 'grid', gap: 6 }}>
                  <legend>اشتراک</legend>
                  <label className="inline-form"><input type="radio" name="billing" value="trial" defaultChecked /> دوره رایگان، بعد مالک خودش اشتراک می‌خرد</label>
                  <label className="inline-form"><input type="radio" name="billing" value="managed" /> مدیریت‌شده توسط شما (بدون اشتراک در اپ؛ قرارداد و پرداخت بیرون از اپ)</label>
                </fieldset>
                <label>روزهای دوره رایگان (۱ تا ۹۰؛ فقط برای «دوره رایگان»)<input name="trial_days" inputMode="numeric" dir="ltr" defaultValue="14" style={{ inlineSize: 90 }} /></label>
                <label>شماره همراه پشتیبان (اختیاری؛ یک پشتیبان برای هر فروشگاه)<input name="support_phone" inputMode="tel" dir="ltr" /></label>
                <label>رمز اولیه پشتیبان جدید (اگر حساب دارد خالی بماند)<input name="support_password" type="password" minLength={15} maxLength={512} dir="ltr" autoComplete="new-password"/></label>
                <button type="submit" className="btn btn-primary">ساختن فروشگاه</button>
                <p className="muted" style={{ margin: 0 }}>
                  اگر حساب مدیریتی موجود و اطلاعات تماس دقیقاً مطابق است، رمز اولیه را خالی بگذارید. برای حساب جدید رمز اولیه تعیین کنید. منو و مرزهای تحلیلِ صنف در اولین ورود مالک چیده می‌شود.
                  اجازه ورود داده پشتیبان را مالک در «تیم» می‌دهد.
                </p>
              </form>
            )}
          </div>
        </details>

        <form method="get" className="inline-form" style={{ marginBlock: 12 }}>
          <label htmlFor="q">جست‌وجو (نام فروشگاه، شماره یا ایمیل)</label>
          <input id="q" name="q" defaultValue={q} style={{ inlineSize: 200 }} />
          <button type="submit" className="btn">بگرد</button>
        </form>
        {stores.length === 0 ? <p className="muted">{q ? 'فروشگاهی پیدا نشد.' : 'هنوز فروشگاهی نیست.'}</p> : (
          <div style={{ display: 'grid', gap: 8 }}>
            {stores.map((st) => (
              <details key={st.id} className="card">
                <summary className="card-body">
                  <strong>{st.name}</strong>{' '}
                  <span className="badge neutral">{STATE_FA[st.state] ?? st.state}</span>{st.is_demo && <> <span className="badge neutral">نمونه</span></>}{' '}
                  <span className="muted">{kitOf(st.industry ?? '')?.label ?? '—'}{st.city ? ` · ${st.city}` : ''} · {faInt(st.invoices_30d)} فاکتور در ۳۰ روز</span>
                </summary>
                <div className="card-body" style={{ display: 'grid', gap: 8, paddingBlockStart: 0 }}>
                  <p className="muted" style={{ margin: 0 }}>
                    ساخته‌شده {faDate(st.created_at)}{st.made_by_operator ? ' (از همین صفحه)' : ''}{st.ends_at ? ` · پایان ${st.state === 'trial' ? 'دوره رایگان' : 'اشتراک'} ${faDate(st.ends_at)}` : ''}
                    {st.last_invoice ? ` · آخرین فاکتور ${faDate(st.last_invoice)}` : ' · هنوز فاکتوری ندارد'} · {faInt(st.members)} عضو
                  </p>
                  <form action={openStoreMonitor}><input type="hidden" name="seller" value={st.id}/><button className="btn btn-primary">ورود به کسب‌وکار (مشاهده)</button></form>
                  <p style={{ margin: 0 }}>مالک: <bdi dir="ltr">{(st.owners ?? []).map((o) => (o.phone ? `0${o.phone.slice(3)}` : o.email)).join('، ') || '—'}</bdi>
                    {' · '}پشتیبان: {st.support ? <><bdi dir="ltr">{st.support.phone ? `0${st.support.phone.slice(3)}` : '—'}</bdi>{st.support.name ? ` (${st.support.name})` : ''}{st.support.enters_data ? ' · اجازه ورود داده دارد' : ''}</> : 'ندارد'}</p>
                  <form action={operatorStoreAction} className="inline-form">
                    <input type="hidden" name="seller" value={st.id} /><input type="hidden" name="what" value="support" /><input type="hidden" name="q" value={q} />
                    <label>پشتیبان (خالی = برداشتن)<input name="support_phone" inputMode="tel" dir="ltr" defaultValue={st.support?.phone ? `0${st.support.phone.slice(3)}` : ''} style={{ inlineSize: 140 }} /></label><label>رمز اولیه پشتیبان جدید<input name="support_password" type="password" minLength={15} maxLength={512} dir="ltr" autoComplete="new-password"/></label>
                    <button type="submit" className="btn">ذخیره پشتیبان</button>
                  </form>
                  {(st.state === 'trial' || st.state === 'grace' || st.state === 'expired') && (
                    <form action={operatorStoreAction} className="inline-form">
                      <input type="hidden" name="seller" value={st.id} /><input type="hidden" name="what" value="trial" /><input type="hidden" name="q" value={q} />
                      <label>روزهای رایگان بیشتر (۱ تا ۹۰)<input name="days" inputMode="numeric" dir="ltr" defaultValue="7" style={{ inlineSize: 70 }} /></label>
                      <button type="submit" className="btn">افزودن</button>
                    </form>
                  )}
                </div>
              </details>
            ))}
          </div>
        )}
      </section>

      {/* 0195: the server's own errors, grouped; the health check alerts on new ones */}
      <section className="section" aria-labelledby="err-h">
        <div className="section-head"><h2 id="err-h">خطاهای سرور (۲۴ ساعت)</h2>
          <span className={`badge ${errors.length ? 'warning' : 'success'}`}>{errors.length ? `${faInt(errors.reduce((t, e) => t + Number(e.count), 0))} خطا در ${faInt(errors.length)} نوع` : 'بدون خطا'}</span>
        </div>
        {errors.length > 0 && (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th scope="col">مسیر</th><th scope="col">خطا</th><th scope="col">تعداد</th><th scope="col">آخرین بار</th></tr></thead>
            <tbody>{errors.map((e) => (
              <tr key={e.fingerprint}>
                <td dir="ltr" style={{ textAlign: 'start' }}>{e.route} <span className="muted">({e.kind})</span></td>
                <td dir="ltr" style={{ textAlign: 'start' }}>{e.message}{e.digest && <div className="muted">digest {e.digest}</div>}</td>
                <td>{faInt(e.count)}</td>
                <td>{faDate(e.last_seen)}</td>
              </tr>
            ))}</tbody>
          </table></div></div>
        )}
        <p className="muted">فقط مسیر صفحه و خط اول خطا، با عددها، ایمیل و شماره‌ها پوشانده؛ هیچ داده مشتری یا فروشگاهی. بررسی سلامت هر بار خطاهای یک ساعت اخیر را هم خبر می‌دهد.</p>
      </section>

      {/* 0190: the app's own record on committed goals, the guarantee, and stores behind with nothing done */}
      <section className="section" aria-labelledby="kpi-h">
        <div className="section-head"><h2 id="kpi-h">رسیدن به هدف‌های تعهدی</h2>
          <span className={`badge ${kpi.judged === 0 ? 'neutral' : kpi.reached / kpi.judged >= 0.9 ? 'success' : 'warning'}`}>
            {kpi.judged === 0 ? 'هنوز دوره‌ای تمام نشده' : `${faInt(Math.round(kpi.reached / kpi.judged * 100))}٪ رسید (هدف: ۹۰٪)`}
          </span>
        </div>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <p style={{ margin: 0 }}>{faInt(kpi.judged)} دوره سنجیده شد: {faInt(kpi.reached)} به هدف رسید.</p>
          <details>
            <summary>تنظیمات سنجش هدف (برای همه فروشگاه‌ها)</summary>
            <form action={operatorGoalSettingsAction} className="sell-form" style={{ marginBlockStart: 8 }}>
              <label>حاشیه هدف داخلی (درصد، ۰ تا ۵۰)<input name="margin_pct" defaultValue={kpi.settings.margin_pct} inputMode="numeric" dir="ltr" /></label>
              <label>پوشش فاصله با ابزارها در هدف تعهدی (برابر، ۱ تا ۳)<input name="coverage" defaultValue={kpi.settings.coverage} inputMode="decimal" dir="ltr" /></label>
              <label>سهم دوره‌های گذشته که هدف تعهدی می‌تواند از آن جا بماند (درصد، ۵ تا ۵۰؛ ۱۰ = «۹ از ۱۰»)<input name="fail_pct" defaultValue={kpi.settings.fail_pct} inputMode="numeric" dir="ltr" /></label>
              <label>هشدار عقب‌ماندگی از روز (۳ تا ۲۰)<input name="start_day" defaultValue={kpi.settings.start_day} inputMode="numeric" dir="ltr" /></label>
              <label>«فوری» بعد از چند روز بی‌جبران (۱ تا ۷)<input name="urgent_days" defaultValue={kpi.settings.urgent_days} inputMode="numeric" dir="ltr" /></label>
              <label>مهلت بررسی تصمیم مالک (روز، ۱ تا ۱۴)<input name="decision_days" defaultValue={kpi.settings.decision_days} inputMode="numeric" dir="ltr" /></label>
              <label>روزهای پرفروشِ بی‌فاکتور که در ماه پذیرفته است (۰ تا ۱۰؛ بیشتر از آن یعنی فروش کامل ثبت نشده)<input name="gap_days" defaultValue={kpi.settings.gap_days} inputMode="numeric" dir="ltr" /></label>
              <label>اضافه صندوق نسبت به دفتر که پذیرفته است (درصد فروش، ۰ تا ۱۰)<input name="cash_over_pct" defaultValue={kpi.settings.cash_over_pct} inputMode="decimal" dir="ltr" /></label>
              <label>هدف تعهدی فروشگاه تازه (کمتر از ۹۰ روز فروش)، چند درصد پایین‌تر از روندش (۰ تا ۵۰)<input name="new_store_pct" defaultValue={kpi.settings.new_store_pct} inputMode="numeric" dir="ltr" /></label>
              <button type="submit" className="btn">ذخیره</button>
            </form>
          </details>
          {kpi.behind.length > 0 ? (
            <>
              <strong>عقب از برنامه، بدون جبران در ۲ روز گذشته</strong>
              <ul style={{ margin: 0, paddingInlineStart: 20 }}>{kpi.behind.map((b) => (
                <li key={b.store}>{b.store}: {faInt(b.pct)}٪ برنامه (هدف {faInt(b.target)} تومان){b.last_recovery ? ` · آخرین جبران ${faDate(b.last_recovery)}` : ' · هنوز جبرانی ثبت نشده'}</li>
              ))}</ul>
            </>
          ) : <p className="muted" style={{ margin: 0 }}>فروشگاهی عقب‌مانده و بی‌اقدام نیست.</p>}
        </div></div>
      </section>

      <section className="section" aria-labelledby="plan-h">
        <div className="section-head"><h2 id="plan-h">سطح‌های اشتراک</h2></div>
        <p className="muted">
          قیمت ماهانه هر سطح، قیمت فروشگاه «کوچک» است و برای فروشگاه بزرگ‌تر در ضریب اندازه ضرب می‌شود (بخش بعد). سه سطح کف دارند: ماهی ۵ میلیون
          (۱۵ میلیون سه‌ماهه). سهم موفقیت خاموش است (خالی) تا قیمت به عددهایی که فروشنده وارد می‌کند وابسته نباشد؛ فقط برای قرارداد خاص روشنش کنید.
        </p>
        {s.plans.map((plan) => (
          <div key={plan.key} className="card" style={{ marginBlockEnd: 12 }}><div className="card-body">
            <div className="inline-form" style={{ marginBlockEnd: 8 }}>
              <strong>{plan.name_fa}</strong> <span className="muted" dir="ltr">{plan.key}</span>
              <span className={`badge ${plan.active ? 'success' : 'warning'}`}>{plan.active ? 'در فروش' : 'فروش خاموش'}</span>
            </div>
            {plan.key === 'assisted_quarter' ? <form action={operatorPlanAction} className="sell-form"><p>بسته سه‌ماهه با پشتیبانی اجرایی، ۲۰ میلیون تومان.</p>
              <input type="hidden" name="key" value={plan.key}/><input type="hidden" name="name" value={plan.name_fa}/>
              <input type="hidden" name="monthly_toman" value={plan.monthly_toman ?? ''}/><input type="hidden" name="support" value="standard"/>
              <input type="hidden" name="success_cap_multiple" value="1"/>
              <label><input type="checkbox" name="active" defaultChecked={plan.active}/> در فروش باشد</label><button className="btn">ذخیره</button></form> : <form action={operatorPlanAction} className="sell-form">
              <input type="hidden" name="key" value={plan.key} />
              <label>نام<input name="name" defaultValue={plan.name_fa} required maxLength={60} /></label>
              <label>قیمت ماهانه (تومان)<input name="monthly_toman" defaultValue={plan.monthly_toman ?? ''} inputMode="numeric" dir="ltr" /></label>
              <label>پشتیبانی
                <select name="support" defaultValue={plan.support}>
                  {Object.entries(SUPPORT_FA).map(([k, v]) => <option key={k} value={k}>{v.title}</option>)}
                </select>
              </label>
              <label>سهم موفقیت (درصد؛ خالی = ندارد)<input name="success_rate_pct" defaultValue={plan.success_rate_pct ?? ''} inputMode="decimal" dir="ltr" /></label>
              <label>سقف سهم (چند برابر مبلغ ثابت)<input name="success_cap_multiple" defaultValue={plan.success_cap_multiple} inputMode="decimal" dir="ltr" /></label>
              <label className="sell-check"><input type="checkbox" name="active" defaultChecked={plan.active} /> <span>در فروش باشد</span></label>
              <button type="submit" className="btn btn-primary">ذخیره</button>
            </form>}
          </div></div>
        ))}
      </section>

      {/* 0185: what every tier costs for each length and store size, from the prices above (the same rule as billing_quote) */}
      <section className="section" aria-labelledby="preview-h">
        <div className="section-head"><h2 id="preview-h">قیمت نهایی هر سطح</h2></div>
        <p className="muted">از قیمت ماهانه بالا، ضریب اندازه فروشگاه و تخفیف هر مدت (بدون کد تخفیف). با تغییر هر کدام، این جدول هم عوض می‌شود.</p>
        {s.plans.filter((p) => p.floor_monthly_toman != null && p.monthly_toman).map((p) => (
          <div key={p.key} className="card" style={{ marginBlockEnd: 12 }}><div className="table-wrap"><table className="table-stack">
            <caption style={{ textAlign: 'start', padding: 8 }}><strong>{p.name_fa}</strong>{p.active ? '' : ' (فروش خاموش)'}</caption>
            <thead><tr><th scope="col">اندازه فروشگاه</th>{s.durations.filter((d) => d.active).map((d) => <th key={d.months} scope="col">{faInt(d.months)} ماه{Number(d.discount_pct) > 0 ? ` (${faInt(d.discount_pct)}٪ تخفیف)` : ''}</th>)}</tr></thead>
            <tbody>{(s.size_bands ?? []).map((b) => (
              <tr key={b.key}>
                <td>{b.name_fa} (×{Number(b.multiplier).toLocaleString('fa-IR')})</td>
                {s.durations.filter((d) => d.active).map((d) => (
                  <td key={d.months}>{faInt(Math.round(Math.round(p.monthly_toman! * Number(b.multiplier)) * d.months * (1 - Number(d.discount_pct) / 100)))} تومان</td>
                ))}
              </tr>
            ))}</tbody>
          </table></div></div>
        ))}
      </section>

      <section className="section" aria-labelledby="size-h">
        <div className="section-head"><h2 id="size-h">اندازه فروشگاه</h2></div>
        <p className="muted">
          اندازه را خود آپ لحظه خرید می‌شمارد: فاکتورهای معتبر ۹۰ روز گذشته به ازای هر ماه (فروشگاه تازه با کمتر از ۵۰ فاکتور: کوچک‌ترین اندازه).
          روی پرداخت قفل می‌شود؛ آخر دوره حسابی نیست و فقط تمدید بعدی با اندازه آن روز قیمت می‌خورد.
          اگر ردیف‌های کالا تقسیم بر «ردیف در هر فاکتور» بیشتر از تعداد فاکتور باشد، همان شمرده می‌شود (جمع کردن چند خرید در یک فاکتور اندازه را کم نمی‌کند).
        </p>
        <form action={operatorLinesAction} className="inline-form" style={{ marginBlockEnd: 12 }}>
          <label>ردیف کالا در هر فاکتور (عمومی، برای فروشگاهی که صنفش را انتخاب نکرده)<input name="lines_per_invoice" defaultValue={s.lines_per_invoice ?? 4} inputMode="decimal" dir="ltr" style={{ inlineSize: 70, flex: 'none' }} /></label>
          <button type="submit" className="btn">ثبت</button>
        </form>
        <details style={{ marginBlockEnd: 12 }}>
          <summary>ردیف کالا در هر فاکتور، به تفکیک صنف</summary>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th scope="col">صنف</th><th scope="col">ردیف در هر فاکتور</th></tr></thead>
            <tbody>{Object.entries(s.industry_lines ?? {}).sort(([a], [b]) => (INDUSTRIES[a] ?? a).localeCompare(INDUSTRIES[b] ?? b, 'fa')).map(([k, n]) => (
              <tr key={k}>
                <td>{INDUSTRIES[k] ?? k}</td>
                <td>
                  <form action={operatorLinesAction} className="inline-form">
                    <input type="hidden" name="industry" value={k} />
                    <input name="lines_per_invoice" defaultValue={n} inputMode="decimal" dir="ltr" aria-label={`ردیف در هر فاکتور ${INDUSTRIES[k] ?? k}`} style={{ inlineSize: 70, flex: 'none' }} />
                    <button type="submit" className="btn">ثبت</button>
                  </form>
                </td>
              </tr>
            ))}</tbody>
          </table></div></div>
        </details>
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th scope="col">اندازه</th><th scope="col">از چند فاکتور در ماه و ضریب قیمت</th></tr></thead>
          <tbody>{(s.size_bands ?? []).map((b) => (
            <tr key={b.key}>
              <td>{b.name_fa}</td>
              <td>
                <form action={operatorSizeBandAction} className="inline-form">
                  <input type="hidden" name="key" value={b.key} />
                  <label>از<input name="min_monthly_invoices" defaultValue={b.min_monthly_invoices} inputMode="numeric" dir="ltr" readOnly={b.key === 'small'} style={{ inlineSize: 90, flex: 'none' }} /></label>
                  <label>ضریب<input name="multiplier" defaultValue={b.multiplier} inputMode="decimal" dir="ltr" style={{ inlineSize: 70, flex: 'none' }} /></label>
                  <button type="submit" className="btn">ثبت</button>
                </form>
              </td>
            </tr>
          ))}</tbody>
        </table></div></div>
      </section>

      <section className="section" aria-labelledby="dur-h">
        <div className="section-head"><h2 id="dur-h">مدت‌ها و تخفیف هر مدت</h2></div>
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th scope="col">مدت</th><th scope="col">قیمت بدون تخفیف (فروشگاه کوچک)</th><th scope="col">تخفیف (درصد) و فروش</th></tr></thead>
          <tbody>{s.durations.map((d) => (
            <tr key={d.months}>
              <td>{faInt(d.months)} ماه</td>
              <td>{priced.length ? priced.map((p) => `${p.name_fa}: ${faInt(p.monthly_toman! * d.months)}`).join(' · ') : '—'}</td>
              <td>
                <form action={operatorDurationAction} className="inline-form">
                  <input type="hidden" name="months" value={d.months} />
                  <input name="discount_pct" defaultValue={d.discount_pct} inputMode="decimal" dir="ltr" aria-label={`تخفیف ${d.months} ماه`} style={{ inlineSize: 70, flex: 'none' }} />
                  <label className="sell-check"><input type="checkbox" name="active" defaultChecked={d.active} /> <span>در فروش</span></label>
                  <button type="submit" className="btn">ثبت</button>
                </form>
              </td>
            </tr>
          ))}</tbody>
        </table></div></div>
      </section>

      <section className="section" aria-labelledby="coupon-h">
        <div className="section-head"><h2 id="coupon-h">کدهای تخفیف</h2></div>
        <div className="card"><div className="card-body">
          <form action={operatorCouponAction} className="sell-form">
            <label>کد (حروف انگلیسی و رقم، ۴ تا ۲۰؛ برای حدس‌نخوردن دست‌کم ۸ نویسه)<input name="code" required maxLength={20} dir="ltr" /></label>
            <label>درصد تخفیف<input name="percent" required inputMode="decimal" dir="ltr" /></label>
            <label>سقف تعداد استفاده (خالی = بی‌سقف)<input name="max" inputMode="numeric" dir="ltr" /></label>
            <label>تا تاریخ (شمسی، خالی = بی‌پایان)<input name="valid_until" placeholder="۱۴۰۵/۰۹/۳۰" dir="ltr" /></label>
            <fieldset className="inline-form" style={{ border: 0, padding: 0, margin: 0 }}>
              <legend>برای کدام مدت‌ها (هیچ = همه)</legend>
              {MONTHS.map((m) => <label key={m} className="sell-check"><input type="checkbox" name="months" value={m} /> <span style={{ whiteSpace: 'nowrap' }}>{faInt(m)} ماه</span></label>)}
            </fieldset>
            <label>یادداشت (برای خودتان)<input name="note" maxLength={200} /></label>
            <label className="sell-check"><input type="checkbox" name="active" defaultChecked /> <span>فعال</span></label>
            <button type="submit" className="btn btn-primary">ذخیره کد</button>
          </form>
          <p className="muted">کد هم‌نام قبلی با این فرم به‌روز می‌شود؛ برای خاموش کردن، همان کد را بدون تیک «فعال» ذخیره کنید. استفاده فقط با پرداخت موفق شمرده می‌شود.</p>
        </div></div>
        {s.coupons.length > 0 && (
          <div className="card" style={{ marginBlockStart: 12 }}><div className="table-wrap"><table className="table-stack">
            <thead><tr><th scope="col">کد</th><th scope="col">تخفیف</th><th scope="col">استفاده</th><th scope="col">تا</th><th scope="col">مدت‌ها</th><th scope="col">وضعیت</th></tr></thead>
            <tbody>{s.coupons.map((c) => (
              <tr key={c.code}>
                <td dir="ltr" style={{ textAlign: 'start' }}>{c.code}{c.note && <div className="muted">{c.note}</div>}</td>
                <td>{faInt(c.percent_off)}٪</td>
                <td>{faInt(c.redeemed)}{c.max_redemptions ? ` از ${faInt(c.max_redemptions)}` : ''}</td>
                <td>{c.valid_until ? jalali(c.valid_until) : '—'}</td>
                <td>{c.months?.length ? c.months.map((m) => faInt(m)).join('، ') : 'همه'}</td>
                <td>{c.active ? 'فعال' : 'خاموش'}</td>
              </tr>
            ))}</tbody>
          </table></div></div>
        )}
      </section>

      {(s.fees ?? []).length > 0 && (
        <section className="section" aria-labelledby="fee-h">
          <div className="section-head"><h2 id="fee-h">سهم‌های موفقیت</h2></div>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th scope="col">فروشگاه</th><th scope="col">دوره</th><th scope="col">سود / روند / هدف</th><th scope="col">سهم (تومان)</th><th scope="col">وضعیت</th></tr></thead>
            <tbody>{s.fees!.map((f) => (
              <tr key={f.id}>
                <td>{f.store}</td>
                <td>{f.period_start ? `${faDate(f.period_start)} تا ${faDate(f.period_end!)}` : 'بدون هدف'}</td>
                <td>{f.actual != null ? `${faInt(f.actual)} / ${faInt(f.baseline!)} / ${faInt(f.target!)}` : '—'}</td>
                <td>{faInt(f.fee_toman)}</td>
                <td>
                  {FEE_STATUS_FA[f.status as keyof typeof FEE_STATUS_FA] ?? f.status}
                  {f.waive_reason && <div className="muted">{f.waive_reason}</div>}
                  {f.status === 'due' && (
                    <form action={operatorWaiveFeeAction} className="inline-form">
                      <input type="hidden" name="fee" value={f.id} />
                      <input name="reason" required minLength={3} maxLength={300} placeholder="دلیل بخشیدن" aria-label="دلیل بخشیدن" />
                      <button type="submit" className="btn">بخشیدن</button>
                    </form>
                  )}
                </td>
              </tr>
            ))}</tbody>
          </table></div></div>
        </section>
      )}

      {s.payments.length > 0 && (
        <section className="section" aria-labelledby="pay-h">
          <div className="section-head"><h2 id="pay-h">پرداخت‌های اخیر</h2></div>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th scope="col">تاریخ</th><th scope="col">فروشگاه</th><th scope="col">مدت</th><th scope="col">قیمت پایه</th><th scope="col">پرداختی (تومان)</th><th scope="col">کد</th><th scope="col">وضعیت</th></tr></thead>
            <tbody>{s.payments.map((p, i) => (
              <tr key={i}>
                <td>{faDate(p.created_at)}</td><td>{p.store}</td><td>{p.kind === 'success_fee' ? 'سهم موفقیت' : `${faInt(p.months)} ماه`}</td>
                <td>{p.list_amount_rial ? faInt(p.list_amount_rial / 10) : '—'}</td><td>{faInt(p.amount_rial / 10)}</td>
                <td dir="ltr">{p.coupon_code ?? '—'}</td><td>{PAY_FA[p.status] ?? p.status}</td>
              </tr>
            ))}</tbody>
          </table></div></div>
        </section>
      )}
    </main>
  );
}
