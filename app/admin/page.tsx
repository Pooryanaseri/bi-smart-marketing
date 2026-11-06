import { notFound, redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { isoToJalali } from '@/lib/jalali.mjs';
import { MONTHS } from '@/lib/billing.mjs';
import { amOperator, operatorState, STATE_FA } from '@/modules/billing';
import { operatorCouponAction, operatorDurationAction, operatorGuaranteeAction, operatorPlanAction } from '../actions';

export const dynamic = 'force-dynamic';

const jalali = (iso: string) => { const j = isoToJalali(new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date(iso))); return `${j.jy}/${String(j.jm).padStart(2, '0')}/${String(j.jd).padStart(2, '0')}`; };
const PAY_FA: Record<string, string> = { pending: 'نیمه‌کاره', paid: 'پرداخت‌شده', failed: 'ناموفق' };

/** The app's operator (0119): price, discounts by length, discount codes, and how the stores stand. Not a store page. */
export default async function AdminPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const s = await withTenant(claims, async (db) => ((await amOperator(db)) ? operatorState(db) : null));
  if (!s) notFound();
  const plan = s.plans.find((p) => p.key === 'standard');

  return (
    <main className="shell">
      <header className="topbar">
        <div><h1>مدیریت سرویس</h1><div className="muted">قیمت اشتراک، تخفیف‌ها و وضعیت فروشگاه‌ها · هر تغییر ثبت می‌شود</div></div>
      </header>

      <section className="section" aria-labelledby="stores-h">
        <div className="section-head"><h2 id="stores-h">فروشگاه‌ها</h2><span className="muted">دریافتی ۳۰ روز اخیر: {faInt(Number(s.paid_30d_rial) / 10)} تومان</span></div>
        <div className="card"><div className="card-body inline-form">
          {Object.entries(s.stores).map(([k, n]) => <span key={k} className="badge neutral">{STATE_FA[k as keyof typeof STATE_FA] ?? k}: {faInt(n)}</span>)}
        </div></div>
      </section>

      <section className="section" aria-labelledby="plan-h">
        <div className="section-head"><h2 id="plan-h">قیمت اشتراک</h2><span className={`badge ${plan?.active ? 'success' : 'warning'}`}>{plan?.active ? 'در فروش' : 'فروش خاموش'}</span></div>
        <div className="card"><div className="card-body">
          <form action={operatorPlanAction} className="sell-form">
            <label>نام اشتراک<input name="name" defaultValue={plan?.name_fa ?? 'اشتراک کامل'} required maxLength={60} /></label>
            <label>قیمت ماهانه (تومان)<input name="monthly_toman" defaultValue={plan?.monthly_toman ?? ''} inputMode="numeric" dir="ltr" /></label>
            <label className="sell-check"><input type="checkbox" name="active" defaultChecked={plan?.active ?? false} /> <span>در فروش باشد</span></label>
            <button type="submit" className="btn btn-primary">ذخیره قیمت</button>
          </form>
        </div></div>
      </section>

      <section className="section" aria-labelledby="guarantee-h">
        <div className="section-head"><h2 id="guarantee-h">ضمانت بازگشت</h2>
          <span className={`badge ${plan?.guarantee_days ? 'success' : 'warning'}`}>{plan?.guarantee_days ? `${faInt(plan.guarantee_days)} روز` : 'خاموش'}</span></div>
        <div className="card"><div className="card-body">
          <form action={operatorGuaranteeAction} className="sell-form">
            <label>دوره ضمانت پس از اولین پرداخت (روز؛ خالی = بدون ضمانت)<input name="days" defaultValue={plan?.guarantee_days ?? ''} inputMode="numeric" dir="ltr" placeholder="90" /></label>
            <label>حداقل اقدام تأییدشده در این دوره (تا فروشگاه واقعاً از اپ استفاده کرده باشد)<input name="min_actions" defaultValue={plan?.guarantee_min_actions ?? 3} inputMode="numeric" dir="ltr" required /></label>
            <label>سود اضافه باید چند برابر مبلغ پرداختی باشد (۱ = برابر)<input name="multiple" defaultValue={plan?.guarantee_multiple ?? 1} inputMode="decimal" dir="ltr" required /></label>
            <p className="muted" style={{ margin: 0 }}>اگر سود اضافه‌ای که اپ با گروه مقایسه سنجید کمتر از این بود، فروشگاه به همان تعداد ماهی که پرداخته، ماه رایگان می‌گیرد؛ یک بار، تا ۳۰ روز پس از دوره.</p>
            <button type="submit" className="btn btn-primary">ذخیره ضمانت</button>
          </form>
        </div></div>
      </section>

      <section className="section" aria-labelledby="dur-h">
        <div className="section-head"><h2 id="dur-h">مدت‌ها و تخفیف هر مدت</h2></div>
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th scope="col">مدت</th><th scope="col">قیمت بدون تخفیف</th><th scope="col">تخفیف (درصد) و فروش</th></tr></thead>
          <tbody>{s.durations.map((d) => (
            <tr key={d.months}>
              <td>{faInt(d.months)} ماه</td>
              <td>{plan?.monthly_toman ? `${faInt(plan.monthly_toman * d.months)} تومان` : '—'}</td>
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

      {s.payments.length > 0 && (
        <section className="section" aria-labelledby="pay-h">
          <div className="section-head"><h2 id="pay-h">پرداخت‌های اخیر</h2></div>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th scope="col">تاریخ</th><th scope="col">فروشگاه</th><th scope="col">مدت</th><th scope="col">قیمت پایه</th><th scope="col">پرداختی (تومان)</th><th scope="col">کد</th><th scope="col">وضعیت</th></tr></thead>
            <tbody>{s.payments.map((p, i) => (
              <tr key={i}>
                <td>{faDate(p.created_at)}</td><td>{p.store}</td><td>{faInt(p.months)} ماه</td>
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
