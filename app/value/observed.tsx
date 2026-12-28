import RealSales from './real-sales';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { faToman as money, faInt as n, faDate } from '@/lib/format';
import { amount } from '@/lib/commercial';
import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import { periodFee, type valueReport } from '@/modules/acquisition/value';
async function save(form: FormData) {
  'use server';
  const c = await getSessionClaims('/value'),
    day = businessToday();
  if (c?.seller_role !== 'owner' || form.get('day') !== day || day !== analyticsAsOf())
    redirect('/value?state=stale');
  const known = await withTenant(c, (db) => periodFee(db, day));
  const fee = known ?? amount(form.get('fee')),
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
      <h2>از پیگیری تا خرید</h2>
      <p>در ۲۸ روز اخیر با احتساب امروز، {n(report.progress.leads)} درخواست ثبت شد، {n(report.progress.replies)} درخواست پیگیری شد و {n(report.progress.messages)} پیام شخصی ثبت شد.</p>
      {report.fee==null && report.progress.known_fee!=null && <p>سهم اشتراک فقط برای زمان ثبت‌شده در این بازه تا الان {money(report.progress.known_fee)} است. هزینه روزهای نامشخص را صفر حساب نکردیم.</p>}
      <details><summary>فروش بیشتر از تعداد بوده یا قیمت؟</summary>
      {report.bridge.matched?<><p>مقایسه دو دوره ۲۸روزه کامل برای {n(report.bridge.matched)} کالای مشترک دارای ردیف معتبر</p>
      <p>اثر تغییر مقدار با قیمت قبلی {money(report.bridge.volume)} · اثر تغییر قیمت و تخفیف {money(report.bridge.price)}</p>
      <small>فروش همین اقلام از {money(report.bridge.prior)} به {money(report.bridge.recent)} رسیده است. اقلام جدید و حذف‌شده در این مقایسه نیستند. تخفیف کلی به نسبت مبلغ اقلام تقسیم شده است.</small>
      {(report.bridge.volume??0)<=0&&(report.bridge.price??0)>0&&<p>افزایش قیمت را رشد حجم فروش حساب نکن.</p>}</>:<p>برای تفکیک قیمت و مقدار، فروش اقلام مشترک در هر دو دوره لازم است.</p>}
      </details>
      <RealSales day={day} periods={report.periods} state={state}/>
      <h2>بعد از پرس‌وجو چند نفر خرید کردند؟</h2>
      <p>
        در چهار هفته تا {faDate(end)}، {n(x?.linked ?? 0)} نفر بعد از پرس‌وجو اولین خریدشان را انجام دادند.
      </p>
      {x?.linked ? (
        <p>
          فروش {money(x.first_sales)} · سود فاکتورها{' '}
          {x.first_gain == null ? 'بهای کالا کامل نیست' : money(x.first_gain)}
        </p>
      ) : (
        <p>هنوز خریدی برای مقایسه با هزینه‌ها نداریم.</p>
      )}
      <p>این خریدها بخشی از فروش فروشگاه‌اند. نمی‌دانیم چند نفر بدون پیگیری هم خرید می‌کردند.</p>
      {report.fee != null ? (
        <p>سهم اشتراک این چهار هفته {money(report.fee)} · محاسبه خودکار</p>
      ) : (
        <p>مبلغ اشتراک برای همه روزهای این دوره ثبت نشده است.</p>
      )}
      {report.fee != null && !saved && x?.first_gain != null && (
        <p>بعد از کسر اشتراک {money(x.first_gain - report.fee)}، پیش از هزینه‌های دیگر.</p>
      )}
      <details>
        <summary>مقایسه فروش با چهار هفته قبل</summary>
        <p>
          {n(x?.orders ?? 0)} فاکتور · فروش {money(x?.sales)} · سود {money(x?.gain)}
        </p>
        {x && x.missing > 0 && <p>بهای کالا یا سود {n(x.missing)} فاکتور ناقص است.</p>}
        {x && y ? (
          <p>
            تغییر فروش {money(x.sales - y.sales)} · تغییر سود{' '}
            {money(x.gain != null && y.gain != null ? x.gain - y.gain : null)}. فصل و قیمت هم مؤثرند.
          </p>
        ) : (
          <p>در هر دو دوره به فاکتور نیاز داریم.</p>
        )}
      </details>
      {day === businessToday() && (
        <details open={!!state}>
          <summary>ثبت هزینه‌های خارج از برنامه</summary>
          <form action={save}>
            <input type="hidden" name="day" value={day} />
            <p>
              فقط هزینه همین پیگیری‌ها را ثبت کن. تخفیف و مبالغی را که از سود فاکتور کم شده دوباره وارد نکن.
            </p>
            {report.fee == null && (
              <label>
                سهم اشتراک (تومان، فقط اگر مبلغ این چهار هفته را می‌دانی)
                <input required inputMode="numeric" name="fee" defaultValue={saved?.fee} />
              </label>
            )}
            <label>
              هزینه جذب و وقت اجرا (تومان)
              <input required inputMode="numeric" name="extra" defaultValue={saved?.extra} />
            </label>
            <button className="btn">ذخیره هزینه دوره</button>
          </form>
        </details>
      )}
      {state && (
        <p role="status">
          {state === 'saved' ? 'هزینه‌ها ذخیره شد.' : 'تاریخ و مبالغ صحیح غیرمنفی را بررسی کن.'}
        </p>
      )}
      {saved && (
        <p>
          سود خریدهای اول پس از هزینه‌های ثبت‌شده ·{' '}
          {x?.first_gain == null
            ? 'اطلاعات کافی نیست'
            : money(x.first_gain - (report.fee ?? saved.fee) - saved.extra)}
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
