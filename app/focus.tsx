import {Plan} from './support/plan';
import {LaunchCard} from './launch';
import {work} from '@/modules/support/road';
import {FirstMonth} from './first-month';
import QuickWork from './quick-work';
import { obstacles } from '@/modules/acquisition/shop-floor';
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
  const barrier = String(form.get('obstacle') ?? '');
  const task = String(form.get('task')),
    result = barrier ? 'blocked' : String(form.get('result'));
  if (
    c?.seller_role !== 'owner' ||
    c.seller_id !== form.get('store') ||
    (barrier !== '' && !Object.hasOwn(obstacles, barrier)) ||
    !Object.hasOwn(tasks, task) ||
    !Object.hasOwn(labels, result) ||
    form.get('day') !== businessToday() ||
    businessToday() !== analyticsAsOf()
  )
    return;
  await withTenant(c, (db) =>
    db.query(
      'insert into public.growth_steps(task,result,obstacle) values($1,$2,$3) on conflict(seller_id,day,task) do update set result=excluded.result,obstacle=excluded.obstacle',
      [task, result, barrier || null],
    ),
  );
  for (const page of ['/', '/growth', '/acquisition/plan', '/value']) revalidatePath(page);
}
type FocusProps={next?: { href: string; cta: string };data: Awaited<ReturnType<typeof focus>>};
export function Focus(props:FocusProps){
 const {data}=props;
 return <><Action {...props}/>{(data.trial||(data.canLaunch&&!data.start&&!data.importPath&&data.first?.key!=='goal'&&!data.team))&&<LaunchCard g={data.trial} store={data.store} day={data.day}/>}</>;
}
function Action({
  data,
  next,
}: {
  next?: { href: string; cta: string };
  data: Awaited<ReturnType<typeof focus>>;
}) {
  const { day, first, others, seen, history, m, rates, windowDays, steps } = data;
  const shared=data.shared;
  if(shared && (!shared.result||shared.closedDay===day) && !data.waiting && !data.hold && day===businessToday() && day===analyticsAsOf())
    return <section className="card card-body daily-focus" aria-label="اولویت مشترک رشد">
      <small>کار تیم · {shared.target==='support'?'پشتیبان':'صندوق'}</small>
      <h2>{work[shared.task][0]}</h2>
      <p>{!shared.result?work[shared.task][1]:shared.result==='done'?'انجام کار ثبت شد. نتیجه را با فروش و درخواست‌ها بررسی کن.':'کار متوقف شده و در میز پشتیبان دیده می‌شود.'}</p>
      {!shared.result&&shared.instruction&&<p>{shared.instruction}</p>}
      {data.team&&<Plan owner r={data.team}/>}
      {!shared.result&&shared.target==='counter'&&(shared.branchScope?<Link href="/pos">صندوق شعبه {shared.branchScope}</Link>:<Link href="/sell">باز کردن صندوق</Link>)}
      <Link href="/value">نتیجه کار تیم</Link>
    </section>;
  if(data.team?.f.session&&!data.waiting&&!data.hold&&day===businessToday()&&day===analyticsAsOf())return <section className="card card-body daily-focus">
   <small>جمع‌بندی جلسه با پشتیبان · {data.team.f.session.answers.product}</small>
   <h2>{work[data.team.next][0]}</h2><p>{data.team.reason}</p><Plan owner r={data.team}/>
   <small>پشتیبان کار را هماهنگ می‌کند. تا واگذاری، لازم نیست کاری را دوباره انجام بدهی.</small>
   <Link href="/value">نتیجه از روز جلسه</Link></section>;
  if(data.importPath && !data.waiting && !data.hold && !data.team && !data.inPlan && !m.orders && !steps.some(s=>s.age===0))
    return <section className="card card-body daily-focus"><h2>{data.importPath==='partial'?'اول یک نمونه از دفتر را وارد کن':'سابقه فروش را وارد کن'}</h2><p>جمع فاکتورها را با دفتر مقایسه کن. برای شروع بدون فایل، مسیر شروع را تغییر بده.</p><Link className="btn btn-primary" href="/import">ورود فروش</Link><Link href="/service-review">مسیر شروع</Link></section>;
  if(data.start && day===businessToday() && day===analyticsAsOf())return <FirstMonth data={data.start} store={data.store} day={day}/>;
  const reminders = (
    <>
      {data.waiting > 0 && first?.key !== 'due' && (
        <p role="status">
          <Link href="/acquisition/hub#leads">{n(data.waiting)} مشتری هنوز منتظر پاسخ‌اند</Link>
        </p>
      )}
      {data.hold && first?.key !== 'trial' && <p role="status">{data.hold}</p>}
    </>
  );
  if (!first)
    return (
      <section className="card card-body daily-focus" aria-label="اولویت مشترک رشد">
        <h2>
          {steps.some((s) => s.age === 0)
            ? 'برای امروز کار تازه‌ای نداریم'
            : 'فعلاً کاری متناسب با شرایطت نداریم'}
        </h2>
        <p>
          روی فروش تمرکز کن. نتیجه پیگیری‌ها را در <Link href="/value">گزارش فروشگاه</Link> ببین.
        </p>
        {reminders}
      </section>
    );
  const days = new Set(steps.filter((s) => s.result === 'done' || s.result === 'helpful').map((s) => s.age))
    .size;
  const fix = !m.orders
    ? 'سابقه فروش را وارد کن.'
    : m.linked * 2 < m.orders
      ? 'برای فروش بعدی شناسه مشتری را با رضایت او ثبت کن.'
      : rates.leads < 15
        ? 'استعلام را با شناسه مشتری ثبت کن تا به خرید وصل شود.'
        : 'هزینه آخرین مسیر معرفی را کنترل کن.';
  return (
    <section className="card card-body daily-focus" aria-label="اولویت مشترک رشد">
      <small>کار امروز · حدود {n(first.minutes)} دقیقه</small>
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
      {first.key !== 'goal' && <p>{first.why}</p>}
      {next ? (
        <Link className="btn btn-primary" href={next.href}>
          {next.cta}
        </Link>
      ) : (
        <QuickWork data={data} />
      )}
      {reminders}
      {data.follow.people > 0 && (
        <p>
          در ۱۴ روز اخیر از {n(data.follow.people)} مشتری پیگیری‌شده، {n(data.follow.buyers)} نفر خرید کردند.
          جمع اولین خرید بعد از پیگیری {faToman(data.follow.sales)}. ممکن بود بدون پیگیری هم خرید کنند.
        </p>
      )}
      {data.obstacle && first.key !== 'review' && <p>{obstacles[data.obstacle][1]}</p>}
      {day === businessToday() && (
        <details open={!!seen}>
          <summary>{seen ? 'ثبت امروز · ' + labels[seen.result] : 'ثبت نتیجه یا مانع'}</summary>
          <form action={record}>
            <input type="hidden" name="store" value={data.store} />
            <input type="hidden" name="task" value={first.key} />
            <input type="hidden" name="day" value={day} />
            {Object.entries(labels)
              .filter(([v]) => v !== 'blocked' && ((!data.request && !data.customer) || v !== 'done'))
              .map(([v, l]) => (
                <button name="result" key={v} value={v} className="btn">
                  {l}
                </button>
              ))}
            <details>
              <summary>چی مانع شد؟</summary>
              {Object.entries(obstacles).map(([v, [label]]) => (
                <button name="obstacle" value={v} key={v} className="btn">
                  {label}
                </button>
              ))}
            </details>
          </form>
        </details>
      )}
      <details>
        <summary>
          دلیل انتخاب و گزینه‌های بعدی · {n(days)} روز اجرا
        </summary>
        <p>روش فروش · {modes[m.mode]}</p>
        {first.value != null && (
          <p>
            میانگین مشاهده‌شده برای {n(first.sample)}{' '}
            {first.key === 'return'
              ? 'مخاطب در ۱۴ روز بعد از تماس، پیش از هزینه تماس'
              : 'متقاضی برنامه‌های ارزیابی‌شده، بعد از هزینه‌های ثبت‌شده'}{' '}
            · {faToman(first.value)} برای هر نفر. نتیجه آینده تضمین نمی‌شود.
          </p>
        )}
        <p>
          خرید اول تا {n(windowDays)} روز از استعلام ·{' '}
          {rates.leads ? n(rates.won) + ' از ' + n(rates.leads) : 'هنوز برای نتیجه‌گیری زود است'} ·{' '}
          <Link href="/value">ارزش اقتصادی</Link>
        </p>
        {rates.leads < 15 || m.thin || m.linked * 2 < m.orders ? (
          <p>هنوز اطلاعات کافی نداریم. {fix}</p>
        ) : (
          <small>فقط استعلام‌های دارای فرصت کامل خرید شمرده می‌شوند.</small>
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
