import Link from 'next/link';
import { revalidatePath } from 'next/cache';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf, businessToday } from '@/lib/as-of';
import { faInt as n, faToman } from '@/lib/format';
import { focus, tasks } from '@/modules/acquisition/focus';
import { modes } from '@/modules/acquisition/adaptive';
const labels = { done: 'انجام شد', helpful: 'مفید بود', blocked: 'مانع داشتم', failed: 'بی‌نتیجه بود' };
async function record(form: FormData) {
  'use server';
  const c = await getSessionClaims('/');
  const task = String(form.get('task')),
    result = String(form.get('result'));
  if (
    c?.seller_role !== 'owner' ||
    !Object.hasOwn(tasks, task) ||
    !Object.hasOwn(labels, result) ||
    form.get('day') !== businessToday() ||
    businessToday() !== analyticsAsOf()
  )
    return;
  await withTenant(c, (db) =>
    db.query(
      'insert into public.growth_steps(task,result) values($1,$2) on conflict(seller_id,day,task) do update set result=excluded.result',
      [task, result],
    ),
  );
  for (const page of ['/', '/growth', '/acquisition/plan', '/value']) revalidatePath(page);
}
export function Focus({ data }: { data: Awaited<ReturnType<typeof focus>> }) {
  const { day, first, others, seen, history, m, rates, windowDays, steps, age } = data;
  const days = new Set(steps.filter((s) => s.result === 'done' || s.result === 'helpful').map((s) => s.age))
    .size;
  const setup = [
    'تعیین هدف',
    'ثبت یا ورود فروش',
    'ثبت منبع آشنایی',
    m.mode === 'project' ? 'ثبت مبلغ و موعد تصمیم' : 'انتخاب یک همکار',
    'پیگیری استعلام',
    'تکمیل هزینه',
    'مرور نتیجه',
  ];
  const fix = !m.orders
    ? 'سابقه فروش را وارد کن.'
    : m.linked * 2 < m.orders
      ? 'برای فروش بعدی شناسه مشتری را با رضایت او ثبت کن.'
      : rates.leads < 15
        ? 'استعلام را با شناسه مشتری ثبت کن تا به خرید وصل شود.'
        : 'هزینه آخرین مسیر معرفی را کنترل کن.';
  return (
    <section className="card card-body" aria-label="اولویت مشترک رشد">
      <small>
        {modes[m.mode]} · حدود {n(first.minutes)} دقیقه
      </small>
      {steps.some((s) => s.age === 0 && s.task !== first.key) && (
        <p role="status">
          ثبت امروز ·{' '}
          {steps
            .filter((s) => s.age === 0 && s.task !== first.key)
            .map((s) => tasks[s.task][0] + ' (' + labels[s.result] + ')')
            .join('، ')}
        </p>
      )}
      <h2>{tasks[first.key][0]}</h2>
      <p>{first.why}</p>
      {first.value != null && (
        <p>
          میانگین مشاهده‌شده برای {n(first.sample)}{' '}
          {first.key === 'return'
            ? 'مخاطب در ۱۴ روز بعد از تماس، پیش از هزینه تماس'
            : 'متقاضی برنامه‌های ارزیابی‌شده، بعد از هزینه‌های ثبت‌شده'}{' '}
          · {faToman(first.value)} برای هر نفر. نتیجه آینده تضمین نمی‌شود.
        </p>
      )}
      {first.key === 'check' && steps.some((s) => s.age === 0 && s.result === 'done') && (
        <p>کار امروز ثبت شد. تا تغییر شرایط آن را دوباره پیشنهاد نمی‌کنیم.</p>
      )}
      <Link className="btn btn-primary" href={tasks[first.key][1]}>
        شروع کار
      </Link>
      <p>
        خرید اول تا {n(windowDays)} روز از استعلام ·{' '}
        {rates.leads ? n(rates.won) + ' از ' + n(rates.leads) : 'هنوز گروه کامل نداریم'} ·{' '}
        <Link href="/value">ارزش اقتصادی</Link>
      </p>
      {rates.leads < 15 || m.thin || m.linked * 2 < m.orders ? (
        <p>اطمینان محدود · {fix}</p>
      ) : (
        <small>فقط استعلام‌های دارای فرصت کامل خرید شمرده می‌شوند.</small>
      )}
      {day === businessToday() && (
        <details open={!!seen}>
          <summary>{seen ? 'ثبت امروز · ' + labels[seen.result] : 'ثبت نتیجه یا مانع'}</summary>
          <form action={record}>
            <input type="hidden" name="task" value={first.key} />
            <input type="hidden" name="day" value={day} />
            {Object.entries(labels).map(([v, l]) => (
              <button name="result" key={v} value={v} className="btn">
                {l}
              </button>
            ))}
          </form>
        </details>
      )}
      <details>
        <summary>
          {age < 7
            ? 'شروع هفت‌روزه · روز ' + n(age + 1) + ' · ' + n(days) + ' روز اجرا'
            : 'دلیل انتخاب و گزینه‌های بعدی'}
        </summary>
        {age < 7 && (
          <ol>
            {setup.map((x, i) => (
              <li key={x}>{i === age ? <strong>{x}</strong> : x}</li>
            ))}
          </ol>
        )}
        <p>
          فاصله پس از برآورد خرید قبلی · فروش {faToman(data.rest)} · سود {faToman(data.net)}. موعد پاسخ و خطر
          هزینه اولویت دارند. زمان تقریبی و تجربه ۱۴ روز اخیر در ترتیب کارهای بعدی اثر دارند. برای مقایسه
          پیگیری و جذب، از پنج مشاهده به بالا، مانده هر نفر نسبت به زمان و اطمینان نمونه هم اثر دارد.
        </p>
        <p>
          نظر شما درباره این کار · {n(history.filter((x) => x.result === 'helpful').length)} مفید از{' '}
          {n(history.length)} ثبت. این نظر اثبات فروش نیست.
        </p>
        {others.map((x) => (
          <p key={x.key}>
            <Link href={tasks[x.key][1]}>{tasks[x.key][0]}</Link> · {x.why}
          </p>
        ))}
      </details>
    </section>
  );
}
