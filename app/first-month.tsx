import Link from 'next/link';
import { revalidatePath } from 'next/cache';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { guarded } from '@/lib/flash';
import { faInt as n } from '@/lib/format';
import { trades, concerns, tasks, type readStart } from '@/modules/acquisition/first-month';

async function save(store: string, day: string, task: string | null, form: FormData) {
  'use server';
  return guarded(async () => {
    const c = await getSessionClaims('/');
    if (
      c?.seller_role !== 'owner' ||
      c.seller_id !== store ||
      day !== businessToday() ||
      day !== analyticsAsOf()
    )
      throw Error('روز یا فروشگاه تغییر کرده است. صفحه را تازه کن.');
    await withTenant(c, async (db) => {
      if (task) {
        const result = String(form.get('result'));
        if (!Object.hasOwn(tasks, task) || !['done', 'blocked', 'later'].includes(result))
          throw Error('نتیجه معتبر نیست.');
        await db.query(
          `insert into public.first_month(task,result) values($1,$2)
      on conflict(seller_id,day) do update set task=excluded.task,result=excluded.result
      where first_month.result is null`,
          [task, result],
        );
      } else {
        const trade = String(form.get('trade')),
          concern = String(form.get('concern')),
          minutes = Number(form.get('minutes'));
        if (
          !Object.hasOwn(trades, trade) ||
          !Object.hasOwn(concerns, concern) ||
          ![1, 3, 5].includes(minutes)
        )
          throw Error('گزینه‌ها را بررسی کن.');
        await db.query(
          `insert into public.first_month(trade,concern,minutes) values($1,$2,$3)
      on conflict(seller_id,day) do update set trade=excluded.trade,concern=excluded.concern,minutes=excluded.minutes`,
          [trade, concern, minutes],
        );
      }
    });
    revalidatePath('/', 'layout');
  });
}
type Start = NonNullable<Awaited<ReturnType<typeof readStart>>>;
export function FirstMonth({ data: d, store, day }: { data: Start; store: string; day: string }) {
  const { action: a, f, today } = d;
  return (
    <section className="card card-body daily-focus" aria-label="اولویت مشترک رشد">
      <small>
        شروع ساده · {d.stage}
        {a ? ' · ' + n(a.minutes) + ' دقیقه' : ''}
      </small>
      {a ? (
        <>
          <h2>یک کار برای امروز</h2>
          <p>{a.text}</p>
          <Link className="btn btn-primary" href={a.href}>
            {a.label}
          </Link>
          <form className="inline-form" action={save.bind(null, store, day, a.key)}>
            <button className="btn" name="result" value="done">
              انجام دادم
            </button>
            <button className="btn" name="result" value="blocked">
              نشد
            </button>
            <button className="btn" name="result" value="later">
              امروز وقت ندارم
            </button>
          </form>
        </>
      ) : (
        <p role="status">
          {today?.result === 'done'
            ? 'کار امروزت ثبت شد. فعلاً روی فروش تمرکز کن.'
            : today?.result === 'blocked'
              ? 'مانع ثبت شد. چند روز این کار را تکرار نمی‌کنیم.'
              : 'امروز کار دیگری لازم نیست.'}
        </p>
      )}
      {d.help && (
        <p>
          <Link href="/growth#human">برای رفع مانع از پشتیبان کمک بگیر</Link>
        </p>
      )}
      <p>
        {!f.orders && !f.leads && !d.done ? (
          'از همین امروز شروع کن. هیچ فایل یا سابقه‌ای لازم نیست.'
        ) : (
          <>
            ۳۰ روز اخیر · {n(f.orders)} فروش، {n(f.leads)} درخواست، {n(f.followed)} درخواست پیگیری‌شده و{' '}
            {n(d.done)} روز انجام کار
          </>
        )}
      </p>
      {f.stock + f.price > 0 && (
        <small>
          علت‌های ثبت‌شده · ناموجود {n(f.stock)} · قیمت {n(f.price)}
        </small>
      )}
      <details className="home-more">
        <summary>پیشنهاد را برای من تنظیم کن</summary>
        <form className="stack-form" action={save.bind(null, store, day, null)}>
          {d.fixed === 'other' ? (
            <label>
              کارت چیه؟
              <select name="trade" defaultValue={d.trade}>
                {Object.entries(trades).map(([v, l]) => (
                  <option key={v} value={v}>
                    {l}
                  </option>
                ))}
              </select>
            </label>
          ) : (
            <input type="hidden" name="trade" value={d.fixed} />
          )}
          <label>
            بیشتر نگران چی هستی؟
            <select name="concern" defaultValue={d.concern}>
              {Object.entries(concerns).map(([v, l]) => (
                <option key={v} value={v}>
                  {l}
                </option>
              ))}
            </select>
          </label>
          <label>
            چقدر وقت داری؟
            <select name="minutes" defaultValue={d.minutes}>
              {[1, 3, 5].map((t) => (
                <option key={t} value={t}>
                  {n(t)} دقیقه
                </option>
              ))}
            </select>
          </label>
          <button className="btn">ذخیره انتخاب‌ها</button>
        </form>
      </details>
      {!d.hasGoal && (
        <small>
          {d.ready ? 'حالا سابقه اولیه برای مرور فروش داری. ' : 'فعلاً هدف، انجام همین کار کوتاه است. '}
          <Link href="/goal">{d.ready ? 'بررسی هدف فروش' : 'هدف مالی دلخواه (اختیاری)'}</Link>
        </small>
      )}
    </section>
  );
}
