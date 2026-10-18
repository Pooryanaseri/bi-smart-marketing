import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faDec, faInt, faTomanCompact } from '@/lib/format';
import { getBudgetStatus, getMarketingSettings } from '@/modules/settings';
import { budgetAction, deliverySettingsAction, ownerNotifyAction } from '../actions';

export const dynamic = 'force-dynamic';

const time = (t: string) => t.slice(0, 5).replace(/\d/g, (d) => '۰۱۲۳۴۵۶۷۸۹'[Number(d)]);

/** Marketing settings: how and when messages go out. Every change is audited. */
export default async function SettingsPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const { s, b } = await withTenant(claims, async (db) => ({ s: await getMarketingSettings(db), b: await getBudgetStatus(db) }));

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
                <label><input type="checkbox" name="enabled" defaultChecked={s.owner_notify_enabled} disabled={!owner} /> هر صبح اگر تصمیمی منتظر است، پیامک بده</label>
                <label htmlFor="phone">شماره همراه مالک</label>
                <input id="phone" name="phone" inputMode="tel" dir="ltr" defaultValue={s.owner_notify_phone ?? ''} disabled={!owner} placeholder="09121234567" />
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
        </>
      )}
    </main>
  );
}
