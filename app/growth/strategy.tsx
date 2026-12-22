import Link from 'next/link';
import { faInt, faDate } from '@/lib/format';
import { Hidden, Submit } from './session';
import { saveGrowth } from './actions';
import { plusDays } from '@/lib/coaching.mjs';
import { strategy, residual, launch, zeroReasons } from '@/lib/growth-strategy';
import type { growthContext, Journal } from '@/modules/coaching';
import css from './growth.module.css';

type Context = Awaited<ReturnType<typeof growthContext>> & { j: Journal };
const amount = (n: number) => faInt(n) + ' تومان';
export function Strategy({ data, today, store }: { data: Context; today: string; store: string }) {
  const { day, board, j } = data;
  if (!day)
    return (
      <p className="notice">
        <Link href="/goal">برای سنجش توان فروشگاه، هدف اصلی را مشخص کن.</Link>
      </p>
    );
  const audit = day.pace.forecast?.coverage;
  const s = strategy(day.pace, today, day.guard);
  const balance = board && residual(board);
  const selected = !j.active && board && balance && board.date === today ? launch(board.best) : [];
  const root = data.roots.find((x) => x.strength >= 2);
  return (
    <section className={'card card-body ' + css.group} id="growth-strategy">
      <h2>آیا سرعت رشد لازم را تجربه کرده‌ای؟</h2>
      {audit && (
        <>
          <p>
            از ۱۳ هفته تقویمی، {faInt(audit.before)} هفته پیش از شروع یا بدون سابقه کامل،{' '}
            {faInt(audit.incomplete)} هفته ناقص و{' '}
            {faInt(audit.zero.filter((x) => x.reason !== 'missing').length)} هفته با فروش صفر بوده است.
          </p>
          {today === day.pace.date && Object.keys(j.profile.zeroWeeks ?? {}).length > 0 && (
            <details>
              <summary>اصلاح توضیحات قبلی پس از تغییر تاریخ یا ثبت فاکتور</summary>
              <form action={saveGrowth} className={css.form}>
                <Hidden store={store} revision={j.revision} op="zeroWeek" />
                <input type="hidden" name="date" value={today} />
                <input type="hidden" name="reason" value="reset" />
                <label>
                  <input required type="checkbox" /> همه توضیحات دستی هفته‌های بدون فروش پاک شوند. فاکتورها و
                  تعطیلات تقویم محفوظ می‌مانند.
                </label>
                <Submit label="بازگشت به داده‌های ثبت‌شده" />
              </form>
            </details>
          )}
          {!!audit.zero.length && (
            <details>
              <summary>بررسی علت هفته‌های بدون فروش</summary>
              <p>
                صفر واقعی، تعطیلی و توقف در زمان تقویمی هدف حساب می‌شوند. اگر علت معلوم نیست، افت تقاضا فرض
                نمی‌شود. ثبت ناقص، ارزیابی را تا رفع ابهام متوقف می‌کند.
              </p>
              {audit.zero.map((w) => (
                <div key={w.start} className={css.tile}>
                  <b>
                    {faDate(w.start)} تا {faDate(plusDays(w.start, 6))} ·{' '}
                    {w.reason === 'unknown' ? 'علت نامشخص' : zeroReasons[w.reason]}
                  </b>
                  {today === day.pace.date && (
                    <form action={saveGrowth} className={css.form}>
                      <Hidden store={store} revision={j.revision} op="zeroWeek" />
                      <input type="hidden" name="date" value={today} />
                      <input type="hidden" name="start" value={w.start} />
                      <label>
                        وضعیت تمام هفت روز
                        <select name="reason" defaultValue="" required>
                          <option value="" disabled>
                            انتخاب کن
                          </option>
                          {Object.entries(zeroReasons).map(([k, v]) => (
                            <option key={k} value={k}>
                              {v}
                            </option>
                          ))}
                          <option value="clear">حذف توضیح مالک</option>
                        </select>
                      </label>
                      <Submit label="ثبت وضعیت هفته" />
                    </form>
                  )}
                </div>
              ))}
            </details>
          )}
        </>
      )}
      {s ? (
        <>
          <p>{s.advice}</p>
          {s.goals.map((g) => (
            <div className={css.tile} key={g.key}>
              <b>
                {g.key === 'sales' ? 'درآمد' : 'سود'} لازم در هر هفت روز · {amount(g.required)}
              </b>
              <p>
                سومین هفته برتر {amount(g.reference)} · رسیدن به این سطح در {faInt(g.hits)} هفته از{' '}
                {faInt(s.n)} هفته معتبر
              </p>
            </div>
          ))}
          {s.goals.length === 2 && <p>تحقق هم‌زمان هر دو سطح در {faInt(s.joint)} هفته</p>}
          <small>
            مبنای مقایسه، مانده هدف تا {faDate(day.pace.end)} و هفته‌های تقویمی معتبر در ۹۱ روز گذشته است.
            تفاوت فصل و تغییر قیمت می‌تواند مقایسه را تغییر دهد.
          </small>
        </>
      ) : (
        <p>
          {day.guard ||
            audit?.blocked ||
            'برای قضاوت، دست‌کم هشت هفته فروش معتبر، پیش‌بینی قابل اتکا، اطلاعات امروز و هفت روز فرصت لازم است.'}
        </p>
      )}
      <Link href="/goal">بازبینی مبلغ و دوره هدف ←</Link>
      <Link href="#growth-path">
        {j.profile.path
          ? 'مرور مسیر ۹۰ روزه «' + j.profile.path.title + '»'
          : 'انتخاب شاخص و هدف مسیر ۹۰ روزه'}{' '}
        ←
      </Link>
      {selected.length > 0 && balance ? (
        <>
          <h3>ترتیب کار امروز</h3>
          <p>
            بر اساس سود محتاطانه به ازای هر دقیقه در برنامه منتخب. پیش از اجرا، فرض‌ها را بررسی و تعهد را ثبت
            کن.
          </p>
          {selected.map((row, i) => (
            <div key={row.key} className={css.tile}>
              <b>
                {faInt(i + 1)}. {row.title} · {faInt(row.minutes)} دقیقه
              </b>
              <p>
                {row.step} {row.source === 'owner' ? 'برآورد مالک است.' : ''}
              </p>
              <Link href={row.key === 'daily' ? '#daily' : row.href}>بررسی اقدام ←</Link>
            </div>
          ))}
          <p>
            کسری برآوردی هفته پس از برنامه · فروش {amount(balance.sales)} و سود در حالت محتاطانه{' '}
            {amount(balance.profit)}. بودجه اجرای باقی‌مانده {amount(balance.cash)} و سرمایه خرید باقی‌مانده{' '}
            {amount(balance.capital)}.
          </p>
          <Link href={selected.length === 1 && selected[0].key === 'daily' ? '#daily' : '#action-board'}>
            بررسی و ثبت تعهد ←
          </Link>
        </>
      ) : !j.active && root && !day.guard && day.pace.date === today ? (
        <p>
          قبل از هزینه، فرض «{root.title}» را بررسی کن. {root.test}{' '}
          <Link href={root.href}>بررسی شواهد ←</Link>
        </p>
      ) : null}
    </section>
  );
}
