import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { faDate, faToman } from '@/lib/format';
import { amount } from '@/lib/commercial';
import type { valueReport } from '@/modules/acquisition/value';

async function save(store: string, day: string, offset: number, form: FormData) {
  'use server';
  const c = await getSessionClaims('/value');
  if (
    c?.seller_role !== 'owner' ||
    c.seller_id !== store ||
    day !== businessToday() ||
    day !== analyticsAsOf() ||
    ![1, 29].includes(offset)
  )
    redirect('/value?state=stale');
  function read(k: string) {
    const raw = String(form.get(k) ?? '').trim();
    if (!raw) return null;
    const value = amount(raw);
    if (value === null) redirect('/value?state=badSales');
    return value;
  }
  const due = read('due'),
    received = read('received'),
    mg = read('mg');
  if ((due === null) !== (received === null) || (due === null && mg === null) || (received ?? 0) > (due ?? 0))
    redirect('/value?state=badSales');
  await withTenant(c, (db) =>
    db.query(
      `insert into public.owner_real_sales(through_day,due,received,mg) values($1::date-$2::int,$3,$4,$5)
     on conflict(seller_id,through_day) do update set due=excluded.due,received=excluded.received,mg=excluded.mg`,
      [day, offset, due, received, mg],
    ),
  );
  revalidatePath('/value');
  redirect('/value?state=realSaved');
}
type Periods = Awaited<ReturnType<typeof valueReport>>['periods'];
const grams = (mg: number) => (mg / 1000).toLocaleString('fa-IR', { maximumFractionDigits: 3 }) + ' گرم';
export default async function RealSales({
  day,
  periods,
  state,
}: {
  day: string;
  periods: Periods;
  state?: string;
}) {
  const c = await getSessionClaims('/value');
  if (c?.seller_role !== 'owner') return null;
  const [a, b] = periods;
  return (
    <details open={state === 'realSaved' || state === 'badSales' || undefined}>
      <summary>فروش اقساطی یا طلا داری؟ وصول و وزن را مقایسه کن</summary>
      {state === 'badSales' && (
        <p role="alert">
          عدد صحیح وارد کن. مبلغ وصول نمی‌تواند بیشتر از سررسید همان اقساط باشد. هر دو مبلغ را با هم بنویس یا
          فقط وزن را ثبت کن.
        </p>
      )}
      {state === 'realSaved' && <p role="status">خلاصه دوره ذخیره شد.</p>}
      <p>
        مبلغ فاکتور، پول وصول‌شده نیست. تغییر قیمت طلا هم می‌تواند مبلغ فروش را بالا ببرد. هر خلاصه برای ۲۸
        روز منتهی به تاریخ درج‌شده ذخیره می‌شود.
      </p>
      {a.mg != null && b.mg != null && <p>تغییر وزن فروش نسبت به دوره قبل {grams(a.mg - b.mg)}</p>}
      {periods.map((p, i) => (
        <form key={p.end_day} className="stack" action={save.bind(null, c.seller_id, day, i ? 29 : 1)}>
          <h3>
            {i ? 'دوره قبل' : 'دوره اخیر'} تا {faDate(p.end_day)}
          </h3>
          {p.due != null && p.received != null && (
            <p>
              وصول {faToman(p.received)} · مانده سررسید {faToman(p.due - p.received)}
              {p.due > 0 &&
                ' · ' +
                  (p.received / p.due).toLocaleString('fa-IR', {
                    style: 'percent',
                    maximumFractionDigits: 1,
                  }) +
                  ' وصول شده'}
            </p>
          )}
          {p.mg != null && <p>وزن خالص فروش {grams(p.mg)}</p>}
          <label>
            اقساط سررسید این دوره (تومان)
            <input name="due" inputMode="numeric" defaultValue={p.due ?? ''} />
          </label>
          <label>
            وصول همین اقساط تا پایان دوره (تومان)
            <input name="received" inputMode="numeric" defaultValue={p.received ?? ''} />
          </label>
          <label>
            وزن فروش پس از برگشت (میلی‌گرم)
            <input name="mg" inputMode="numeric" defaultValue={p.mg ?? ''} />
          </label>
          <button className="btn">ذخیره این دوره</button>
        </form>
      ))}
    </details>
  );
}
