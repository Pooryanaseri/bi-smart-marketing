import Link from 'next/link';
import { revalidatePath } from 'next/cache';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { messageLinks, recordCall, getCallList } from '@/modules/calls';
import { quickLead, obstacles } from '@/modules/acquisition/shop-floor';
import { tasks, type focus } from '@/modules/acquisition/focus';
import { guarded } from '@/lib/flash';
import { revenueGoalAction } from './goal/revenue-action';
import { faInt } from '@/lib/format';

async function finish(store: string, day: string, task: string, id: string, version: string, f: FormData) {
  'use server';
  return guarded(async () => {
    const c = await getSessionClaims('/');
    if (
      c?.seller_role !== 'owner' ||
      c.seller_id !== store ||
      businessToday() !== day ||
      day !== analyticsAsOf()
    )
      throw Error('فروشگاه یا روز تغییر کرده است. صفحه را تازه کن.');
    await withTenant(c, async (db) => {
      const op = String(f.get('op'));
      if (task === 'due') {
        if (!(await quickLead(db, day, id, version, op)))
          throw Error('وضعیت درخواست تغییر کرد. صفحه را تازه کن.');
      } else if (
        task === 'return' &&
        op === 'messaged' &&
        (await getCallList(db, day)).some((x) => x.customer_id === id)
      ) {
        await recordCall(db, id, 'messaged', day);
      } else throw Error('فهرست پیگیری تغییر کرد. صفحه را تازه کن.');
      await db.query(
        "insert into public.growth_steps(task,result) values($1,'done') on conflict(seller_id,day,task) do update set result='done',obstacle=null",
        [task],
      );
    });
    revalidatePath('/', 'layout');
  });
}
export default function QuickWork({ data }: { data: Awaited<ReturnType<typeof focus>> }) {
  const { first, request, customer, store, day, limits, obstacle } = data;
  const key = first.key;
  const href = tasks[key][1];
  if (day !== businessToday() || day !== analyticsAsOf()) return <Link href={href}>مشاهده جزئیات</Link>;
  if (key === 'goal')
    return (
      <>
        <form action={revenueGoalAction} className="stack-form">
          <input type="hidden" name="quickStore" value={store} />
          <input type="hidden" name="quickDay" value={day} />
          <label>
            کل فروش دلخواه این دوره (تومان)
            <input name="target" required inputMode="numeric" />
          </label>
          <label>
            دوره فروش
            <select name="horizon" defaultValue="3">
              {[3, 6, 12].map((h) => (
                <option key={h} value={h}>
                  {faInt(h)} ماهه
                </option>
              ))}
            </select>
          </label>
          <button className="btn btn-primary">ثبت هدف فروش</button>
        </form>
        <Link href={href}>راهنمای تعیین هدف یا ثبت هدف سود</Link>
      </>
    );
  if (key === 'review')
    return (
      <>
        <p>{obstacle ? obstacles[obstacle][1] : 'از پشتیبان بخواه یک راه دیگر پیشنهاد کند.'}</p>
        <Link className="btn" href="/growth#human">
          مشورت با پشتیبان
        </Link>
      </>
    );
  if (key === 'capture')
    return (
      <div className="inline-form">
        <Link className="btn btn-primary" href="/sell">
          ثبت فروش
        </Link>
        <Link href="/import">ورود فایل فروش</Link>
      </div>
    );
  if (request || customer) {
    const x = request ?? customer!;
    const message =
      customer?.text ??
      'سلام، درباره درخواستی که داشتید پیام می‌دم. چه اطلاعاتی لازم دارید تا راحت‌تر تصمیم بگیرید؟';
    const sms =
      x.phone && !limits.noSms && !limits.contacts && obstacle !== 'silent'
        ? messageLinks(x.phone, message).sms
        : null;
    return (
      <div>
        <p>
          مشتری {x.code} {request ? ' · ' + request.item : ''}
        </p>
        {sms ? (
          <>
            <a className="btn btn-primary" href={sms}>
              باز کردن پیامک آماده
            </a>
            <details>
              <summary>دیدن متن قبل از ارسال</summary>
              {message}
            </details>
          </>
        ) : (
          <p>پیامک پیشنهاد نمی‌شود. مجوز و راه ارتباطی توافق‌شده را بررسی کن.</p>
        )}
        <form
          className="inline-form"
          action={finish.bind(null, store, day, key, x.id, request?.version ?? '')}
        >
          {request ? (
            <>
              <button className="btn" name="op" value="answered">
                جواب دادم
              </button>
              <button className="btn" name="op" value="later">
                پیگیری فردا
              </button>
              <button className="btn" name="op" value="lost">
                منصرف شد
              </button>
            </>
          ) : (
            sms && (
              <button className="btn" name="op" value="messaged">
                پیام فرستادم
              </button>
            )
          )}
        </form>
        <Link href={href}>سایر پیگیری‌ها</Link>
      </div>
    );
  }
  return (
    <Link className="btn btn-primary" href={key === 'due' && data.inPlan ? '/acquisition/plan#reply' : href}>
      {
        (
          {
            due: 'دیدن درخواست‌ها',
            start: 'ساخت معرفی',
            trial: 'بررسی معرفی',
            identity: 'ثبت فروش',
            plan: 'ادامه برنامه',
            check: 'دیدن نتیجه',
            return: 'فهرست مشتری‌ها',
          } as Record<string, string>
        )[key]
      }
    </Link>
  );
}
