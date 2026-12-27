import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { faToman as money, faInt as n, faDate } from '@/lib/format';
import { amount } from '@/lib/commercial';
import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import type { valueReport } from '@/modules/acquisition/value';
async function save(form: FormData) {
  'use server';
  const c = await getSessionClaims('/value'),
    day = businessToday();
  if (c?.seller_role !== 'owner' || form.get('day') !== day || day !== analyticsAsOf())
    redirect('/value?state=stale');
  const fee = amount(form.get('fee')),
    extra = amount(form.get('extra'));
  if (fee == null || extra == null) redirect('/value?state=invalid');
  await withTenant(c, (db) =>
    db.query(
      'insert into public.owner_value_costs(through_day,fee,extra) values($1::date-1,$2,$3) on conflict(seller_id,through_day) do update set fee=excluded.fee,extra=excluded.extra',
      [day, fee, extra],
    ),
  );
  revalidatePath('/value');
  redirect('/value?state=saved');
}
export default function Observed({
  report,
  day,
  state,
}: {
  report: Awaited<ReturnType<typeof valueReport>>;
  day: string;
  state?: string;
}) {
  const { current: x, before: y, saved, costs, end } = report;
  return (
    <section className="card card-body">
      <h2>نتیجه قابل مشاهده تا {faDate(end)}</h2>
      <p>
        ۲۸ روز کامل اخیر · {n(x?.orders ?? 0)} فاکتور · فروش {money(x?.sales)} · سود فاکتورها {money(x?.gain)}
      </p>
      {x && x.missing > 0 && <p>بهای کالا یا سود {n(x.missing)} فاکتور ناقص است.</p>}
      {x && y ? (
        <p>
          در مقایسه با چهار هفته قبل، تغییر فروش {money(x.sales - y.sales)} و تغییر سود{' '}
          {money(x.gain != null && y.gain != null ? x.gain - y.gain : null)} بوده است. فصل، قیمت و ساعت کار هم
          مؤثرند.
        </p>
      ) : (
        <p>برای مقایسه، در هر دو دوره به فاکتور نیاز داریم.</p>
      )}
      <h3>اولین خرید بعد از استعلام</h3>
      <p>
        در این دوره {n(x?.linked ?? 0)} مشتری در مهلت فعلی فروشگاه خرید کرده‌اند. مجموع فروش{' '}
        {money(x?.first_sales)} و سود فاکتورها {money(x?.first_gain)} است.
      </p>
      <p>
        هر مشتری فقط یک بار حساب می‌شود. این خریدها در فروش بالا قرار دارند و ممکن است در برنامه‌ها و معرفی‌ها
        هم دیده شوند. این اعداد اثر قطعی کیمیا را اثبات نمی‌کنند.
      </p>
      {day === businessToday() && (
        <form action={save}>
          <input type="hidden" name="day" value={day} />
          <p>
            برای مقایسه با سود همین خریدهای اول، سهم ۲۸ روزه اشتراک و هزینه‌های این پیگیری‌ها را ثبت کن. مبالغ
            کسرشده از سود فاکتور را دوباره وارد نکن.
          </p>
          <label>
            سهم اشتراک (تومان)
            <input required inputMode="numeric" name="fee" defaultValue={saved?.fee} />
          </label>
          <label>
            هزینه جذب و وقت اجرا (تومان)
            <input required inputMode="numeric" name="extra" defaultValue={saved?.extra} />
          </label>
          <button className="btn">ذخیره هزینه دوره</button>
        </form>
      )}
      {state && (
        <p role="status">
          {state === 'saved' ? 'هزینه‌ها ذخیره شد.' : 'تاریخ و مبالغ صحیح غیرمنفی را بررسی کن.'}
        </p>
      )}
      {saved && (
        <p>
          مانده مشاهده‌شده خریدهای اول بعد از هزینه‌های ثبت‌شده ·{' '}
          {x?.first_gain == null ? 'اطلاعات کافی نیست' : money(x.first_gain - saved.fee - saved.extra)}
        </p>
      )}
      {costs.length > 0 && (
        <details>
          <summary>آخرین هزینه‌های ثبت‌شده</summary>
          <p>بازه‌ها ممکن است هم‌پوشانی داشته باشند. آن‌ها را با هم جمع نکن.</p>
          {costs.map((r) => (
            <p key={r.day}>
              تا {faDate(r.day)} · اشتراک {money(r.fee)} · اجرا {money(r.extra)}
            </p>
          ))}
        </details>
      )}
    </section>
  );
}
