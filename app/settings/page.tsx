import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faDec, faInt, faTomanCompact } from '@/lib/format';
import { shopWebhookSecret } from '@/lib/shop-webhook.mjs';
import { getBudgetStatus, getCostSettings, getMarketingSettings, listShopIntegrations, type ShopIntegration } from '@/modules/settings';
import { budgetAction, costSettingsAction, createShopAction, deliverySettingsAction, ownerNotifyAction, shopIntegrationAction } from '../actions';

export const dynamic = 'force-dynamic';

const time = (t: string) => t.slice(0, 5).replace(/\d/g, (d) => '۰۱۲۳۴۵۶۷۸۹'[Number(d)]);

/** Marketing settings: how and when messages go out. Every change is audited. */
const COST_ERR: Record<string, string> = {
  ship: 'هزینه ارسال باید عدد نامنفی (تومان) باشد؛ برای «وارد نشده» خالی بگذارید.',
  fee: 'کارمزد درگاه باید درصدی از ۰ تا ۲۰ باشد؛ برای «وارد نشده» خالی بگذارید.',
  cod: 'کارمزد پرداخت در محل باید عدد نامنفی (تومان) باشد؛ برای «وارد نشده» خالی بگذارید.',
  ret: 'هزینه مرجوعی باید عدد نامنفی (تومان) باشد؛ برای «وارد نشده» خالی بگذارید.',
  hold: 'هزینه نگهداری موجودی باید درصدی از ۰ تا ۲۰ در ماه باشد؛ برای «وارد نشده» خالی بگذارید.',
};

