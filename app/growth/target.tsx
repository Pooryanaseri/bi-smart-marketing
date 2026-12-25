import Link from 'next/link';
import { faDate, faInt } from '@/lib/format';
import { work, compareGoal, resources, stamp, type Pace } from '@/lib/growth-target';
import type { growthContext, Plan, Profile } from '@/modules/coaching';
import { saveGrowth } from './actions';
import { Hidden, Submit } from './session';
import css from './growth.module.css';

type Context = Awaited<ReturnType<typeof growthContext>>;
const money = (n: number) => faInt(n) + ' تومان';
export function ResourceFields({ profile: p }: { profile: Profile }) {
  const r = resources(p);
  const fields = [
    ['contactFloor', 'کف نرخ خرید پس از تماس (درصد، صفر برای غیرفعال‌کردن)', p.contactFloor ?? 5],
    ['addonFloor', 'کف نرخ خرید مکمل (درصد، صفر برای غیرفعال‌کردن)', p.addonFloor ?? 5],
    ['minGain', 'حداقل افزایش سود برای چشم‌پوشی از فروش (تومان)', r.minGain],
    ['minuteValue', 'ارزش یک دقیقه وقت تیم (تومان)', r.minuteValue],
    ['flex', 'انعطاف فروش برای جبران کسری سود (۰ تا ۵ درصد)', r.flex],
    ['dailyCash', 'سقف هزینه مستقیم امروز', p.dailyCash ?? 0],
    ['purchaseCash', 'بودجه جدا برای خرید کالا', p.purchaseCash ?? 0],
    ['minMargin', 'حداقل حاشیه سود پس از هزینه و ارزش زمان (درصد)', r.minMargin],
    ['contactMinutes', 'زمان هر ارتباط (دقیقه)', r.contactMinutes],
    ['addonMinutes', 'زمان هر پیشنهاد مکمل (دقیقه)', r.addonMinutes],
    ['contactCost', 'هزینه مستقیم هر ارتباط', r.contactCost],
    ['addonCost', 'هزینه مستقیم هر پیشنهاد مکمل', r.addonCost],
  ] as const;
  return (
    <details id="capacity">
      <summary>بودجه، زمان و حداقل سود هر اقدام</summary>
      <p>
        مبلغ‌ها به تومان است. زمان روزانه، مجموع وقت آزاد برای این کارهاست. مبلغ کمتر از سقف روزانه و بودجه
        آزمایش را در نظر می‌گیریم. هزینه‌های مستقیم به‌طور پیش‌فرض صفرند. پیش از اتکا به سود، آنها را بررسی
        کن.
      </p>
      <p>
        اگر هر دو هدف عقب باشند، به‌طور پیش‌فرض حداکثر ۲٪ از فروش اضافه قابل پوشش را برای سود بیشتر جابه‌جا
        می‌کنیم. این درصد قابل تغییر است. برای اولویت مطلق درآمد صفر بگذار. بهبود باید هم در برآورد عادی و هم
        در حالت محتاطانه دست‌کم برابر بیشترین مقدار بین حد انتخابی، یک درصد سود گزینه درآمدی و یک چهارم فروش
        ازدست‌رفته باشد. زمان در تصمیم لحاظ می‌شود و از سود فاکتور کسر نمی‌شود.
      </p>
      <p>کسری کل دوره را بین روزهای باقی‌مانده تقسیم می‌کنیم. سهم پیشنهادی امروز از فاصله تا هدف تجمعی پایان امروز بیشتر نمی‌شود.</p>
      <div className={css.grid}>
        {fields.map(([name, label, n]) => (
          <label key={name}>
            {label}
            <input name={name} defaultValue={n} inputMode="numeric" pattern="[0-9۰-۹٠-٩٬,]+" />
          </label>
        ))}
      </div>
    </details>
  );
}
export function ProgressAgainstGoal({ a, current }: { a: Plan; current?: Pace }) {
  const start = a.baseline.pace;
  if (!start) return null;
  const line = a.assignment;
  return (
    <div className={css.tip}>
      <b>از زمان پذیرش تعهد</b>
      <p>{compareGoal(start, current ?? null)}</p>
      {line && !a.bundle && (
        <p>
          برنامه هنگام پذیرش · {faInt(line.count)} {a.unit} ·{' '}
          {line.trial
            ? 'آزمون بدون برآورد پولی'
            : 'سهم پیشنهادی از فاصله درآمد ' + money(line.assigned) + ' و سود احتمالی ' + money(line.profit)}
        </p>
      )}
      {line && !('review' in a) && current?.date === a.due && (
        <small>
          {' '}
          برای دیدن نتیجه روز کامل، فردا پیش از بستن تعهد به همین بخش برگرد. اگر زودتر ببندی، تنها وضعیت لحظه
          مرور ذخیره می‌شود.{' '}
        </small>
      )}
      <small>تغییر مربوط به کل فروشگاه است. ثبت کار به‌تنهایی سهم آن در فروش را اثبات نمی‌کند.</small>
    </div>
  );
}
export function DailyTarget({
  data,
  today,
  store,
}: {
  data: Context & { j: import('@/modules/coaching').Journal };
  today: string;
  store: string;
}) {
  const { day, alternatives: alt, j } = data;
  if (!day) return null;
  const { pace: p, lines, limits, guard } = day;
  const live = p.date === today;
  const primary = lines[0];
  return (
    <section className={'card card-body ' + css.group} id="daily">
      <div className={css.row}>
        <h2>برنامه امروز</h2>
        <b>
          {faInt(p.days)} روز با امروز تا {faDate(p.end)}
        </b>
      </div>
      <div className={css.grid}>
        {(
          [
            ['درآمد', p.sales, p.today],
            ['سود فاکتورها', p.profit, p.todayProfit],
          ] as const
        ).map(
          ([label, v, actual]) =>
            v && (
              <div className={css.tile} key={label}>
                <b>{label} · سهم باقی‌مانده امروز</b>
                <strong>{money(v.left)}</strong>
                <small>
                  سهم روز {money(v.quota)} · ثبت‌شده {money(actual)}
                </small>
                {!guard && (
                  <>
                    <p>
                      {p.forecast?.[label === 'درآمد' ? 'sales' : 'profit'] &&
                      !p.forecast?.[label === 'درآمد' ? 'sales' : 'profit']?.weak
                        ? 'برآورد روز'
                        : 'میانگین هفته قبل'}{' '}
                      · {money(v.pace)}
                    </p>
                    <b>اضافه بر روال · {money(v.extra)}</b>
                  </>
                )}
              </div>
            ),
        )}
      </div>
      {guard ? (
        <p className="notice">{guard}</p>
      ) : (
        <>
          {!p.uncertain && p.ordersNeeded != null && p.ordersNeeded > 0 && (
            <p>
              برای جبران فاصله درآمد، با میانگین فعلی حدود <b>{faInt(p.ordersNeeded)} فاکتور اضافه</b> لازم
              است. با همان تعداد معمول فاکتور، باید فروش کالا در هر فاکتور حدود {money(p.perOrder!)} بیشتر
              شود. این دو راه جایگزین یکدیگرند.
            </p>
          )}
          <p className={css.tip}>{day.why}</p>
          {!live && <small>نمای آزمایشی مربوط به تاریخ تحلیل است. ثبت مستقیم تعهد امروز غیرفعال است.</small>}
          {lines.length > 0 && (
            <p>
              جمع برآورد اجرای برنامه · فروش مرتبط {money(lines.reduce((n, v) => n + v.sales, 0))} و سود پس از
              هزینه مستقیم {money(lines.reduce((n, v) => n + v.profit, 0))} در{' '}
              {faInt(lines.reduce((n, v) => n + v.minutes, 0))} دقیقه با هزینه{' '}
              {money(lines.reduce((n, v) => n + v.cost, 0))}. این ارقام فروش قطعی نیستند.
            </p>
          )}
          {lines.map((l, i) => {
            const item = work[l.key];
            return (
              <div key={l.key} className={css.tile}>
                <div className={css.row}>
                  <strong>
                    {faInt(i + 1)} · {item.title}
                  </strong>
                  <Link href={item.href}>ابزار اجرا ←</Link>
                </div>
                <p>{item.tactic}</p>
                <b>
                  {faInt(l.count)} {item.unit} · {faInt(l.minutes)} دقیقه · هزینه {money(l.cost)}
                </b>
                <p>
                  {l.trial ? (
                    'فقط برای یادگیری، بدون پیش‌بینی درآمد'
                  ) : (
                    <>
                      سهم پیشنهادی از فاصله فروش <b>{money(l.assigned)}</b> · سود احتمالی پس از هزینه مستقیم{' '}
                      {money(l.profit)}
                    </>
                  )}
                </p>
                {!l.trial && l.safeProfit != null && (
                  <p>
                    سود اقتصادی پس از ارزش زمان · {money(l.economic ?? l.profit)}. سناریوی محتاطانه سود پس از
                    ارزش زمان · {money(l.safeProfit)}. نرخ خرید پایین‌تر را برای بررسی ریسک در نظر گرفته‌ایم.
                  </p>
                )}
                <small>
                  {faInt(l.wins)} خرید مرتبط از {faInt(l.sample)} بار اجرا در ۵۶ روز کامل.{' '}
                  {l.routine > 0 ? faInt(l.routine) + ' مورد از تعداد بالا برای حفظ روال عادی است. ' : ''}
                  {!l.trial ? 'فروش مرتبط به ازای هر بار ' + money(l.perSale) + ' است.' : ''}
                </small>
                {live && !j.active && (
                  <details>
                    <summary>انتخاب به عنوان تعهد امروز</summary>
                    <form action={saveGrowth} className={css.form}>
                      <Hidden op="dayAction" store={store} revision={j.revision} />
                      <input type="hidden" name="counter" value={l.key} />
                      {lines.length === 2 && i === 0 && (
                        <label>
                          دامنه تعهد
                          <select name="bundle" defaultValue="yes">
                            <option value="yes">ترکیب هر دو اقدام با شمارش جداگانه</option>
                            <option value="no">فقط همین اقدام</option>
                          </select>
                        </label>
                      )}
                      <input type="hidden" name="stamp" value={stamp(day, l)} />
                      <label>
                        چه نشانه‌ای در فروشگاه این انتخاب را تأیید می‌کند؟
                        <input name="reality" required minLength={3} maxLength={300} />
                      </label>
                      <label>
                        چه نتیجه‌ای را امروز بررسی می‌کنی؟
                        <input
                          name="expect"
                          defaultValue={
                            lines.length === 2 && i === 0
                              ? 'بررسی تغییر فروش و سود بعد از اجرای تعهد انتخابی'
                              : l.trial
                                ? 'ثبت تعداد پاسخ‌ها و خریدهای همان روز'
                                : 'بررسی تغییر فروش و سود بعد از ' + faInt(l.count) + ' ' + item.unit
                          }
                          required
                          minLength={3}
                          maxLength={180}
                        />
                      </label>
                      <label>
                        مسئول اجرا
                        <input required name="responsible" minLength={2} maxLength={60} defaultValue="خودم" />
                      </label>
                      <label>
                        زمان و محل شروع
                        <input required name="trigger" maxLength={180} minLength={3} />
                      </label>
                      <label>
                        اگر به مانع خوردی چه می‌کنی؟
                        <input required name="fallback" minLength={3} maxLength={240} />
                      </label>
                      <label>
                        از ۱۰ چقدر به اجرا مطمئنی؟
                        <input required name="confidence" type="number" min={1} max={10} />
                      </label>
                      {j.profile.path && j.profile.path.due >= today && (
                        <label>
                          اتصال به {j.profile.path.title}
                          <select name="linkPath">
                            <option value="no">مستقل</option>
                            <option value="yes">بخشی از مسیر ۹۰ روزه</option>
                          </select>
                        </label>
                      )}
                      <small>
                        شمارش از لحظه پذیرش برای کل فروشگاه آغاز می‌شود. هیچ پیامی ارسال و هیچ خریدی انجام
                        نمی‌شود. نتیجه یک روز برای اثبات اثر کافی نیست.
                      </small>
                      <Submit label="تأیید تعهد امروز" />
                    </form>
                  </details>
                )}
              </div>
            );
          })}
          {j.active && (
            <p>
              برنامه با اطلاعات تازه تنظیم شده است. تعهد ثبت‌شده تغییر نمی‌کند.{' '}
              {primary && j.active.counter !== primary.key
                ? 'اولویت امروز با تعهد قبلی فرق دارد. پیش از تغییر، علت را مرور کن.'
                : ''}
            </p>
          )}
          {!p.uncertain && (day.residual > 0 || day.profitResidual > 0) && (
            <div className="notice">
              <b>فاصله‌ای که هنوز راهکار کافی ندارد</b>
              {day.residual > 0 && <p>درآمد · {money(day.residual)}</p>}
              {day.profitResidual > 0 && <p>سود اقتصادی · {money(day.profitResidual)}</p>}
              <small>
                تعداد را بی‌دلیل بیشتر نکن. مانع را با تیم مرور کن و راه دیگری را در تصمیم‌های هدف بسنج.
              </small>
            </div>
          )}
          {day.notes.map((note) => (
            <small key={note}>{note}</small>
          ))}
          <details>
            <summary>زمان، بودجه و مبنای برآورد</summary>
            <p>
              مصرف برآوردی امروز با احتساب ثبت‌ها و برنامه پیشنهادی · {faInt(day.used)} از{' '}
              {faInt(limits.minutes)} دقیقه و {money(day.spent)} از {money(limits.budget)}
            </p>
            <p>
              فروش روزانه لازم از مانده ابتدای روز و روزهای تقویمی به دست می‌آید. این مقدار می‌تواند با سهم
              پایان امروز در برنامه اصلی فرق کند. فروش امروز فقط یک بار کسر می‌شود.
            </p>
            <p>
              برای برآورد، دست‌کم ۱۰ اجرا و ۲ خرید مرتبط لازم است. فقط اجرای اضافه بر روال هفته اخیر سهم
              می‌گیرد. خرید مرتبط در همان روز با یک ارتباط یا کالای مکمل شمرده می‌شود. فروش کمپین هم‌زمان کنار
              گذاشته می‌شود. این ارقام تخمینی‌اند و اثر قطعی اقدام را نشان نمی‌دهند.
            </p>
            <p>
              هزینه هر ارتباط {money(limits.contactCost)} و هر پیشنهاد مکمل {money(limits.addonCost)} فرض شده
              است. در شرایط فروشگاه می‌توانی این ارقام را تغییر دهی.
            </p>
          </details>
          <details>
            <summary>اگر همین روند ادامه یابد، در پایان دوره چقدر کم می‌آوریم؟</summary>
            <small>
              این سناریو میانگین شش روز بعد از امروز را برای روزهای باقیمانده ثابت فرض می‌کند. در صورت داده کم
              یا خطای زیاد، فقط دو هفته گذشته مبنای مقایسه‌اند. برآورد بلندمدت قطعی نیست.
            </small>
            {(
              [
                ['درآمد', p.sales],
                ['سود', p.profit],
              ] as const
            ).map(
              ([label, v]) =>
                v && (
                  <p key={label}>
                    {label} با ادامه مبنای فعلی · {money(v.gap)}، با هفته پیش از آن · {money(v.otherGap)}
                  </p>
                ),
            )}
            <p>
              اگر روند عوض شود، عددها هم تغییر می‌کنند. با هر بار باز کردن صفحه، برنامه دوباره محاسبه می‌شود.
            </p>
          </details>
        </>
      )}
      {alt && (
        <details open={!!day.residual}>
          <summary>راه‌های دیگر برای هدف دوره</summary>
          <p>این برآوردها را به سهم امروز اضافه نکن. مشتری، کالا یا بازه اجرا ممکن است مشترک باشد.</p>
          {alt.messages && (
            <p>
              بررسی {faInt(alt.messages.count)} پیشنهاد پیام · فروش احتمالی {money(alt.messages.revenue)} ·
              هزینه {money(alt.messages.cost)} · سود احتمالی {money(alt.messages.profit)}
            </p>
          )}
          {alt.stock && (
            <p>
              تأمین {faInt(alt.stock.items.length)} قلم · سرمایه لازم {money(alt.stock.cost)} · فروش احتمالی{' '}
              {money(alt.stock.revenue)} · فروش در سناریوی تقاضای کمتر {money(alt.stock.downside.revenue)}
            </p>
          )}
          {!alt.stock && !alt.messages && (
            <p>در محدوده منابع و زمان باقی‌مانده، گزینه عددی دیگری تأیید نشد.</p>
          )}
          <Link href={alt.href}>بررسی جزئیات و منابع در تصمیم‌های هدف ←</Link>
        </details>
      )}
    </section>
  );
}
