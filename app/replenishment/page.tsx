import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct } from '@/lib/format';
import { getCycles, VERDICT_FA } from '@/modules/replenishment';
import { replenishDaysAction } from '../actions';

export const dynamic = 'force-dynamic';

// fixed messages by key: the page never shows text taken from the URL
const ERR: Record<string, string> = {
  days: 'دوره باید عدد صحیح بین ۰ و ۳۶۵ روز باشد (۰ یعنی هرگز یادآوری نشود).',
  product: 'این کالا یافت نشد.',
};

/** Which products are bought again on a cycle, and the owner's cycles (migration 0084). */
export default async function ReplenishmentPage({ searchParams }: { searchParams: Promise<{ err?: string; ok?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const sp = await searchParams;
  const asOf = analyticsAsOf();
  const rows = await withTenant(claims, (db) => getCycles(db, asOf));
  const active = rows.filter((r) => r.cycle_days !== null);
  const due = active.reduce((a, r) => a + r.due_customers, 0);
  const err = ERR[sp.err ?? ''] ?? null;

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>یادآوری خرید دوباره</h1>
          <div className="muted">{faDate(asOf)} · خریدهای دوباره هر کالا در دو سال گذشته · فقط فاکتورهای معتبر</div>
        </div>
        <div className="topbar-actions"><Link href="/pricing" className="btn">قیمت و تخفیف</Link><Link href="/" className="btn">داشبورد</Link></div>
      </header>

      <section className="section" aria-labelledby="cyc-h">
        <div className="section-head"><h2 id="cyc-h">کدام کالاها دوباره خریده می‌شوند؟</h2>
          <span className="muted">{faInt(active.length)} کالا با دوره خرید دوباره · {faInt(due)} مشتری امروز در زمان یادآوری</span></div>
        {err && <p className="notice danger-notice" role="alert">{err}</p>}
        {sp.ok === 'days' && <p className="notice" role="status">ثبت شد.</p>}
        <div className="card"><div className="table-wrap"><table>
          <thead><tr><th>کالا</th><th className="num">خریدار</th><th className="num">خرید دوباره</th><th className="num">میانه فاصله</th>
            <th className="num">پراکندگی</th><th>نتیجه</th><th className="num">مشتری در زمان یادآوری</th>{owner && <th>دوره (روز)</th>}</tr></thead>
          <tbody>
            {rows.length === 0 && <tr><td colSpan={owner ? 8 : 7} className="muted">هنوز کالایی ثبت نشده است.</td></tr>}
            {rows.map((r) => {
              const v = VERDICT_FA[r.verdict];
              return (
                <tr key={r.product_id}>
                  <td className="wrap"><div>{r.product_name}</div><div className="muted">{r.sku}{!r.is_active && ' · غیرفعال'}</div></td>
                  <td className="num">{faInt(r.buyers)}</td>
                  <td className="num">{faInt(r.intervals)}<div className="muted" style={{ fontSize: 12 }}>{r.buyers > 0 ? `${faPct(r.repeat_buyers / r.buyers)} خریداران` : ''}</div></td>
                  <td className="num">{r.median_days === null ? '—' : `${faDec(r.median_days)} روز`}</td>
                  <td className="num">{r.cv === null ? '—' : faDec(r.cv)}</td>
                  <td><span className={`badge ${v.tone}`}>{v.text}</span>{r.cycle_days !== null && <div className="muted" style={{ fontSize: 12 }}>هر {faInt(r.cycle_days)} روز</div>}</td>
                  <td className="num">{r.cycle_days === null ? '—' : faInt(r.due_customers)}</td>
                  {owner && (
                    <td>
                      <form action={replenishDaysAction} className="inline-form" style={{ flexWrap: 'nowrap' }}>
                        <input type="hidden" name="productId" value={r.product_id} />
                        <input name="days" inputMode="numeric" defaultValue={r.replenish_days === null ? '' : faInt(r.replenish_days)} placeholder="از داده" aria-label={`دوره خرید دوباره ${r.product_name}`} style={{ flex: '0 0 5em' }} />
                        <button type="submit" className="btn">ثبت</button>
                      </form>
                    </td>
                  )}
                </tr>
              );
            })}
          </tbody>
        </table></div></div>
        <p className="muted">
          یادآوری فقط برای کالایی می‌رود که واقعاً دوره‌ای دوباره خریده می‌شود: دست‌کم ۲۰ خرید دوباره، دست‌کم ۱۵٪ خریداران دوباره خریده‌اند و
          فاصله‌ها منظم است (پراکندگی، یعنی انحراف معیار تقسیم بر میانگین فاصله، حداکثر ۰٫۵). دوره همان میانه فاصله است. پوشاکی که در فاصله‌های
          تصادفی دوباره خریده می‌شود «نامنظم» است و یادآوری نمی‌گیرد.
          یادآوری بین ۱ تا ۱٫۵ دوره پس از آخرین خرید همان کالا، فقط اگر کالا فعال و موجود باشد، مشتری پیام دیگری در صف نداشته باشد و سود خالص
          افزایشی مورد انتظار مثبت باشد؛ برای هر خرید یک بار، بدون مشوق و بدون مهلت. اثر پیام با گروه کنترل سنجیده می‌شود.
          {owner ? ' برای کالای مصرفی که می‌شناسید دوره را به روز بنویسید؛ ۰ یعنی هرگز یادآوری نشود؛ خالی یعنی از داده فروش. هر تغییر در ثبت ممیزی است.'
            : ' فقط مالک فروشگاه دوره را تغییر می‌دهد.'}
        </p>
      </section>
    </main>
  );
}
