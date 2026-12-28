import Link from 'next/link';
import { revalidatePath } from 'next/cache';
import { appointments, finishVisit, results, type Visit } from '@/modules/support/appointments';
import { saleClaims, type TenantClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday } from '@/lib/as-of';
import { guarded } from '@/lib/flash';
import { faDate, faInt } from '@/lib/format';
async function resolve(store: string, id: string, seq: number, form: FormData) {
  'use server';
  return guarded(async () => {
    const c = await saleClaims();
    if (!c || !['owner', 'staff'].includes(c.seller_role ?? '') || c.seller_id !== store)
      throw Error('فروشگاه یا مسئول تغییر کرده است.');
    await withTenant(c, (db) => finishVisit(db, businessToday(), id, seq, form));
    revalidatePath('/', 'layout');
  });
}
export async function Appointments({ claims, customer }: { claims: TenantClaims; customer?: string }) {
  if (!['staff', 'owner'].includes(claims.seller_role ?? '')) return null;
  const rows = await withTenant(claims, (db) => appointments(db, businessToday(), customer));
  const active = rows.filter((v) => v.active),
    due = active.filter((v) => v.late),
    closed = rows.filter((v) => !v.active);
  if (!rows.length) return null;
  function item(v: Visit) {
    const label = v.code ? 'پرونده ' + v.code : 'یادآوری داخلی ' + v.id.slice(0, 6);
    return (
      <details id={"visit-"+v.id} key={v.id} className="home-more">
        <summary>
          {faDate(v.due)} · {label} {v.late ? '· زمان پیگیری' : ''}
        </summary>
        {v.customer && claims.seller_role === 'owner' && !customer && (
          <Link href={'/customers/' + v.customer}>باز کردن پرونده</Link>
        )}
        {v.state !== 'open' && v.state !== 'linked' && (
          <p>{v.state === 'sold' && !v.matched ? 'فاکتور دیگر معتبر نیست' : results[v.state]}</p>
        )}
        {v.active && (
          <form action={resolve.bind(null, claims.seller_id, v.id, v.seq)} className="stack-form">
            <small>تماس فقط با رضایت جاری مشتری. برای یادآوری بدون پرونده، دفتر نوبت را بررسی کن.</small>
            <label>
              نتیجه پیگیری
              <select name="state" required defaultValue="">
                <option disabled value="">
                  انتخاب کن
                </option>
                {Object.entries(results).map(([k, t]) => (
                  <option key={k} value={k}>
                    {t}
                  </option>
                ))}
              </select>
            </label>
            <label>
              فقط برای موعد جدید یا تلاش دوباره، چند روز دیگر؟
              <input name="days" inputMode="numeric" maxLength={3} />
            </label>
            <label>
              فقط برای خرید، شماره فاکتور
              <input name="receipt" maxLength={80} />
            </label>
            <button className="btn">ثبت نتیجه پیگیری</button>
          </form>
        )}
      </details>
    );
  }
  return (
    <details className="card card-body" id="appointments" open={due.length > 0}>
      <summary>
        موعدهای صندوق · {faInt(due.length)} سررسید · {faInt(active.length)} باز
      </summary>
      {active.map(item)}
      {closed.length > 0 && (
        <details>
          <summary>نتایج قبلی</summary>
          {closed.map(item)}
        </details>
      )}
    </details>
  );
}
