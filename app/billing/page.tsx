import { BRAND } from '@/lib/brand.mjs';
import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { daysLeft, FEE_STATUS_FA, feeWhyText, gatewayName, MONTHS, recommendTier, sizeText, SUPPORT_FA, successTermsText } from '@/lib/billing.mjs';
import { analyticsAsOf } from '@/lib/as-of';
import { getSubscription, goalGuaranteeMonths, listPayments, listPlans, quote, settleFees, settleGoalGuarantee, STATE_FA, tierSignals, type Quote } from '@/modules/billing';
import { billingStartAction, feePayAction } from '../actions';

export const dynamic = 'force-dynamic';

const PAY_FA: Record<string, { text: string; bad?: boolean }> = {
  paid: { text: 'پرداخت تأیید شد. وضعیت دوره را در همین صفحه ببینید.' },
  fee_paid: { text: 'سهم موفقیت پرداخت شد. ممنون؛ دوره بعد را می‌توانید از همین صفحه بخرید.' },
  failed: { text: 'پرداخت انجام نشد. اگر مبلغی از حساب شما کم شده، درگاه آن را برمی‌گرداند.', bad: true },
  unknown: { text: 'این پرداخت پیدا نشد.', bad: true },
};
const STATUS_FA = { pending: 'نیمه‌کاره', paid: 'پرداخت‌شده', failed: 'ناموفق' } as const;

/**
 * The subscription (0116): where the store stands, and paying for 3, 6 or 12 months. 0178: tiers with or without
 * support, a fixed part and a success fee settled after the goal period, with its evidence. Owner only.
 */
