import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faInt, faPct, faTomanCompact } from '@/lib/format';
import { FilterLink } from '../filter-link';

export const dynamic = 'force-dynamic';

const DAYS = [7, 30, 90];

interface Report {
  checkouts: number; value: number; open: number; recovered: number; recovered_value: number; expired: number; payment_failed: number;
  reminded: number; reminded_recovered: number; held_out: number; held_out_recovered: number;
}

/** Checkouts customers started and did not pay, and what the reminder did (migration 0086). */
export default async function CartsPage({ searchParams }: { searchParams: Promise<{ days?: string }> }) {
  const claims = await getSessionClaims('/carts');
  if (!claims) redirect('/');
  const sp = await searchParams;
  const days = DAYS.includes(Number(sp.days)) ? Number(sp.days) : 30;
  const asOf = analyticsAsOf();
  const r = await withTenant(claims, async (db) =>
    (await db.query('SELECT public.abandoned_checkout_report($1::date, $2) AS r', [asOf, days])).rows[0].r as Report);
  const rate = (x: number, n: number) => (n > 0 ? faPct(x / n) : '—');

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>سبدهای نیمه‌کاره</h1>
          <div className="muted">سفارش‌هایی که در {faInt(days)} روز تا {faDate(asOf)} شروع شد و پرداخت نشد</div>
        </div>
        <div className="topbar-actions">
          <nav className="seg-control" aria-label="بازه">
            {DAYS.map((d) => (
              <FilterLink key={d} href={`/carts?days=${d}`} className={`btn${d === days ? ' btn-primary' : ''}`} aria-current={d === days ? 'page' : undefined}>{faInt(d)} روز</FilterLink>
            ))}
          </nav>
          <Link href="/settings" className="btn">اتصال فروشگاه</Link>
        </div>
      </header>

      <section className="section" aria-labelledby="sum-h">
        <div className="section-head"><h2 id="sum-h">خلاصه</h2></div>
        <div className="card"><div className="card-body">
          {r.checkouts === 0 ? (
            <p className="muted" style={{ marginBlock: 0 }}>
              در این بازه سبد نیمه‌کاره‌ای ثبت نشده است. سبدها از اتصال فروشگاه می‌آیند: سفارش ووکامرس «در انتظار پرداخت» یا «ناموفق»، یا
              بخش checkouts اتصال عمومی (<Link href="/settings">تنظیمات</Link>).
            </p>
          ) : (
            <ul style={{ marginBlock: 0 }}>
              <li>سبد شروع‌شده و پرداخت‌نشده: {faInt(r.checkouts)} به ارزش {faTomanCompact(r.value)}{r.payment_failed > 0 && ` (${faInt(r.payment_failed)} با پرداخت ناموفق)`}</li>
              <li>بعداً خرید کردند (تا ۷ روز): {faInt(r.recovered)} ({rate(r.recovered, r.checkouts)}) به ارزش {faTomanCompact(r.recovered_value)}</li>
              <li>هنوز باز: {faInt(r.open)} · بسته‌شده بدون خرید: {faInt(r.expired)}</li>
            </ul>
          )}
        </div></div>
      </section>

      <section className="section" aria-labelledby="eff-h">
        <div className="section-head"><h2 id="eff-h">اثر یادآوری</h2></div>
        <div className="card"><div className="card-body">
          <p style={{ marginBlock: 0 }}>
            با یادآوری: {faInt(r.reminded_recovered)} از {faInt(r.reminded)} خرید کردند ({rate(r.reminded_recovered, r.reminded)}) ·
            گروه مقایسه (بدون پیام): {faInt(r.held_out_recovered)} از {faInt(r.held_out)} ({rate(r.held_out_recovered, r.held_out)})
          </p>
          {(() => {
            // the difference in words; with few carts on either side it is not yet a result
            const rr = r.reminded > 0 ? r.reminded_recovered / r.reminded : null, rh = r.held_out > 0 ? r.held_out_recovered / r.held_out : null;
            if (rr === null || rh === null || r.reminded < 20 || r.held_out < 10) {
              return <p className="verdict" style={{ fontSize: 14 }}>هنوز سبد کافی نیست تا بگوییم یادآوری اثر دارد یا نه (دست‌کم ۲۰ سبد با یادآوری و ۱۰ بدون آن لازم است).</p>;
            }
            const pp = Math.round((rr - rh) * 100);
            return <p className={`verdict ${pp > 0 ? 'verdict-good' : 'verdict-bad'}`} style={{ fontSize: 14 }}>
              {pp > 0 ? `یادآوری اثر دارد: از هر ۱۰۰ سبد، ${faInt(pp)} سبد بیشتر از حالت بی‌پیام به خرید رسید.` : 'یادآوری اثری نشان نداده است: بدون پیام هم همان‌قدر یا بیشتر خرید کرده‌اند.'}
            </p>;
          })()}
          <p className="muted">
            فقط تفاوت این دو اثر یادآوری است؛ بخشی از مشتریان بدون پیام هم برمی‌گردند. سنجش با آزمون معناداری در «اثر کمپین‌ها» (هدف: سبد نیمه‌کاره) است.
          </p>
        </div></div>
      </section>

      <p className="muted">
        یادآوری صبح روز بعد و فقط یک بار برای هر سبد می‌رود: فقط به مشتری‌ای که فروشگاه از قبل می‌شناسد و رضایت پیامک داده (رضایت هرگز از
        فروشگاه گرفته نمی‌شود)، وقتی همه اقلام سبد هنوز فعال و موجود است، مشتری پیام دیگری در صف ندارد و سود اضافه مورد انتظار مثبت است.
        پیام بدون تخفیف، مهلت یا ادعای کمبود است. خریدار ناشناس اصلاً ذخیره نمی‌شود و سبدها پس از ۶۰ روز پاک می‌شوند.
      </p>
    </main>
  );
}
