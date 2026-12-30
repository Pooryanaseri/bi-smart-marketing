import {renewalRequests} from '@/lib/renewals';
import { enterOwnedStore } from './owner-action';
import { InviteForm } from '../invite-form';
import {openStoreMonitor} from '../oversight/store/actions';
import Link from 'next/link';
import { randomUUID } from 'node:crypto';
import { notFound, redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { OwnerFields } from './owner-fields';
import { amOperator, operatorAppErrors, operatorGoalKpi, operatorStores, STATE_FA } from '@/modules/billing';
import { industryOptions, kitOf } from '@/lib/industry-kits.mjs';
import { authProvider } from '@/lib/local-auth.mjs';
import { operatorCreateStoreAction, operatorStoreAction, operatorGoalSettingsAction } from '../actions';

function Term() {
  return <><label>مدت اشتراک
    <select name="months" defaultValue="" required>
      <option value="" disabled>انتخاب کنید</option>
      <option value="3">۳ ماهه</option>
      <option value="6">۶ ماهه</option>
      <option value="12">یک ساله (۱۲ ماه)</option>
    </select>
  </label><label>مبلغ کل پرداخت‌شده بیرون از کیمیا (تومان)
  <input name="term_fee" inputMode="numeric" placeholder="نامشخص است؟ خالی بگذارید" /></label>
  <small>برای محاسبه سهم اشتراک در گزارش مالک است.</small></>;
}

export const dynamic = 'force-dynamic';

export default async function AdminPage({ searchParams }: { searchParams: Promise<Record<string, string | undefined>> }) {
  const claims = await getSessionClaims('/admin');
  if (!claims) redirect('/');
  const sp = await searchParams;
  const q = (sp.q ?? '').trim().slice(0, 80);
  const r = await withTenant(claims, async (db) => ((await amOperator(db))
    ? { requests:await renewalRequests(db,true),kpi: await operatorGoalKpi(db), errors: await operatorAppErrors(db, 24), stores: await operatorStores(db, q || null) } : null));
  if (!r) notFound();
  const { kpi, errors, stores } = r;
  const local = authProvider() === 'local';
  return (
    <main className="shell">
      {!r.requests&&<p className="notice">برای فعال شدن درخواست تمدید و سنجش جدید تبدیل، پایگاه داده را به‌روز کنید.</p>}
      {r.requests&&r.requests.length>0&&<section className="card card-body"><h2>درخواست‌های تمدید</h2>{r.requests.map(req=><p key={req.seller_id}>{stores.find(st=>st.id===req.seller_id)?.name??req.seller_id} · {faInt(req.months)} ماه · {faDate(req.requested_at)} · پس از تأیید پرداخت از فهرست فروشگاه‌ها تمدید کنید.</p>)}</section>}
      <header className="topbar">
        <div><h1>مدیریت سرویس</h1><Link href="/admin/pilot" className="btn">اقتصاد اشتراک و پایلوت</Link><div className="muted">ثبت و تمدید اشتراک فقط توسط مدیر اپ انجام می‌شود. پرداخت خارج از کیمیاست.</div></div>
      </header>
      <Link className="btn btn-primary" href="/kimia-team">مدیریت تیم کیمیا</Link>{' '}
      <Link className="btn" href="/oversight">پایش عملکرد، شکایات و تعیین سرپرست</Link>

      <section className="section" aria-labelledby="stores-h">
        <div className="section-head"><h2 id="stores-h">فروشگاه‌ها</h2></div>
        {sp.store === 'term' && <p className="notice" role="status">دوره ثبت شد. تاریخ پایان در فهرست فروشگاه‌ها به‌روز شد.</p>}
        {sp.store === 'made' && <p className="notice" role="status">فروشگاه ساخته شد. هر عضو با حساب خودش وارد می‌شود.</p>}
        {sp.store === 'same' && <p className="notice" role="status">این فرم قبلاً فرستاده شده بود؛ فروشگاه دوباره ساخته نشد.</p>}
        {sp.store === 'saved' && <p className="notice" role="status">ذخیره شد.</p>}

        {/* 0198: a new store from here (the local login: the owner signs in with this mobile or email) */}
        <details className="card" style={{ marginBlockStart: 12 }} open={stores.length === 0 && !q}>
          <summary className="card-body"><strong>ساختن فروشگاه تازه</strong></summary>
          <div className="card-body" style={{ paddingBlockStart: 0 }}>
            {!local ? <p className="notice">ساختن فروشگاه از اینجا فقط با ورود داخلی اپ (AUTH_PROVIDER=local) کار می‌کند.</p> : (
              <InviteForm action={operatorCreateStoreAction} className="sell-form">
                <input type="hidden" name="idempotency_key" value={randomUUID()} />
                <label>نام فروشگاه<input name="name" required minLength={2} maxLength={80} /></label>
                <label>صنف
                  <select name="industry" required defaultValue="">
                    <option value="" disabled>انتخاب کنید</option>
                    {industryOptions().map((g) => <optgroup key={g.group} label={g.group}>{g.options.map((o) => <option key={o.value} value={o.value}>{o.icon} {o.label}</option>)}</optgroup>)}
                  </select>
                </label>
                <label>شهر (اختیاری)<input name="city" maxLength={60} /></label>
                <OwnerFields />
                <Term />
                <small>دوره از زمان ثبت فروشگاه شروع می‌شود. پرداخت را پیش از ثبت، خارج از اپ بررسی کنید.</small>
                <label>شماره همراه مربی (الزامی برای شروع دوره)<input required name="support_phone" inputMode="tel" dir="ltr" /></label>
                <label><input type="checkbox" name="support_existing"/> مربی از قبل حساب دارای رمز دارد</label>
                <button type="submit" className="btn btn-primary">ساختن فروشگاه</button>
                <p className="muted" style={{ margin: 0 }}>
                  برای هر حساب جدید پیوند خصوصی جداگانه ساخته می‌شود. حساب موجود با همان رمز قبلی وارد می‌شود. منو و مرزهای تحلیلِ صنف در اولین ورود مالک چیده می‌شود.
                  اجازه ورود داده مربی را مالک در «تیم» می‌دهد.
                </p>
              </InviteForm>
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
                  <Link href={`/admin/classify?store=${st.id}`}>نوع کسب‌وکار و الگوی خرید بر اساس فروش</Link>
                  <p className="muted" style={{ margin: 0 }}>
                    ساخته‌شده {faDate(st.created_at)}{st.made_by_operator ? ' (از همین صفحه)' : ''}{st.ends_at ? ` · پایان ${st.state === 'trial' ? 'دوره قدیمی' : 'اشتراک'} ${faDate(st.ends_at)}` : ''}
                    {st.last_invoice ? ` · آخرین فاکتور ${faDate(st.last_invoice)}` : ' · هنوز فاکتوری ندارد'} · {faInt(st.members)} عضو
                  </p>
                  {local && st.own_store && <form action={enterOwnedStore}>
                    <input type="hidden" name="seller" value={st.id} />
                    <button className="btn btn-primary" type="submit">ورود به فروشگاه من (مالک)</button>
                  </form>}
                  <form action={openStoreMonitor}><input type="hidden" name="seller" value={st.id}/><button className="btn btn-primary">ورود به کسب‌وکار (مشاهده)</button></form>
                  <p style={{ margin: 0 }}>مالک: <bdi dir="ltr">{(st.owners ?? []).map((o) => (o.phone ? `0${o.phone.slice(3)}` : o.email)).join('، ') || '—'}</bdi>
                    {' · '}مربی: {st.support ? <><bdi dir="ltr">{st.support.phone ? `0${st.support.phone.slice(3)}` : '—'}</bdi>{st.support.name ? ` (${st.support.name})` : ''}{st.support.enters_data ? ' · اجازه ورود داده دارد' : ''}</> : 'ندارد'}</p>
                  <InviteForm action={operatorStoreAction} className="inline-form">
                    <input type="hidden" name="seller" value={st.id} /><input type="hidden" name="what" value="support" /><input type="hidden" name="q" value={q} />
                    <label>مربی یا جایگزین او<input required name="support_phone" inputMode="tel" dir="ltr" defaultValue={st.support?.phone ? `0${st.support.phone.slice(3)}` : ''} style={{ inlineSize: 140 }} /></label><label><input type="checkbox" name="support_existing"/> مربی از قبل حساب دارای رمز دارد</label>
                    <button type="submit" className="btn">ذخیره مربی</button>
                  </InviteForm>
                  <details>
                    <summary>{st.term_months ? 'آخرین دوره ثبت‌شده ' + faInt(st.term_months) + ' ماهه · ' : ''}ثبت یا تمدید اشتراک</summary>
                    <InviteForm action={operatorStoreAction} className="inline-form">
                      <input type="hidden" name="seller" value={st.id} />
                      <input type="hidden" name="what" value="term" />
                      <input type="hidden" name="q" value={q} />
                      <input type="hidden" name="expected" value={st.ends_at ?? ''} />
                      <Term />
                      <p>اگر اعتبار باقی مانده باشد، دوره به انتهای آن اضافه می‌شود. در غیر این صورت از امروز شروع می‌شود.</p>
                      <label><input type="checkbox" name="confirmed" required /> ثبت دوره برای {st.name} را تأیید می‌کنم</label>
                      <button type="submit" className="btn btn-primary">ثبت دوره</button>
                    </InviteForm>
                  </details>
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

    </main>
  );
}
