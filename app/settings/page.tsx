import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faDec, faInt } from '@/lib/format';
import { getMarketingSettings } from '@/modules/settings';
import { deliverySettingsAction } from '../actions';

export const dynamic = 'force-dynamic';

const time = (t: string) => t.slice(0, 5).replace(/\d/g, (d) => '۰۱۲۳۴۵۶۷۸۹'[Number(d)]);

/** Marketing settings: how and when messages go out. Every change is audited. */
export default async function SettingsPage() {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const s = await withTenant(claims, (db) => getMarketingSettings(db));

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
              <span>ارسال پیام: {s.messaging_enabled ? 'روشن' : 'خاموش (Kill Switch)'}</span>
              <span>سقف روزانه هر مشتری: {faInt(s.daily_message_cap)} پیام</span>
              <span>ساعت سکوت: {time(s.quiet_hours_start)} تا {time(s.quiet_hours_end)}</span>
              <span>گروه کنترل سراسری: {s.global_holdout_pct > 0 ? `${faDec(s.global_holdout_pct)}٪ از ${s.global_holdout_since ? faDate(s.global_holdout_since.slice(0, 10)) : '—'}` : 'خاموش'} (<Link href="/uplift#hold-h">تنظیم</Link>)</span>
            </div>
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
