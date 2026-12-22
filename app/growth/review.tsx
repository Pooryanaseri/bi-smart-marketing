import { faDate, faInt } from '@/lib/format';
import { toman } from '@/lib/explain.mjs';
import { metrics } from '@/lib/growth-guidance';
import { assess, habitEvidence, campaignResult, type Observation } from '@/lib/growth-review';
import type { Journal, Plan, Past } from '@/modules/coaching';
import type { CampaignSignal } from '@/modules/coaching/events';
import { saveGrowth } from './actions';
import { Hidden, Submit } from './session';
import css from './growth.module.css';

const num = (n: number | null) => (n == null ? 'نامشخص' : faInt(n));
export function PathCard({ j, store, current }: { j: Journal; store: string; current?: Observation }) {
  const { path: p, previousPaths: past } = j.profile;
  const fields = { store, revision: j.revision };
  const linked = j.history.filter((a) => p && a.path?.id === p.id);
  return (
    <details id="growth-path" className="card card-body" open={!!p}>
      <summary>مسیر ۹۰ روزه {p && ' · ' + p.title}</summary>
      {p ? (
        <div className={css.group}>
          <p>
            {metrics[p.metric]} در یک هفته · تا {faDate(p.due)}
          </p>
          <div className={css.grid}>
            <div className={css.tile}>
              شروع<strong>{num(p.initial)}</strong>
            </div>
            <div className={css.tile}>
              تا {current && faDate(current.asOf)}
              <strong>{num(current?.amount ?? null)}</strong>
            </div>
            <div className={css.tile}>
              هدف<strong>{faInt(p.threshold)}</strong>
            </div>
          </div>
          {current?.reason && <small>{current.reason}</small>}
          {j.active?.path?.id === p.id && <p>در حال اجرا · {j.active.action}</p>}
          <details>
            <summary>برنامه‌های مرتبط در سوابق اخیر · {faInt(linked.length)}</summary>
            {linked.map((x, i) => (
              <p key={i}>
                {faDate(x.closed)} · {x.action} · {x.review.lesson}
              </p>
            ))}
          </details>
          {j.active?.path?.id !== p.id && (
            <details>
              <summary>جمع‌بندی و پایان مسیر</summary>
              <form action={saveGrowth} className={css.form}>
                <Hidden {...fields} op="finishPath" />
                <label>
                  چه چیزی را در مسیر بعدی حفظ می‌کنی؟
                  <textarea name="lesson" required minLength={3} maxLength={300} />
                </label>
                <small>
                  در صورت پایان زودهنگام، آخرین هفته کامل در مسیر ثبت می‌شود. بدون داده کافی، عدد پایان نامشخص
                  می‌ماند.
                </small>
                <Submit label="بستن مسیر و نگهداری تجربه" />
              </form>
            </details>
          )}
        </div>
      ) : j.active ? (
        <p>پس از مرور برنامه فعلی می‌توانی یک مسیر تازه بسازی.</p>
      ) : (
        <form action={saveGrowth} className={css.form}>
          <Hidden {...fields} op="path" />
          <p>
            یک هدف برای هفته پایانی مسیر انتخاب کن. هر بار می‌توانی یک برنامه کوتاه به این هدف وصل کنی. هدف
            اصلی فروشگاه دست‌نخورده می‌ماند.
          </p>
          <label>
            تا سه ماه دیگر چه تغییری می‌خواهم؟
            <input name="title" minLength={3} maxLength={160} required />
          </label>
          <div className={css.grid}>
            <label>
              معیار هفته پایانی
              <select name="metric">
                {Object.entries(metrics).map(([k, v]) => (
                  <option key={k} value={k}>
                    {v}
                  </option>
                ))}
              </select>
            </label>
            <label>
              حد مطلوب
              <input name="threshold" inputMode="numeric" pattern="[0-9۰-۹٠-٩٬,]+" maxLength={20} required />
            </label>
          </div>
          <Submit label="شروع مسیر ۹۰ روزه" />
        </form>
      )}
      {past?.map((x) => (
        <details key={x.id}>
          <summary>
            {x.title} · بسته شده در {faDate(x.closed)}
          </summary>
          <p>
            {metrics[x.metric]} · شروع {num(x.initial)} · پایان {num(x.final)} · هدف {faInt(x.threshold)}
          </p>
          <p>{x.lesson}</p>
        </details>
      ))}
    </details>
  );
}
export function Result({ a, end }: { a: Plan; end?: Observation }) {
  if (!a.metric || !a.initial || !end) return null;
  const r = assess(a, end);
  return (
    <div className={css.tile}>
      <b>سنجش با هفته‌های کامل · {metrics[a.metric]}</b>
      <p>
        هفته تا {faDate(a.initial.asOf)} · {num(a.initial.amount)} | هفته تا {faDate(end.asOf)} ·{' '}
        {num(end.amount)}
      </p>
      {end.revisedStart && (
        <p>
          مقدار بازخوانی‌شده برای هفته شروع · {num(end.revisedStart.amount)} · سود{' '}
          {num(end.revisedStart.profit)} تومان
        </p>
      )}
      {r.eligible && (
        <p>
          تغییر · {num(r.delta)} · سود هفته از {num(a.initial.profit)} به {num(end.profit)} تومان
        </p>
      )}
      <p>
        {a.portfolio
          ? 'امتیاز نهایی برنامه به درآمد و سود اقتصادی پس از هزینه و زمان، در مقایسه با مبنای پذیرش بستگی دارد.'
          : r.eligible && a.metric === 'weeklyProfit' && a.minuteValue != null
            ? 'این ارقام سود فاکتورها هستند. ارزیابی نهایی سود به ثبت هزینه و زمان اجرا وابسته است.'
            : r.reason}
      </p>
      <small>
        {a.period !== 'day' && end.asOf < a.due
          ? 'برای ثبت نتیجه کامل تا روز بعد از موعد صبر کن. بستن زودتر در پیشنهاد تکرار روش لحاظ نمی‌شود. '
          : ''}
        این مقایسه تغییر هم‌زمان فروشگاه را نشان می‌دهد. اثر جداگانه اقدام هنوز مشخص نیست.
      </small>
    </div>
  );
}
export function CampaignCard({ c }: { c: CampaignSignal }) {
  const r = campaignResult(c);
  return (
    <div className={css.tile}>
      <b>
        {c.name} · {faDate(c.started)}
      </b>
      <p>
        گروه اقدام {num(c.treated)} نفر · گروه مقایسه {num(c.control)} نفر · حداقل هر گروه {num(c.minimum)}
      </p>
      <p>{r.reason}</p>
      {r.valid && (
        <>
          <p>
            تفاوت برآوردی سود · {toman(c.profit!)} · بازه ۹۵٪ از {toman(c.low!)} تا {toman(c.high!)}
          </p>
          {c.revenue != null &&
            c.revenueLow != null &&
            c.revenueHigh != null &&
            c.revenueLow <= c.revenue &&
            c.revenue <= c.revenueHigh && (
              <p>
                درآمد اضافه برآوردی کالا · {toman(c.revenue)} · بازه ۹۵٪ از {toman(c.revenueLow)} تا{' '}
                {toman(c.revenueHigh)}
              </p>
            )}
        </>
      )}
    </div>
  );
}
export function Practice({ history }: { history: Past[] }) {
  if (!history.length) return null;
  return (
    <details className="card card-body">
      <summary>روند عادت‌ها از روی سوابق</summary>
      <p>
        شش دوره اخیر در کنار شش دوره قبل. عددها تعداد دوره‌هایی را نشان می‌دهند که رفتار در آن ثبت شده است.
      </p>
      {habitEvidence(history).map((v) => (
        <p key={v.name}>
          <b>{v.name}</b> · اخیر {faInt(v.hits)} از {faInt(v.total)}{' '}
          {v.prior ? ' · پیشین ' + faInt(v.previous) + ' از ' + faInt(v.prior) : ''}
        </p>
      ))}
    </details>
  );
}
