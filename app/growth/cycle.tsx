import { weekNeed } from '@/lib/growth-target';
import Link from 'next/link';
import { faInt, faDate } from '@/lib/format';
import { habits, practiceResults, cycleStats, cycleAdvice } from '@/lib/growth-cycle';

import type { growthContext, Journal, Plan } from '@/modules/coaching';
import css from './growth.module.css';

type Context = Awaited<ReturnType<typeof growthContext>> & { j: Journal };
const cash = (n: number) => faInt(n) + ' تومان';
const pct = (v: number) => faInt(Math.round(v * 100)) + '٪';
export function Cycle({ data: d, today }: { data: Context; today: string }) {
  const { j, manager: m, day, drivers } = d,
    a = j.active,
    last = j.history[0];
  const f = day?.pace.forecast,
    stats = cycleStats(j.history, today);
  const root = d.roots.find((v) => v.strength > 0);
  const review = a && (a.due < today || a.done >= a.target);
  const target = !d.snapshot.target && !d.snapshot.profitGoal;
  const route = a
    ? ['#commit', review ? 'مرور نتیجه و ثبت آموخته‌ها' : 'ادامه تعهد و ثبت پیشرفت']
    : target
      ? ['/goal', 'تعیین هدف درآمد یا سود']
      : day?.guard
        ? ['#why', 'بررسی مانع و کیفیت ثبت']
        : d.board?.best.rows.length && d.board.best.rows[0].key !== 'daily'
          ? ['#action-board', 'بررسی برنامه هفتگی']
          : day?.lines.length
            ? ['#daily', 'بررسی پیشنهاد امروز']
            : ['#commit', 'طراحی برنامه با مربی'];
  const stages = ['هدف', 'تشخیص', 'برآورد', 'انتخاب', 'تعهد', 'اجرا', 'سنجش', 'یادگیری'];
  const index = a
    ? review
      ? 6
      : a.done
        ? 5
        : 4
    : target
      ? 0
      : last?.closed === today
        ? 7
        : day?.guard
          ? 1
          : day?.pace.uncertain
            ? 2
            : 3;
  return (
    <section id="cycle" className={'card card-body ' + css.group}>
      <div className={css.row}>
        <h2>چرخه رشد فروشگاه</h2>
        <Link className="btn btn-primary" href={route[0]}>
          {route[1]}
        </Link>
      </div>
      <div className={css.row}>
        {stages.map((s, i) =>
          i === index ? (
            <strong key={s} aria-current="step" className={css.tip}>
              {s}
            </strong>
          ) : (
            <span key={s}>{s}</span>
          ),
        )}
      </div>
      {a ? (
        <p>
          تعهد فعلی · {cycleAdvice(a)} · {faInt(a.done)} از {faInt(a.target)} تا {faDate(a.due)} به مسئولیت{' '}
          {a.responsible}
        </p>
      ) : (
        last && (
          <p>
            از مرور قبل · {last.review.lesson} {m.change}
          </p>
        )
      )}
      {!!m.observations.length && (
        <details>
          <summary>الگوهای ثبت‌شده در اجرای تعهدها</summary>
          {m.observations.map((o) => (
            <p key={o.habit}>
              {o.reason} · {faInt(o.n)} بار. {o.exercise}
            </p>
          ))}
          <small>
            تا هشت مرور اخیر با موعد متمایز در ۹۰ روز. این الگوها درباره رفتار ثبت‌شده‌اند و شخصیت فرد را
            تعیین نمی‌کنند.
          </small>
        </details>
      )}
      {root && (
        <p>
          فرضیه قابل بررسی · {root.title}، {root.test}
        </p>
      )}
      {d.steps.length > 0 && (
        <Link href="#goal-options">مقایسه راه‌های دیگر رسیدن به هدف · {faInt(d.steps.length)} گزینه</Link>
      )}
      {drivers.length > 0 && (
        <details>
          <summary>سهم عوامل در تغییر فروش دو هفته</summary>
          {drivers.map((r) => (
            <p key={r.name}>
              {r.name} · {cash(r.amount)}{' '}
              {r.amount < 0 ? ' · ' + faInt(r.share) + '٪ از مجموع عوامل کاهنده' : ''}
            </p>
          ))}
          <small>
            اثر مشترک تعداد و مبلغ بین هر دو عامل تقسیم شده است. این تفکیک عددی علت تغییر را ثابت نمی‌کند.
          </small>
        </details>
      )}
      {f && (
        <div className={css.tile}>
          <b>پیش‌بینی امروز · {faDate(day!.pace.date)}</b>
          {f.holiday && <p>تعطیلی در تقویم فروشگاه ثبت شده است.</p>}
          {f.alarm && <p role="status">{f.alarm}</p>}
          {(['sales', 'profit'] as const).map((k) => {
            const r = f[k];
            return (
              <div key={k}>
                <strong>{k === 'sales' ? 'فروش کالا' : 'سود فاکتور'} · </strong>
                {!r ? (
                  'سابقه کافی یا بهای قابل اتکا نداریم.'
                ) : (
                  <>
                    {r.weak ? 'برآورد نامطمئن، فقط برای بررسی' : cash(r.point)} · {r.name}
                    {r.shift && (
                      <p role="status">
                        {r.shift === 'down' ? 'افت' : 'رشد'} پایدار در سابقه اخیر دیده شد. تغییر ساعت کار،
                        قیمت و کامل بودن ثبت فروش را بررسی کن.
                      </p>
                    )}
                    <p>
                      بازه تجربی {cash(r.lo)} تا {cash(r.hi)} · خطای وزنی {pct(r.wape)} در برابر {pct(r.base)}{' '}
                      برای میانگین هفته قبل، طی {faInt(r.n)} روز آزمون
                    </p>
                  </>
                )}
              </div>
            );
          })}
          {(!f.sales || f.sales.weak || (f.weekly && f.weekly.probability < 0.5)) &&
            (f.weekly ? (
              <div className={css.tip}>
                <b>برنامه هفت روز آینده · {f.weekly.method}</b>
                {f.weekly.irregular && (
                  <p>
                    فروش کم‌تکرار است و هفته‌های بدون فروش یا فاکتورهای بزرگ می‌توانند برآورد را منحرف کنند.
                    برنامه را با سفارش قطعی بسنج.
                  </p>
                )}
                <p>
                  در {faInt(f.weekly.observed)} روز قابل بررسی، {faInt(f.weekly.sold)} روز فروش داشتیم.
                  فراوانی فروش {pct(f.weekly.probability)} و میانگین مبلغ در روزهای فروش {cash(f.weekly.size)}{' '}
                  بود.
                </p>
                <p>
                  {f.weekly.weak ? (
                    'سابقه یا دقت هفتگی هم کافی نیست. یکی از درخواست‌های بی‌پاسخ را بدون هزینه بررسی کن و روزهای تعطیل را از روزهای بدون مشتری جدا ثبت کن.'
                  ) : (
                    <>
                      برآورد برای {faInt(f.weekly.open)} روز باز · {cash(f.weekly.sales)}. دامنه بر پایه
                      بیشترین خطای اخیر {cash(f.weekly.low)} تا {cash(f.weekly.high)}.
                      {f.weekly.profit != null &&
                        ' سناریوی سود با حاشیه اخیر ' +
                          cash(f.weekly.profit) +
                          '، بدون اعتبارسنجی مستقل سود.'}
                      {day &&
                        day.pace.days >= 7 &&
                        day.pace.sales &&
                        ' سهم متناسب هفته از مانده هدف ' +
                          cash(weekNeed(day.pace.sales, day.pace.today, day.pace.days).quota) +
                          ' است.'}
                    </>
                  )}
                </p>
                <small>
                  {faInt(f.weekly.n)} هفته آزمون مجزا{' '}
                  {f.weekly.wape != null &&
                    f.weekly.base != null &&
                    ' · خطا ' +
                      pct(f.weekly.wape) +
                      ' در برابر ' +
                      pct(f.weekly.base) +
                      ' با تکرار هفته قبل.'}{' '}
                  این سناریو مجوز هزینه یا وعده فروش روزانه نیست.
                </small>
              </div>
            ) : (
              <p>
                برای مقایسه هفتگی هم سابقه کافی نداریم. اول ثبت فروش، تعطیلی و درخواست‌های بی‌پاسخ را بررسی
                کن.
              </p>
            ))}
          {day?.pace.uncertain && (
            <p>
              برای هدف جاری، به برآورد عددی تکیه نمی‌کنیم. مانده واقعی هدف را ببین و فقط اقدام کم‌ریسک را
              بررسی کن.
            </p>
          )}
          <details>
            <summary>روش سنجش و حدود استفاده</summary>
            <p>
              هفت روش با داده‌های گذشته مقایسه می‌شوند. تا ۲۸ روز پایانی برای آزمون جدا می‌ماند. بازه از خطای
              مطلق روزهای آزمون در صدک ۸۰ ساخته می‌شود و تضمین نیست. خطای بیش از ۶۰٪، انحراف میانگین بیش از
              ۲۵٪ یا خطای بیش از پنج واحد درصد بدتر از مبنا، مانع اتکا به عدد است. پس از تشخیص تغییر پایدار،
              دست‌کم هفت روز دیگر برای سنجش دوباره لازم است.
            </p>
            <Link href="/forecast">مشاهده روند هفتگی و پیش‌بینی کالاها</Link>
          </details>
        </div>
      )}
      <div className={css.tip}>
        <b>تمرین مدیر · {habits[a?.practice?.key ?? m.key][0]}</b>
        <p>{a?.practice?.task ?? m.prompt}</p>
        {a?.practice && <p>{m.question}</p>}
        <small>{m.summary} این راهنما از سابقه اجرا و پاسخ‌های خودت استفاده می‌کند.</small>
      </div>
      {d.segments.length > 0 && (
        <details>
          <summary>الگوی خرید در گروه مشتری، زمان و کالا</summary>
          <p>
            تا ۱۸۰ روز گذشته، با حذف هفت روز آخر برای مشاهده خریدهای دیرتر. حداقل سه روز و پنج اجرای مؤثر لازم
            است. وزن روزهای تازه و فصل مشابه بیشتر است. خرید دیرتر جداست و به فروش برنامه اضافه نمی‌شود.
          </p>
          {d.segments.map((r) => (
            <p key={r.channel + r.label}>
              {r.label} · {faInt(r.wins)} خرید از {faInt(r.attempts)} اجرا، نرخ تعدیل‌شده {faInt(r.rate)}٪{' '}
              {r.channel === 'contacts' && '، خرید از روز دوم تا هفتم پیش از تماس بعدی ' + faInt(r.late)}
            </p>
          ))}
          <small>این تفاوت‌ها برای انتخاب موضوع آزمایش‌اند. اثر مستقل روش هنوز به مقایسه نیاز دارد.</small>
        </details>
      )}
      <details>
        <summary>نتایج چرخه‌ها و رشد مهارت‌ها در ۹۰ روز اخیر</summary>
        <p>
          از حداکثر ۴۰ مرور اخیر · {faInt(stats.executed)} تعهد کامل از {faInt(stats.reviews)} مرور.{' '}
          {stats.days
            ? faInt(stats.met) + ' روز با تحقق سهم از ' + faInt(stats.days) + ' روز قابل سنجش.'
            : 'هنوز روز قابل سنجش با هدف ثابت نداریم.'}
        </p>
        <p>
          مقایسه قابل تفسیر · {faInt(stats.verified)} از {faInt(stats.trials)}
        </p>
        {stats.latest ? (
          <p>
            آخرین مقایسه معتبر · اختلاف روزانه فروش {cash(stats.latest.sales!)} و سود پس از هزینه{' '}
            {cash(stats.latest.profit!)}. این ارقام فقط مربوط به روش آزمایش‌شده هستند.
          </p>
        ) : (
          <p>برای ادعای اثر مالی، شواهد کافی نداریم.</p>
        )}
        {m.trend.map((t) => (
          <p key={t.label}>
            {t.label} · {faInt(t.met)} تمرین با گزارش و تعهد کامل از {faInt(t.n)} مرور، {faInt(t.supported)}{' '}
            مورد با ثبت پشتیبان مستقل از متن مرور
            {t.change != null &&
              ' · تغییر سهم شواهد در سه مرور اخیر نسبت به سه مرور قبل ' + faInt(t.change) + ' واحد درصد'}{' '}
            {t.change == null &&
              t.n >= 6 &&
              ' · به علت تکرار شواهد یا هم‌پوشانی دوره‌ها، روند گزارش نمی‌شود.'}
            {t.latest && ' · ' + t.latest}
          </p>
        ))}
        <small>
          تمرین‌ها خوداظهاری‌اند. برای تأیید اجرا به ثبت مرتبط مثل شمارش رویداد، مشاهده شاخص یا پیگیری
          تاریخ‌دار نیاز است. متن تکراری یا یک موعد مشترک دو بار حساب نمی‌شود. این شواهد به تنهایی تسلط بر
          مهارت را ثابت نمی‌کنند. اجرای کامل، رسیدن به هدف فروش و اثر مستقل اقدام، جداگانه بررسی می‌شوند.
        </small>
      </details>
    </section>
  );
}
export function PracticeReview({ a }: { a: Plan }) {
  if (!a.practice) return null;
  return (
    <fieldset className={css.form}>
      <legend>بازنگری تمرین · {habits[a.practice.key][0]}</legend>
      <p>{a.practice.task}</p>
      <label>
        تمرین چطور پیش رفت؟
        <select name="practiceResult" defaultValue="unknown">
          {Object.entries(practiceResults).map(([v, label]) => (
            <option key={v} value={v}>
              {label}
            </option>
          ))}
        </select>
      </label>
      <label>
        چه کاری، در چه زمانی و با چه نتیجه‌ای انجام دادی؟ اگر تعهد کامل نشد، گزینه اجرای بخشی را انتخاب کن.
        نام مشتری را ننویس.
        <input name="practiceProof" maxLength={200} />
      </label>
      <label>
        اگر این مانع تکرار شد، دفعه بعد چه رفتاری را تغییر می‌دهی؟
        <input name="nextPractice" maxLength={200} />
      </label>
    </fieldset>
  );
}