export default async function BillingPage({ searchParams }: { searchParams: Promise<{ pay?: string; a?: string; coupon?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  if (claims.seller_role !== 'owner') redirect('/');
  const { pay, a, coupon: rawCoupon } = await searchParams;
  const coupon = rawCoupon && /^[A-Za-z0-9]{4,20}$/.test(rawCoupon.trim()) ? rawCoupon.trim().toUpperCase() : null;
  const { sub, plans, payments, quotes, couponOk, invite, fees, advice, gg, ggMonths } = await withTenant(claims, async (db) => {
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
    // 0178: ended terms settled now (idempotent; the nightly job does the same)
    const fees = await settleFees(db, analyticsAsOf());
    // the recommended tier: from what the store needs help with, never from what it can pay (only when tiers are on sale)
    const size = Object.values(quotes).flat().find((q) => q.size)?.size ?? null;
    const advice = plans.some((p) => p.floor_monthly_toman != null) ? recommendTier(await tierSignals(db, size?.band ?? null)) : null;
    // 0190: the goal guarantee — ended committed goals judged now if due (idempotent; the nightly job does the same)
    const gg = await settleGoalGuarantee(db, analyticsAsOf());
    return { sub: await getSubscription(db), plans, payments: await listPayments(db), quotes, couponOk, invite, fees, advice, gg, ggMonths: await goalGuaranteeMonths(db) };
  });
  const online = gatewayName() !== null && !!process.env.APP_BASE_URL;
  // 0180: the store's size band, as the server priced it (the same for every tier)
  const sizeLine = sizeText(Object.values(quotes).flat().find((q) => q.size)?.size);
  const left = daysLeft(sub.ends_at);

  return (
    <main className="shell">
      <header className="topbar">
        <div><h1>اشتراک</h1><div className="muted">وضعیت: {STATE_FA[sub.state]}</div></div>
        <div className="topbar-actions"><Link href="/service-review" className="btn">گزارش دوره و اولین خروجی</Link><Link href="/settings" className="btn">تنظیمات</Link></div>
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
            : <>{!online && <p className="notice">پرداخت آنلاین هنوز راه‌اندازی نشده است. سطح‌ها و قیمت‌ها را ببینید؛ برای پرداخت با ارائه‌دهنده سرویس تماس بگیرید.</p>}
            {advice && (() => {
              const recommended = advice.tier === 'support' && quotes.assisted_quarter?.length ? 'assisted_quarter' : advice.tier;
              const p = plans.find((x) => x.key === recommended);
              const q3 = p ? (quotes[p.key] as (Quote & { months: number })[]).find((q) => q.months === 3) : undefined;
              return p ? (
                <div className="card" aria-labelledby="advice-h"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
                  <strong id="advice-h">سطح پیشنهادی برای فروشگاه شما: {p.name_fa} ({SUPPORT_FA[p.support].title}){q3 ? ` — سه‌ماهه ${faInt(q3.amount_rial! / 10)} تومان` : ''}</strong>
                  <ul style={{ margin: 0, paddingInlineStart: 20 }}>{advice.why.map((t) => <li key={t}>{t}</li>)}</ul>
                  <p className="muted" style={{ margin: 0 }}>این فقط پیشنهاد است و از روی نیاز فروشگاه به کمک، نه توان پرداخت، ساخته شده؛ هر سطحی را می‌توانید انتخاب کنید و مبلغ نهایی هر گزینه را پیش از پرداخت می‌بینید.</p>
                </div></div>
              ) : null;
            })()}
            {sizeLine && (
              <p className="notice" style={{ margin: 0 }}>
                {sizeLine} قیمت سطح‌های وابسته به اندازه با همین اندازه حساب شده و برای کل دوره ثابت است؛ آخر دوره حسابی نمی‌شود و فقط تمدید بعدی با اندازه آن روز قیمت می‌خورد.
              </p>
            )}
            {plans.filter(p => quotes[p.key]?.length).map((p) => (
              <div key={p.key} className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
                <strong>{p.name_fa}{p.floor_monthly_toman != null ? ` (${SUPPORT_FA[p.support].title})` : ''}{p.key !== 'assisted_quarter' && p.floor_monthly_toman == null && `: ماهی ${faInt(p.monthly_toman)} تومان`}</strong>
                {p.floor_monthly_toman != null && <ul style={{ margin: 0, paddingInlineStart: 20 }}>{SUPPORT_FA[p.support].includes.map((t) => <li key={t}>{t}</li>)}</ul>}
                {p.key === 'assisted_quarter' && <div>
                  <p>سه ماه همکاری با پشتیبان. برای بازبینی هفتگی، فایل فروش یا خروجی حسابداری را تحویل می‌دهید. دسترسی ورود اطلاعات را مالک در بخش تیم تعیین می‌کند.</p>
                  <p>اولین تحویل با سابقه کافی، فهرست مشتریان قابل پیگیری و دلیل انتخاب است. با سابقه ناقص، ابتدا گزارش کیفیت داده و مسیر ثبت فروش را می‌گیرید.</p>
                  <p>ورود دستی از روی دفتر یا عکس جزو قیمت ثابت بسته نیست؛ حجم و هزینه این کار با توافق جداگانه تعیین می‌شود. در پایان دوره، کارهای ثبت‌شده و نتیجه قابل‌اندازه‌گیری در گزارش دوره دیده می‌شود.</p>
                </div>}
                {p.success_rate_pct != null && <p className="muted" style={{ margin: 0 }}>{successTermsText(p)}</p>}
                {p.key !== 'assisted_quarter' && <form method="get" className="inline-form" aria-label="کد تخفیف">
                  <input name="coupon" defaultValue={coupon ?? ''} placeholder="کد تخفیف (اگر دارید)" maxLength={20} dir="ltr" style={{ inlineSize: 200, flex: 'none' }} aria-label="کد تخفیف" />
                  <button type="submit" className="btn">اعمال</button>
                  {coupon && couponOk === false && <span className="badge danger">کد معتبر نیست</span>}
                  {coupon && couponOk && <span className="badge success">کد {coupon} اعمال شد</span>}
                </form>}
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
                      {p.support !== 'none' && <span className="muted">شروع دوره با فعال‌سازی پشتیبان پس از پرداخت</span>}
                      {online && <button type="submit" className={`btn${q.months === 12 ? ' btn-primary' : ''}`}>پرداخت</button>}
                    </form>
                  ))}
                </div>
                <p className="muted" style={{ margin: 0 }}>پرداخت با درگاه بانکی (زرین‌پال). مبلغ را سرور از روی قیمت و تخفیف‌ها حساب می‌کند. تمدید خودکار نیست.</p>
              </div></div>
            ))}</>}
        </section>
      )}

      {ggMonths > 0 && (
        <section className="section" aria-labelledby="gg-h">
          <div className="section-head"><h2 id="gg-h">ضمانت هدف تعهدی</h2></div>
          <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            <p style={{ margin: 0 }}>
              اگر سود خالص یک دوره به «هدف تعهدی» اپ نرسد و همه تصمیم‌های آن دوره (کمپین، پیشنهاد، بسته) را ظرف ۳ روز گرفته باشید،
              {' '}{faInt(ggMonths)} ماه اشتراک هدیه می‌گیرید. ۷ روز بعد از پایان دوره و فقط از فاکتورهای معتبر سنجیده می‌شود.
            </p>
            {gg.length > 0 && <ul style={{ margin: 0, paddingInlineStart: 20 }}>{gg.map((g) => (
              <li key={g.id}>
                {faDate(g.evidence.period[0])} تا {faDate(g.evidence.period[1])}: سود {faInt(g.actual)} از تعهد {faInt(g.committed)} تومان —{' '}
                {g.status === 'reached' ? 'رسید' : g.status === 'granted' ? `نرسید؛ ${faInt(g.months)} ماه هدیه داده شد` : g.status === 'noted' ? 'نرسید؛ ثبت شد'
                  : g.evidence.decisions_late > 0 ? `نرسید؛ ${faInt(g.evidence.decisions_late)} تصمیم بیش از ۳ روز منتظر ماند، پس هدیه‌ای نیست` : 'نرسید؛ ضمانت خاموش بود'}
              </li>
            ))}</ul>}
          </div></div>
        </section>
      )}

      {fees.length > 0 && (
        <section className="section" aria-labelledby="fee-h">
          <div className="section-head"><h2 id="fee-h">سهم موفقیت</h2></div>
          <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
            <p className="muted" style={{ margin: 0 }}>
              بعد از هر دوره، ۷ روز صبر می‌شود تا مرجوعی‌ها بنشیند؛ بعد فقط از فاکتورهای معتبر حساب می‌شود و دیگر تغییر نمی‌کند.
              هدف این حساب، پیشنهاد خود آپ در روز تعیین هدف است، نه عددی که شما نوشتید؛ پس آپ با پایین آوردن هدف سودی نمی‌برد.
            </p>
            {fees.map((f) => (
              <div key={f.id} className="card"><div className="card-body" style={{ display: 'grid', gap: 6 }}>
                <div className="inline-form">
                  <strong>{f.period_start ? `${faDate(f.period_start)} تا ${faDate(f.period_end!)}` : `دوره ${faInt(f.months)} ماهه`}</strong>
                  <span className={`badge ${f.status === 'due' ? 'warning' : f.status === 'paid' ? 'success' : 'neutral'}`}>{FEE_STATUS_FA[f.status]}</span>
                  {f.fee_toman > 0 && <span>{faInt(f.fee_toman)} تومان</span>}
                </div>
                <p style={{ margin: 0 }}>{feeWhyText(f)}</p>
                {f.status === 'waived' && f.waive_reason && <p className="muted" style={{ margin: 0 }}>دلیل بخشیدن: {f.waive_reason}</p>}
                {f.status === 'due' && online && (
                  <form action={feePayAction} className="inline-form">
                    <input type="hidden" name="fee" value={f.id} />
                    <input type="hidden" name="key" value={randomUUID()} />
                    <button type="submit" className="btn btn-primary">پرداخت سهم موفقیت</button>
                    <span className="muted">تا پرداخت نشود، دوره بعد فروخته نمی‌شود. اگر عددی به نظرتان درست نیست، پیش از پرداخت با پشتیبان تماس بگیرید.</span>
                  </form>
                )}
              </div></div>
            ))}
          </div></div>
        </section>
      )}

      {invite && (
        <section className="section" aria-labelledby="invite-h">
          <div className="section-head"><h2 id="invite-h">فروشگاه بیاورید، یک ماه هدیه بگیرید</h2></div>
          <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            <p style={{ margin: 0 }}>
              این پیوند را برای یک فروشگاه دیگر بفرستید. وقتی آن فروشگاه ثبت‌نام کرد و اولین اشتراکش را پرداخت، به هر دو فروشگاه یک ماه رایگان اضافه می‌شود.
              پیوند «ساخته‌شده با …» پایین صفحه‌های عمومی شما (فاکتور دیجیتال، هدیه، پیش‌فروش) هم همین کار را می‌کند.
            </p>
            <p className="story-text" dir="ltr" style={{ textAlign: 'start' }}>{`${(process.env.APP_BASE_URL ?? '').replace(/\/$/, '')}/join?k=s&c=${invite.ref_code}`}</p>
            {/* 0197: a message ready to send (plain facts, no deadline) */}
            <p className="muted" style={{ margin: 0 }}>پیام آماده برای فرستادن:</p>
            <p className="story-text" style={{ margin: 0 }}>
              {`سلام، من برای فروشگاهم از «${BRAND.name}» استفاده می‌کنم: هر روز می‌گوید کدام مشتری دارد می‌رود، کدام کالا سود نمی‌دهد و برای رسیدن به هدف سود چه کار کنم. ۱۴ روز رایگان است. اگر با این پیوند ثبت‌نام کنی و بعد اشتراک بگیری، به هر دوی ما یک ماه رایگان اضافه می‌شود: ${(process.env.APP_BASE_URL ?? '').replace(/\/$/, '')}/join?k=s&c=${invite.ref_code}`}
            </p>
            <p className="muted" style={{ margin: 0 }}>
              اگر هدف سودی را رساندید، صفحه «کارنامه موفقیت» آن (در «هدف سود»، بخش کارنامه) هم همین کار را می‌کند.
            </p>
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
            <thead><tr><th scope="col">تاریخ</th><th scope="col">بابت</th><th scope="col">مبلغ (تومان)</th><th scope="col">وضعیت</th><th scope="col">کد پیگیری</th></tr></thead>
            <tbody>{payments.map((p) => (
              <tr key={p.id}>
                <td>{faDate(p.paid_at ?? p.created_at)}</td><td>{p.kind === 'success_fee' ? 'سهم موفقیت' : `${faInt(p.months)} ماه`}</td><td>{faInt(p.amount_rial / 10)}</td>
                <td>{STATUS_FA[p.status]}</td><td><bdi dir="ltr">{p.ref_id ?? '—'}</bdi></td>
              </tr>
            ))}</tbody>
          </table></div></div>
        </section>
      )}
    </main>
  );
}
