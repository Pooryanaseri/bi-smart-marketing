import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { daysLeft, gatewayName, MONTHS } from '@/lib/billing.mjs';
import { getGuarantee, getSubscription, getValueReport, listPayments, listPlans, quote, STATE_FA, type GuaranteeStatus, type Quote } from '@/modules/billing';
import { billingStartAction, guaranteeAction } from '../actions';

export const dynamic = 'force-dynamic';

const PAY_FA: Record<string, { text: string; bad?: boolean }> = {
  paid: { text: 'پرداخت انجام شد و اشتراک تمدید شد.' },
  failed: { text: 'پرداخت انجام نشد. اگر مبلغی از حساب شما کم شده، درگاه آن را برمی‌گرداند.', bad: true },
  unknown: { text: 'این پرداخت پیدا نشد.', bad: true },
};
const STATUS_FA = { pending: 'نیمه‌کاره', paid: 'پرداخت‌شده', failed: 'ناموفق' } as const;

/** The subscription (0116): where the store stands, and paying for 1, 3 or 12 months. Owner only. */
export default async function BillingPage({ searchParams }: { searchParams: Promise<{ pay?: string; a?: string; coupon?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  if (claims.seller_role !== 'owner') redirect('/');
  const { pay, a, coupon: rawCoupon } = await searchParams;
  const coupon = rawCoupon && /^[A-Za-z0-9]{4,20}$/.test(rawCoupon.trim()) ? rawCoupon.trim().toUpperCase() : null;
  const { sub, plans, payments, quotes, couponOk, invite, value, guarantee } = await withTenant(claims, async (db) => {
    const plans = await listPlans(db);
    const quotes: Record<string, Quote[]> = {};
    let couponOk: boolean | null = coupon ? false : null;
    for (const p of plans) {
      quotes[p.key] = [];
      for (const m of MONTHS) {
        // a code that does not apply to this length: its price without the code
        let q = await quote(db, p.key, m, coupon);
        if (coupon && q.ok) couponOk = true;
        if (coupon && !q.ok && q.reason === 'coupon') q = await quote(db, p.key, m, null);
        if (q.ok) quotes[p.key].push({ ...q, months: m } as Quote & { months: number });
      }
    }
    // 0138: the store's own invitation link and what it brought
    const invite = (await db.query('SELECT public.store_referral_status() AS r')).rows[0]?.r as { ref_code: string; joined: number; rewarded: number } | null;
    return { sub: await getSubscription(db), plans, payments: await listPayments(db), quotes, couponOk, invite,
      value: await getValueReport(db), guarantee: await getGuarantee(db) };
  });
  const online = gatewayName() !== null && !!process.env.APP_BASE_URL;
  const left = daysLeft(sub.ends_at);

  return (
    <main className="shell">
      <header className="topbar">
        <div><h1>اشتراک</h1><div className="muted">وضعیت: {STATE_FA[sub.state]}</div></div>
        <div className="topbar-actions"><Link href="/settings" className="btn">تنظیمات</Link></div>
      </header>

      {pay && PAY_FA[pay] && <p className={`notice${PAY_FA[pay].bad ? ' danger-notice' : ''}`} role="status">{PAY_FA[pay].text}</p>}
      {pay === 'check' && a && (
        <p className="notice" role="status">درگاه هنوز جواب نداده است. <a href={`/billing/callback?Authority=${encodeURIComponent(a)}&Status=OK`}>دوباره بررسی کن</a></p>
      )}

      <section className="section" aria-labelledby="state-h">
        <div className="section-head"><h2 id="state-h">وضعیت</h2></div>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
          {sub.state === 'unmanaged' && <p style={{ margin: 0 }}>این فروشگاه را ارائه‌دهنده سرویس مستقیم مدیریت می‌کند و پرداخت از اینجا لازم نیست.</p>}
          {sub.state === 'trial' && <p style={{ margin: 0 }}>دوره رایگان تا {faDate(sub.ends_at!)} ({faInt(left)} روز دیگر). بعد از آن ۷ روز مهلت پرداخت دارید.</p>}
          {sub.state === 'active' && <p style={{ margin: 0 }}>اشتراک تا {faDate(sub.ends_at!)} ({faInt(left)} روز دیگر) فعال است. تمدید خودکار نیست؛ هر وقت بخواهید از پایین تمدید کنید، روزهای باقی‌مانده از دست نمی‌رود.</p>}
          {sub.state === 'grace' && <p className="notice danger-notice" style={{ margin: 0 }}>اشتراک تمام شده است. تا {faDate(sub.stops_at!)} همه‌چیز کار می‌کند؛ بعد از آن تحلیل شبانه و فرستادن پیام متوقف می‌شود (داده پاک نمی‌شود).</p>}
          {sub.state === 'expired' && <p className="notice danger-notice" style={{ margin: 0 }}>کارهای خودکار متوقف است: تحلیل تازه ساخته نمی‌شود و پیامی فرستاده نمی‌شود. داده‌ها سر جایش است و با پرداخت، از شب بعد دوباره همه‌چیز راه می‌افتد.</p>}
        </div></div>
      </section>

      {sub.state !== 'unmanaged' && (
        <section className="section" aria-labelledby="pay-h">
          <div className="section-head"><h2 id="pay-h">پرداخت</h2></div>
          {plans.length === 0 || Object.values(quotes).every((q) => q.length === 0) ? <p className="notice">قیمت اشتراک هنوز تعیین نشده است. با ارائه‌دهنده سرویس تماس بگیرید.</p>
            : !online ? <p className="notice">پرداخت آنلاین هنوز راه‌اندازی نشده است. با ارائه‌دهنده سرویس تماس بگیرید.</p>
            : plans.map((p) => (
              <div key={p.key} className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
                <strong>{p.name_fa}: ماهی {faInt(p.monthly_toman)} تومان</strong>
                <form method="get" className="inline-form" aria-label="کد تخفیف">
                  <input name="coupon" defaultValue={coupon ?? ''} placeholder="کد تخفیف (اگر دارید)" maxLength={20} dir="ltr" style={{ inlineSize: 200, flex: 'none' }} aria-label="کد تخفیف" />
                  <button type="submit" className="btn">اعمال</button>
                  {coupon && couponOk === false && <span className="badge danger">کد معتبر نیست</span>}
                  {coupon && couponOk && <span className="badge success">کد {coupon} اعمال شد</span>}
                </form>
                <div className="billing-options">
                  {(quotes[p.key] as (Quote & { months: number })[]).map((q) => (
                    <form key={q.months} action={billingStartAction} className="billing-option">
                      <input type="hidden" name="plan" value={p.key} />
                      <input type="hidden" name="months" value={q.months} />
                      <input type="hidden" name="key" value={randomUUID()} />
                      {q.coupon && <input type="hidden" name="coupon" value={q.coupon} />}
                      <div className="billing-months">{faInt(q.months)} ماه</div>
                      {q.amount_rial! < q.list_rial! && <div className="muted"><s>{faInt(q.list_rial! / 10)}</s> تومان</div>}
                      <div className="billing-price">{faInt(q.amount_rial! / 10)} تومان</div>
                      <div className="muted">{[q.duration_pct ? `${faInt(q.duration_pct)}٪ تخفیف مدت` : '', q.coupon_pct ? `${faInt(q.coupon_pct)}٪ کد تخفیف` : ''].filter(Boolean).join(' + ') || 'بدون تخفیف'}</div>
                      <button type="submit" className={`btn${q.months === 12 ? ' btn-primary' : ''}`}>پرداخت</button>
                    </form>
                  ))}
                </div>
                <p className="muted" style={{ margin: 0 }}>پرداخت با درگاه بانکی (زرین‌پال). مبلغ را سرور از روی قیمت و تخفیف‌ها حساب می‌کند. تمدید خودکار نیست.</p>
              </div></div>
            ))}
        </section>
      )}

      <section className="section" aria-labelledby="guarantee-h">
        <div className="section-head"><h2 id="guarantee-h">اپ خرجش را درآورد؟</h2></div>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <p style={{ margin: 0 }}>
            ۳۰ روز اخیر: {value.measured_30 > 0 ? <>سود اضافه اقدام‌های تأییدشده <strong>{faInt(value.profit_30)} تومان</strong></> : 'هنوز اقدامی سنجیده نشده'}؛
            ۹۰ روز اخیر: {faInt(value.profit_90)} تومان. اشتراک ماهانه: {value.price_month != null ? `${faInt(value.price_month)} تومان` : '—'}.
          </p>
          <GuaranteeText g={guarantee} />
          {guarantee.state === 'eligible' && (
            <form action={guaranteeAction}><button type="submit" className="btn btn-primary">گرفتن {faInt(guarantee.months ?? 0)} ماه رایگان</button></form>
          )}
        </div></div>
      </section>

      {invite && (
        <section className="section" aria-labelledby="invite-h">
          <div className="section-head"><h2 id="invite-h">فروشگاه بیاورید، یک ماه هدیه بگیرید</h2></div>
          <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            <p style={{ margin: 0 }}>
              این پیوند را برای یک فروشگاه دیگر بفرستید. وقتی آن فروشگاه ثبت‌نام کرد و اولین اشتراکش را پرداخت، به هر دو فروشگاه یک ماه رایگان اضافه می‌شود.
              پیوند «ساخته‌شده با …» پایین صفحه‌های عمومی شما (فاکتور دیجیتال، هدیه، پیش‌فروش) هم همین کار را می‌کند.
            </p>
            <p className="story-text" dir="ltr" style={{ textAlign: 'start' }}>{`${(process.env.APP_BASE_URL ?? '').replace(/\/$/, '')}/join?k=s&c=${invite.ref_code}`}</p>
            <p className="muted" style={{ margin: 0 }}>
              {invite.joined === 0 ? 'هنوز فروشگاهی از راه شما نیامده است.' : `${faInt(invite.joined)} فروشگاه از راه شما آمد؛ ${faInt(invite.rewarded)} نفرشان پرداخت کردند و ${faInt(invite.rewarded)} ماه هدیه گرفتید.`}
            </p>
          </div></div>
        </section>
      )}

      {payments.length > 0 && (
        <section className="section" aria-labelledby="hist-h">
          <div className="section-head"><h2 id="hist-h">پرداخت‌ها</h2></div>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th scope="col">تاریخ</th><th scope="col">مدت</th><th scope="col">مبلغ (تومان)</th><th scope="col">وضعیت</th><th scope="col">کد پیگیری</th></tr></thead>
            <tbody>{payments.map((p) => (
              <tr key={p.id}>
                <td>{faDate(p.paid_at ?? p.created_at)}</td><td>{faInt(p.months)} ماه</td><td>{faInt(p.amount_rial / 10)}</td>
                <td>{STATUS_FA[p.status]}</td><td><bdi dir="ltr">{p.ref_id ?? '—'}</bdi></td>
              </tr>
            ))}</tbody>
          </table></div></div>
        </section>
      )}
    </main>
  );
}

/** The guarantee in words (0139): its terms as the operator set them, and where this store stands. */
function GuaranteeText({ g }: { g: GuaranteeStatus }) {
  const terms = g.days ? `اگر در ${faInt(g.days)} روزِ پس از اولین پرداخت، با دست‌کم ${faInt(g.min_actions ?? 0)} اقدام تأییدشده، سود اضافه‌ای که اپ آورد کمتر از ${g.multiple && g.multiple !== 1 ? `${faInt(g.multiple)} برابر ` : ''}مبلغی باشد که در این مدت پرداخته‌اید، به همان تعداد ماه اشتراک رایگان می‌گیرید.` : '';
  const line: Record<GuaranteeStatus['state'], string> = {
    off: 'برای این اشتراک ضمانت بازگشت تعریف نشده است.',
    not_paid: `ضمانت بازگشت: ${terms} از اولین پرداخت شروع می‌شود.`,
    running: `ضمانت بازگشت فعال است تا ${g.window_end ? new Intl.DateTimeFormat('fa-IR-u-ca-persian', { dateStyle: 'medium' }).format(new Date(g.window_end)) : ''}: ${terms} تا الان: سود اضافه ${faInt(g.value ?? 0)} تومان از ${faInt(g.needed ?? 0)} تومان؛ ${faInt(g.actions ?? 0)} اقدام تأییدشده.`,
    met: `دوره ضمانت تمام شد و اپ ${faInt(g.value ?? 0)} تومان سود اضافه آورد؛ بیشتر از ${faInt(g.needed ?? 0)} تومانی که پرداختید.`,
    eligible: `دوره ضمانت تمام شد: سود اضافه ${faInt(g.value ?? 0)} تومان بود و کمتر از ${faInt(g.needed ?? 0)} تومان. طبق ضمانت، ${faInt(g.months ?? 0)} ماه رایگان به اشتراک شما اضافه می‌شود.`,
    too_few_actions: `دوره ضمانت تمام شد، اما فقط ${faInt(g.actions ?? 0)} اقدام تأیید شد (حداقل ${faInt(g.min_actions ?? 0)}). ضمانت برای فروشگاهی است که از پیشنهادهای اپ استفاده کرده باشد.`,
    claimed: `ضمانت استفاده شد: ${faInt(g.claimed_months ?? 0)} ماه رایگان به اشتراک شما اضافه شد.`,
    expired: 'مهلت درخواست ضمانت (۳۰ روز پس از پایان دوره) گذشته است.',
  };
  return <p className="muted" style={{ margin: 0 }}>{line[g.state]}</p>;
}
