import { firstStep } from '@/lib/growth-strategy';
import Link from 'next/link';
import { plusDays } from '@/lib/coaching.mjs';
import { faInt } from '@/lib/format';
import { initiatives, type Option } from '@/lib/growth-board';
import type { growthContext, Journal } from '@/modules/coaching';
import { Hidden, Submit } from './session';
import { saveGrowth } from './actions';
import css from './growth.module.css';
const cash = (n: number) => faInt(n) + ' تومان';
const source = {
  observed: 'خریدهای مرتبط',
  messages: 'پیشنهاد مجاز پیامک',
  stock: 'تقاضا و موجودی',
  owner: 'فرض مدیر',
};
const numberFields = [
  ['minutes', 'زمان امروز به دقیقه'],
  ['cash', 'هزینه مستقیم اجرا'],
  ['capital', 'سرمایه خرید کالا'],
  ['sales', 'فروش اضافه هفت روز'],
  ['gross', 'سود اضافه پیش از هزینه اجرا و زمان'],
  ['down', 'همین سود در حالت محتاطانه'],
] as const;
function Detail({ o }: { o: Option }) {
  return (
    <>
      <b>{o.title}</b> · {source[o.source]}
      <p>
        {faInt(o.minutes)} دقیقه · هزینه {cash(o.cash)} · سرمایه خرید {cash(o.capital)} · فروش {cash(o.sales)}
      </p>
      <Link href={o.href}>بررسی ابزار مربوط ←</Link>
    </>
  );
}
export function ActionBoard({
  data,
  store,
  revision,
  today,
}: {
  data: Awaited<ReturnType<typeof growthContext>> & { j: Journal };
  store: string;
  revision: number;
  today: string;
}) {
  const { board: b, j } = data;
  const active = j.active?.portfolio;
  if (active)
    return (
      <section id="action-board" className={'card card-body ' + css.group}>
        <h2>تعهد هفتگی بین حوزه‌ها</h2>
        {active.rows.map((o) => (
          <div key={o.key} className={css.tile}>
            <Detail o={o} />
            {today === j.active?.started && <p>{firstStep[o.key]}</p>}
          </div>
        ))}
        <p>فقط موارد کامل را در پیشرفت ثبت کن. تغییر هفتگی فروشگاه اثر مجزای هر مورد را ثابت نمی‌کند.</p>
      </section>
    );
  if (!b || j.active || today !== b.date) return null;
  const fields = { store, revision };
  const { best, policy } = b;
  const cause = data.roots.find((r) => r.strength >= 2);
  const target: Record<string, string> = {
    return: 'retention',
    new: 'acquisition',
    stock: 'supply',
    price: 'price',
    competitor: 'price',
    basket: 'basket',
    margin: 'discount',
    team: 'training',
  };
  const match = Object.entries(initiatives).find(
    ([key]) => cause && key === target[cause.id] && !policy.blocked.includes(key),
  );
  return (
    <section id="action-board" className={'card card-body ' + css.group}>
      <h2>انتخاب بین اقدام‌ها برای هفت روز آینده</h2>
      {b.reason ? (
        <p>{b.reason}</p>
      ) : (
        <p>
          فاصله برآوردی هفته · فروش {cash(policy.gap)} و سود {cash(policy.profitGap)}. ظرفیت امروز پیش از
          برنامه پیشنهادی {faInt(policy.minutes)} دقیقه، هزینه {cash(policy.cash)} و سرمایه خرید{' '}
          {cash(policy.capital)}.
        </p>
      )}
      {best.rows.length > 0 ? (
        <div className={css.tip}>
          <b>پیشنهاد برای بررسی · {best.rows.map((o) => o.title).join('، ')}</b>
          <p>
            زمان امروز {faInt(best.minutes)} دقیقه · هزینه {cash(best.cash)} · سرمایه {cash(best.capital)} ·
            فروش اضافه {cash(best.sales)} · سود اقتصادی {cash(best.net)} · در حالت محتاطانه {cash(best.safe)}
          </p>
          {b.foregone > 0 && <p>برای سود اقتصادی بیشتر، از {cash(b.foregone)} پوشش فروش گذشته‌ایم.</p>}
          <p>
            این انتخاب و برنامه روزانه جایگزین یکدیگرند. ثبت تعهد هیچ پیامی نمی‌فرستد و خرید یا تغییر قیمت
            انجام نمی‌دهد.
          </p>
          {best.rows.length === 1 && best.rows[0].key === 'daily' ? (
            <Link href="#daily">ثبت از برنامه روزانه ←</Link>
          ) : (
            <details>
              <summary>پذیرش تعهد هفتگی</summary>
              <form action={saveGrowth} className={css.form}>
                <Hidden {...fields} op="portfolio" />
                <input type="hidden" name="stamp" value={b.stamp} />
                {j.profile.path &&
                  j.profile.path.start <= today &&
                  j.profile.path.due >= plusDays(today, 6) && (
                    <label>
                      <input type="checkbox" name="portfolioPath" value={j.profile.path.id} />
                      پیوند به مسیر ۹۰ روزه «{j.profile.path.title}» برای مرور مشترک
                    </label>
                  )}
                {best.rows
                  .filter((o) => o.source === 'owner')
                  .map((o) => (
                    <details key={o.key}>
                      <summary>ثبت گروه مقایسه پیش از شروع · {o.title} (اختیاری)</summary>
                      <p>
                        برای اقدام قابل تفکیک، کد مشتری‌های همین فروشگاه را با ویرگول جدا کن. دو گروه
                        هم‌اندازه، هر کدام حداقل ۱۰ نفر و مجموع همه گروه‌ها حداکثر ۱۶۰ نفر. یک مشتری فقط در یک
                        گروه باشد. پیش از اولین خرید امروز ثبت کن.
                      </p>
                      <p>
                        دو هفته پایه و روند سود از فاکتورها بررسی می‌شود. در هفت روز آینده فقط گروه اجرا این
                        اقدام را دریافت کند. در حالت دستی، نتیجه برای اثبات رابطه علت و معلولی کافی نیست.
                      </p>
                      <label>
                        <input type="checkbox" name={'random_' + o.key} value="yes" /> تخصیص تصادفی برای
                        پایلوت هفت‌روزه
                      </label>
                      <p>
                        در این حالت همه کدهای واجد شرایط را در فهرست اول وارد کن و دومی را خالی بگذار. تعداد
                        زوج باشد. پس از ثبت، فقط فهرست اجرا را دنبال کن. برای بازه تقریبی حداقل ۳۰ نفر در هر
                        گروه لازم است.
                      </p>
                      <label>
                        حداقل سود خالص ارزشمند کل پایلوت به تومان (برای تخصیص تصادفی)
                        <input name={'minimum_' + o.key} inputMode="numeric" />
                      </label>
                      <label>
                        کدهای گروه اجرا یا همه افراد پایلوت
                        <textarea name={'group_' + o.key + '_test'} maxLength={5200} />
                      </label>
                      <label>
                        کدهای گروه مقایسه
                        <textarea name={'group_' + o.key + '_control'} maxLength={5200} />
                      </label>
                    </details>
                  ))}
                <label>
                  مسئول
                  <input required name="responsible" maxLength={60} />
                </label>
                <label>
                  اطمینان از اجرا از ۱ تا ۱۰
                  <input required name="confidence" inputMode="numeric" />
                </label>
                <label>
                  چرا این انتخاب شد؟
                  <input name="reality" required maxLength={300} />
                </label>
                <label>
                  چه زمانی شروع می‌کنی؟
                  <input required name="trigger" maxLength={180} />
                </label>
                <label>
                  اگر منابع کم شد چه می‌کنی؟
                  <input required name="fallback" maxLength={240} />
                </label>
                <Submit label="تأیید برنامه هفتگی" />
              </form>
            </details>
          )}
        </div>
      ) : !b.reason ? (
        <p>گزینه قابل دفاعی با این منابع نداریم. می‌توانی یک سناریو برای مقایسه وارد کنی.</p>
      ) : null}
      <details>
        <summary>گزینه‌ها و علت انتخاب · {faInt(b.candidates.length)} مورد</summary>
        {b.candidates.map((o) => (
          <div className={css.tile} key={o.key}>
            <Detail o={o} />
            <p>
              {b.reason ||
                o.reason ||
                (best.rows.some((v) => v.key === o.key)
                  ? 'در برنامه منتخب'
                  : 'اولویت کمتر یا تداخل با برنامه منتخب')}{' '}
              · سود اقتصادی {cash(o.net)} · حالت محتاطانه {cash(o.safe)}
            </p>
            {o.source === 'owner' && (
              <form action={saveGrowth}>
                <Hidden {...fields} op="scenario" />
                <input type="hidden" name="date" value={today} />
                <input type="hidden" name="category" value={o.key} />
                <input type="hidden" name="remove" value="yes" />
                <Submit label="حذف این فرض" />
              </form>
            )}
          </div>
        ))}
        <p>
          اول پوشش کسری فروش و سپس سود پس از هزینه مستقیم و ارزش زمان بررسی می‌شود. در محدوده انعطاف مدیر،
          گذشت از فروش فقط با بهبود کافی سود در هر دو حالت مجاز است. خرید کالا از سرمایه جداست. تماس و فروش
          مکمل فقط به اندازه اقدام امروز منظور می‌شوند. در پیامک، افت ۳۰٪ سود پیش از هزینه و دو دقیقه برای هر
          نفر، و برای تأمین ده دقیقه بررسی و سناریوی تقاضای کمتر فرض می‌شود. ارقام تضمین نیستند.
        </p>
        <p>
          مبلغ ماهانه ابزارها برای این هفته قابل جمع نیست. برای ورود گزینه‌های دیگر، اثر هفت روز را جداگانه
          تخمین بزن.
        </p>
      </details>
      <details>
        <summary>افزودن یا جایگزینی فرض مدیر برای امروز</summary>
        {match && cause && (
          <p>
            برای بررسی «{cause.title}» حوزه {match[1][0]} را پیشنهاد می‌کنم. {cause.test} اگر برآورد معتبر
            نداری، فعلاً عدد وارد نکن.
          </p>
        )}
        <p>
          فقط کارهایی را وارد کن که امروز زمان و هزینه می‌گیرند. مبلغ‌ها به تومان و فقط برای هفت روز
          آینده‌اند. هزینه خرید را در محاسبه سود کالا کم کن. سرمایه آزادشده از موجودی سود نیست. برای هزینه
          صفر، عدد صفر وارد کن.
        </p>
        <form action={saveGrowth} className={css.form}>
          <Hidden {...fields} op="scenario" />
          <input type="hidden" name="date" value={today} />
          <label>
            حوزه
            <select name="category" defaultValue={match?.[0]}>
              {Object.entries(initiatives).map(([k, [v]]) => (
                <option key={k} value={k}>
                  {v}
                </option>
              ))}
            </select>
          </label>
          <label>
            اقدام و مبنای تخمین
            <input required name="description" minLength={4} maxLength={70} />
          </label>
          <div className={css.grid}>
            {numberFields.map(([name, label]) => (
              <label key={name}>
                {label}
                <input required name={name} inputMode="numeric" />
              </label>
            ))}
          </div>
          <label>
            <input type="checkbox" name="separate" value="yes" />
            مشتری، کالا و اثر این اقدام از سایر گزینه‌ها مستقل است. در صورت تردید علامت نزن.
          </label>
          <Submit label="محاسبه دوباره گزینه‌ها" />
        </form>
      </details>
    </section>
  );
}