export default async function SettingsPage({ searchParams }: { searchParams: Promise<{ cost_err?: string }> }) {
  const claims = await getSessionClaims();
  const costErr = COST_ERR[(await searchParams).cost_err ?? ''] ?? null;
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const { s, b, shops, cost } = await withTenant(claims, async (db) => ({
    s: await getMarketingSettings(db), b: await getBudgetStatus(db), cost: await getCostSettings(db), shops: owner ? await listShopIntegrations(db) : [] as ShopIntegration[],
  }));
  const master = process.env.SHOP_WEBHOOK_MASTER_KEY;
  const webhooksOn = process.env.SHOP_WEBHOOKS_ENABLED === 'true' && !!master && master.length >= 32;
  const base = (process.env.APP_BASE_URL ?? '').replace(/\/$/, '');

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>تنظیمات بازاریابی</h1>
          <div className="muted">زمان ارسال، استراحت مشتری و گروه کنترل · هر تغییر در سابقه ممیزی ثبت می‌شود</div>
        </div>
        <div className="topbar-actions"><Link href="/uplift" className="btn">اثر کمپین‌ها</Link><Link href="/" className="btn">داشبورد</Link></div>
      </header>

      {!s ? <p className="notice">تنظیمات پیام‌رسانی برای این فروشگاه ساخته نشده است.</p> : (
        <>
          <section className="section" aria-labelledby="now-h">
            <div className="section-head"><h2 id="now-h">وضعیت فعلی</h2></div>
            <div className="chips">
              <span>ارسال پیام: {s.messaging_enabled ? 'روشن' : 'خاموش (کلید قطع اضطراری)'}</span>
              <span>سقف روزانه هر مشتری: {faInt(s.daily_message_cap)} پیام</span>
              <span>ساعت سکوت: {time(s.quiet_hours_start)} تا {time(s.quiet_hours_end)}</span>
              <span>گروه کنترل سراسری: {s.global_holdout_pct > 0 ? `${faDec(s.global_holdout_pct)}٪ از ${s.global_holdout_since ? faDate(s.global_holdout_since.slice(0, 10)) : '—'}` : 'خاموش'} (<Link href="/uplift#hold-h">تنظیم</Link>)</span>
            </div>
          </section>

          <section className="section" aria-labelledby="notify-h">
            <div className="section-head"><h2 id="notify-h">اعلان تصمیم‌ها به مالک</h2><span className="muted">{s.owner_notify_enabled ? 'روشن' : 'خاموش'}</span></div>
            <div className="card"><div className="card-body">
              <form action={ownerNotifyAction} className="inline-form">
                <label><input type="checkbox" name="enabled" defaultChecked={s.owner_notify_enabled} disabled={!owner} /> هر صبح اگر تصمیمی منتظر است، و همان موقع اگر مشکلی در سامانه پیش آمد، پیامک بده</label>
                <label htmlFor="phone">شماره همراه مالک</label>
                <input id="phone" name="phone" inputMode="tel" dir="ltr" defaultValue={owner ? s.owner_notify_phone ?? '' : ''} disabled={!owner} placeholder="09121234567" />
                {owner && <button type="submit" className="btn">ذخیره</button>}
              </form>
              <p className="muted" style={{ marginBlockEnd: 0 }}>پیامک فقط شمار موارد و پیوند صفحه «امروز چه کنم؟» را دارد و هیچ اطلاعاتی از مشتریان در آن نیست؛ روزی یک بار. تأیید از گوشی در همان صفحه انجام می‌شود.</p>
            </div></div>
          </section>

          <section className="section" aria-labelledby="budget-h">
            <div className="section-head"><h2 id="budget-h">بودجه ماهانه بازاریابی</h2>
              <span className="muted">{b?.budget == null ? 'بدون سقف' : `${faTomanCompact(b.remaining)} مانده از ${faTomanCompact(b.budget)}`}</span></div>
            <div className="card"><div className="card-body">
              {b && <p style={{ marginBlockStart: 0 }}>خرج این ماه: {faTomanCompact(b.spent)} (پیام {faTomanCompact(b.spent_messages)}، شارژ کیف پول {faTomanCompact(b.spent_wallet_credit)})</p>}
              <form action={budgetAction} className="inline-form">
                <label htmlFor="budget">سقف ماهانه (تومان؛ خالی = بدون سقف)</label>
                <input id="budget" name="budget" inputMode="numeric" defaultValue={s.monthly_marketing_budget == null ? '' : String(s.monthly_marketing_budget)} disabled={!owner} />
                {owner && <button type="submit" className="btn">ذخیره</button>}
              </form>
              <p className="muted" style={{ marginBlockEnd: 0 }}>با سقف بودجه، پیشنهادهای تأییدشده به ترتیب «سود خالص افزایشی مورد انتظار به ازای هر تومان هزینه» اجرا می‌شوند تا بودجه تمام شود؛ بقیه تأییدشده می‌مانند و در اجرای بعدی یا ماه بعد بررسی می‌شوند. هزینه = پیام + شارژ کیف پول یا تخفیف.</p>
            </div></div>
          </section>

          <section className="section" aria-labelledby="cost-h">
            <div className="section-head"><h2 id="cost-h">هزینه خدمت‌رسانی به مشتری</h2>
              <span className="muted">{faInt([cost.ship_cost_per_order, cost.payment_fee_pct, cost.cod_fee_per_order, cost.return_cost_per_order, cost.holding_cost_pct_month].filter((x) => x != null).length)} از ۵ هزینه وارد شده</span></div>
            <div className="card"><div className="card-body">
              {costErr && <p className="notice danger-notice" role="alert">{costErr}</p>}
              <form action={costSettingsAction} style={{ display: 'grid', gap: 12, maxInlineSize: 520 }}>
                {([
                  ['ship', 'هزینه ارسال هر سفارش که به پیک یا پست می‌پردازید (تومان)', cost.ship_cost_per_order],
                  ['fee', 'کارمزد درگاه پرداخت (درصد از مبلغ پرداخت آنلاین)', cost.payment_fee_pct],
                  ['cod', 'کارمزد هر سفارش پرداخت در محل (تومان)', cost.cod_fee_per_order],
                  ['ret', 'هزینه هر سفارش مرجوعی: ارسال برگشت و رسیدگی (تومان)', cost.return_cost_per_order],
                  ['hold', 'هزینه نگهداری موجودی در ماه: سرمایه خوابیده، انبار، کهنگی (درصد از بهای تمام‌شده)', cost.holding_cost_pct_month],
                ] as const).map(([name, label, value]) => (
                  <label key={name} style={{ display: 'grid', gap: 4 }}>{label}
                    <input name={name} inputMode="decimal" defaultValue={value == null ? '' : String(value)} placeholder="وارد نشده" disabled={!owner} />
                  </label>
                ))}
                {owner && <div><button type="submit" className="btn">ذخیره</button></div>}
              </form>
              <p className="muted" style={{ marginBlockEnd: 0 }}>
                سود واقعی هر مشتری = سود خالص فاکتورها + هزینه ارسال دریافتی − هزینه ارسال پرداختی − کارمزدها − هزینه مرجوعی‌ها − هزینه پیام‌ها.
                هزینه‌ای که وارد نشده صفر حساب می‌شود و در جزئیات هر مشتری «وارد نشده» نوشته می‌شود. CLV با همین سود واقعی حساب می‌شود
                و مشتری تکراری که با این هزینه‌ها زیان‌ده است در کمپین‌های تخفیف، هدیه یا اعتبار کیف پول شرکت داده نمی‌شود.
                کارمزد درگاه فقط برای فاکتورهایی حساب می‌شود که روش پرداختشان «آنلاین» ثبت شده است.
                هزینه نگهداری موجودی در برنامه تخفیف پله‌ای کالاهای راکد (<Link href="/pricing">قیمت و تخفیف</Link>) به کار می‌رود.
              </p>
            </div></div>
          </section>

          <section className="section" aria-labelledby="delivery-h">
            <div className="section-head"><h2 id="delivery-h">زمان ارسال و استراحت مشتری</h2></div>
            <div className="card"><div className="card-body">
              <form action={deliverySettingsAction} style={{ display: 'grid', gap: 12 }}>
                <label className="inline-form">
                  <input type="checkbox" name="sendTime" defaultChecked={s.send_time_optimization} disabled={!owner} />
                  ارسال در ساعت معمول خرید هر مشتری
                </label>
                <p className="muted" style={{ margin: 0 }}>اگر مشتری دست‌کم ۳ خرید دارد، پیام در پرتکرارترین ساعت خریدش (حداکثر ۲۴ ساعت بعد، هرگز در ساعت سکوت) فرستاده می‌شود؛ وگرنه همان لحظه. گروه کنترل تغییری نمی‌کند، پس سنجش اثر درست می‌ماند.</p>
                <div className="inline-form">
                  <label htmlFor="fatigueMax">استراحت پس از چند پیام بی‌پاسخ پشت‌سرهم (۰ = خاموش)</label>
                  <input id="fatigueMax" name="fatigueMax" inputMode="numeric" defaultValue={String(s.fatigue_max_unanswered)} disabled={!owner} />
                  <label htmlFor="cooldownDays">مدت استراحت (روز)</label>
                  <input id="cooldownDays" name="cooldownDays" inputMode="numeric" defaultValue={String(s.fatigue_cooldown_days)} disabled={!owner} />
                </div>
                <p className="muted" style={{ margin: 0 }}>پیام «بی‌پاسخ» یعنی پیامی که تا ۷ روز بعدش خرید معتبری نبوده است. مشتری خسته تا پایان استراحت در هیچ کمپین و پیشنهادی قرار نمی‌گیرد؛ این کار جلوی لغو اشتراک و شکایت را می‌گیرد.</p>
                {owner ? <div><button type="submit" className="btn btn-primary">ذخیره</button></div> : <p className="muted">فقط مالک فروشگاه می‌تواند این تنظیمات را تغییر دهد.</p>}
              </form>
            </div></div>
          </section>

          {owner && (
          <section className="section" aria-labelledby="shop-h">
            <div className="section-head"><h2 id="shop-h">اتصال فروشگاه اینترنتی</h2>
              <span className="muted">{webhooksOn ? 'دریافت سفارش روی سرور فعال است' : 'دریافت سفارش روی سرور خاموش است'}</span></div>
            <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
              <p className="muted" style={{ margin: 0 }}>
                سفارش‌های فروشگاه (ووکامرس یا هر سامانه‌ای که JSON امضاشده بفرستد) خودکار وارد می‌شوند؛ همان بررسی‌های ورود فایل روی آن‌ها انجام می‌شود.
                مشتری جدید بدون رضایت پیامک ثبت می‌شود (لغو اشتراک از فروشگاه اعمال می‌شود). سفارش قدیمی‌تر هرگز روی نسخه تازه‌تر نمی‌نشیند. کالایی که کد آن (SKU) اینجا تعریف نشده باشد، سفارشش رد و در «ورود داده» گزارش می‌شود.
              </p>
              {!webhooksOn && <p className="notice" style={{ margin: 0 }}>کلید اصلی و کلید روشن/خاموش سراسری روی سرور تنظیم نشده‌اند؛ تا آن زمان هیچ سفارشی پذیرفته نمی‌شود.</p>}
              {shops.length === 0 ? <p className="muted" style={{ margin: 0 }}>هنوز اتصالی ساخته نشده است.</p> : (
                <ul className="today-list">
                  {shops.map((c) => (
                    <li key={c.id} style={{ display: 'grid', gap: 6, minWidth: 0 }}>
                      <div><b>{c.name}</b> · {c.kind === 'woocommerce' ? 'ووکامرس' : 'عمومی (JSON)'} · {c.enabled ? 'روشن' : 'خاموش'}</div>
                      <div className="muted">
                        دریافت‌شده: {faInt(c.events_received)} · واردشده: {faInt(c.processed)} · منتظر نهایی شدن سفارش: {faInt(c.skipped)}
                        {' '}· در صف: {faInt(c.queued)} · خطا: {faInt(c.failed)} · ردیف‌های ردشده: {faInt(c.rejected_rows)}
                        {c.last_event_at && <> · آخرین سفارش: {faDate(c.last_event_at)}</>}
                      </div>
                      {c.last_error && <div className="notice">آخرین خطا: {c.last_error}</div>}
                      {webhooksOn && (
                        <details>
                          <summary>نشانی و کلید امضا</summary>
                          <div style={{ display: 'grid', gap: 4, direction: 'ltr', textAlign: 'left', minWidth: 0 }}>
                            <code style={{ wordBreak: 'break-all' }}>{base}/api/webhooks/shop/{c.id}</code>
                            <code style={{ wordBreak: 'break-all' }}>{shopWebhookSecret(master, c.id, c.secret_version)}</code>
                          </div>
                          <p className="muted">{c.kind === 'woocommerce'
                            ? 'در ووکامرس: تنظیمات ← پیشرفته ← وب‌هوک‌ها؛ موضوع «سفارش به‌روزرسانی شد»، نشانی و کلید بالا را وارد کنید.'
                            : 'سرصفحه X-Signature برابر sha256= و HMAC-SHA256 بدنه با این کلید (hex)؛ X-Delivery-Id یکتا برای هر ارسال؛ فیلد sent_at (زمان ارسال) در بدنه.'}</p>
                        </details>
                      )}
                      <div className="inline-form">
                        <form action={shopIntegrationAction}><input type="hidden" name="id" value={c.id} />
                          <input type="hidden" name="op" value={c.enabled ? 'disable' : 'enable'} />
                          <button className="btn" type="submit">{c.enabled ? 'خاموش کن' : 'روشن کن'}</button></form>
                        <form action={shopIntegrationAction}><input type="hidden" name="id" value={c.id} />
                          <input type="hidden" name="op" value="rotate" />
                          <button className="btn" type="submit">کلید تازه (کلید قبلی فوراً باطل می‌شود)</button></form>
                      </div>
                    </li>
                  ))}
                </ul>
              )}
              <form action={createShopAction} className="inline-form">
                <label>نوع <select name="kind" defaultValue="woocommerce"><option value="woocommerce">ووکامرس</option><option value="generic">عمومی (JSON)</option></select></label>
                <label>نام <input name="name" required minLength={2} maxLength={60} placeholder="فروشگاه سایت" /></label>
                <button className="btn" type="submit">ساخت اتصال (خاموش)</button>
              </form>
            </div></div>
          </section>
          )}
        </>
      )}
    </main>
  );
}
