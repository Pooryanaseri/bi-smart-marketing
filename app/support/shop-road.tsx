import { cookies } from 'next/headers';
import { attach } from '@/modules/support/appointments';
import { Appointments } from './appointments';
import { observation } from '@/modules/support/cycle';
import { toLatinDigits } from '@/lib/digits.mjs';
import { obstacle } from '@/modules/support/cycle';
import { Queue } from './session-fields';
import { automatic, checks } from '@/modules/support/start';
import { assignWork, dispatch } from '@/modules/support/road';
import { analyticsAsOf } from '@/lib/as-of';
import { Meeting } from './meeting';
import { LaunchCard } from '../launch';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';
import { getSessionClaims, saleClaims, type TenantClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday } from '@/lib/as-of';
import { guarded } from '@/lib/flash';
import { faDate, faInt as n } from '@/lib/format';
import { claimsFor } from '@/modules/support';
import {
  groups,
  stages,
  work,
  guideOnly,
  road,
  currentWork,
  type Job,
  type Road,
} from '@/modules/support/road';

async function auto(store: string, day: string) {
  'use server';
  const c = await getSessionClaims('/support');
  if (c?.seller_role !== 'support' || day !== businessToday() || day !== analyticsAsOf()) return;
  if (await withTenant(claimsFor(c, store), (db) => dispatch(db, day))) revalidatePath('/', 'layout');
}
async function guide(store: string, day: string, version: string, meetingVersion: string, form: FormData) {
  'use server';
  return guarded(async () => {
    const c = await getSessionClaims('/support');
    if (c?.seller_role !== 'support' || businessToday() !== day) throw Error('میز پشتیبان را تازه کن.');
    await withTenant(claimsFor(c, store), async (db) => {
      await db.query('select pg_advisory_xact_lock(hashtextextended(app.current_seller_id()::text,86))');
      const route = await road(db, day);
      if (
        !route?.edit ||
        (route.f.session?.id ?? '') !== meetingVersion ||
        (route.last?.id ?? '') !== version
      )
        throw Error('وضعیت یا دسترسی تغییر کرده. صفحه را تازه کن.');
      const op = String(form.get('op'));
      if (op === 'assign') {
        const task = String(form.get('task')) as Job;
        if (!Object.hasOwn(work, task) || route.active || (route.recent && route.last?.result === 'done'))
          throw Error('وضعیت کار تغییر کرد.');
        if (!(await assignWork(db, route, task))) throw Error('کار دیگری باز است.');
      } else {
        if (!['done', 'blocked', 'replace'].includes(op) || !route.active || !version)
          throw Error('این کار بسته شد.');
        const r = await db.query(
          'update public.shop_work set result=$1,outcome_confirmed=$3 where id=$2 and result is null',
          [op, version, op === 'done' && form.get('proof') === 'yes'],
        );
        if (!r.rowCount) throw Error('وضعیت کار تغییر کرد.');
      }
    });
    revalidatePath('/', 'layout');
    redirect('/support?route=' + encodeURIComponent(store) + '#work-' + store);
  });
}
async function atBranch(db: import('pg').PoolClient, task: { branchScope?: string | null }) {
  if (!task.branchScope) return true;
  const token = (await cookies()).get('kimia_pos')?.value;
  return !!(
    token &&
    /^[a-f0-9-]{36}$/i.test(token) &&
    (await db.query('select public.pos_station($1) as station', [token])).rows[0].station?.branch ===
      task.branchScope
  );
}
async function counter(store: string, id: string, form: FormData) {
  'use server';
  return guarded(async () => {
    const c = await saleClaims(),
      result = String(form.get('result'));
    if (
      !c ||
      !['owner', 'staff'].includes(c.seller_role ?? '') ||
      c.seller_id !== store ||
      !['done', 'blocked'].includes(result)
    )
      throw Error('دسترسی ثبت کار را بررسی کن.');
    const raw = toLatinDigits(String(form.get('daysUntil') ?? '')).trim();
    if (result === 'done' && raw && (!/^\d+$/.test(raw) || Number(raw) > 365))
      throw Error('فاصله تا موعد را از صفر تا ۳۶۵ روز وارد کنید.');
    await withTenant(c, async (db) => {
      const actual = await currentWork(db, businessToday());
      if (!actual || actual.id !== id || !(await atBranch(db, actual)))
        throw Error('کار یا شعبه صندوق تغییر کرده است.');
      const booked = result === 'done' && raw !== '';
      const changed = booked
        ? await db.query(
            "update public.shop_work set result='done',appointment=(now() at time zone app.business_tz())::date+$1::int where id=$2 and seller_id=$3 and task='booking' and target='counter' and result is null",
            [Number(raw), id, store],
          )
        : await db.query(
            "update public.shop_work set result=$1,outcome_confirmed=$4 where id=$2 and seller_id=$3 and target='counter' and result is null",
            [result, id, store, result === 'done' && form.get('proof') === 'yes'],
          );
      if (booked) await attach(db, id, form);
      if (!changed.rowCount) throw Error('نتیجه قبلاً ثبت شده یا کار تغییر کرده است.');
    });
    revalidatePath('/', 'layout');
  });
}

export async function CounterWork({ claims, station = false }: { claims: TenantClaims; station?: boolean }) {
  if (!['owner', 'staff'].includes(claims.seller_role ?? '')) return null;
  return (
    <>
      <Appointments claims={claims} />
      <TradeCheck claims={claims} />
      <CounterTask claims={claims} station={station} />
    </>
  );
}
async function check(store: string, today: string, form: FormData) {
  'use server';
  return guarded(async () => {
    const c = await saleClaims(),
      state = String(form.get('state'));
    if (
      !c ||
      !['owner', 'staff'].includes(c.seller_role ?? '') ||
      c.seller_id !== store ||
      today !== businessToday() ||
      !Object.hasOwn(checks, state)
    )
      throw Error('روز یا فروشگاه تغییر کرده است.');
    await withTenant(c, (db) =>
      db.query('insert into public.trade_checks(day,state) values($1::date-1,$2)', [today, state]),
    );
    revalidatePath('/', 'layout');
  });
}
async function TradeCheck({ claims }: { claims: TenantClaims }) {
  const day = businessToday();
  if (day !== analyticsAsOf()) return null;
  const row = await withTenant(claims, async (db) => {
    if (!(await db.query("select to_regclass('public.trade_checks') ready")).rows[0].ready) return null;
    return (
      await db.query(
        `select exists(select from public.v_valid_invoices where seller_id=app.current_seller_id() and status='completed' and purchased_at<app.day_start($1::date)) history,
 (select state from public.trade_checks where seller_id=app.current_seller_id() and day=$1::date-1 order by checked desc limit 1) state,
 exists(select from public.v_valid_invoices where seller_id=app.current_seller_id() and status='completed' and purchased_at>=app.day_start($1::date-1) and purchased_at<app.day_start($1::date)) sales`,
        [day],
      )
    ).rows[0];
  });
  if (!row || (!row.history&&!row.state)) return null;
  return (
    <details className="home-more">
      <summary>
        {row.state
          ? 'وضعیت دیروز · ' + checks[row.state as keyof typeof checks]
          : row.sales
            ? 'اصلاح وضعیت ثبت دیروز'
            : 'دیروز فروش ثبت نشده، چه خبر بود؟'}
      </summary>
      <form action={check.bind(null, claims.seller_id, day)} className="inline-form">
        {Object.entries(checks)
          .filter(([v]) => v !== 'recorded' || row.sales)
          .map(([v, t]) => (
            <button key={v} className="btn" name="state" value={v}>
              {t}
            </button>
          ))}
      </form>
    </details>
  );
}
async function CounterTask({ claims, station }: { claims: TenantClaims; station: boolean }) {
  const last = await withTenant(claims, async (db) => {
    const task = await currentWork(db, businessToday());
    return task && (!task.branchScope || (station && (await atBranch(db, task)))) ? task : null;
  });
  if (!last || last.target !== 'counter') return null;
  if (last.result)
    return last.closedDay === businessToday() && last.result !== 'replace' ? (
      <small role="status">
        {last.result === 'done' ? 'انجام کار ثبت شد.' : 'مانع در میز پشتیبان ثبت شد.'}
      </small>
    ) : null;
  return (
    <aside className="card card-body" aria-label="کار مشترک صندوق">
      <strong>در اولین فرصت · {work[last.task][0]}</strong>
      <p>{work[last.task][1]}</p>
      {last.instruction && <p>پیشنهاد گفت‌وگو · {last.instruction}</p>}
      <form action={counter.bind(null, claims.seller_id, last.id)} className="inline-form">
        {last.task === 'booking' && (
          <label>
            موعد مورد توافق چند روز دیگر است؟ فقط با رضایت مشتری؛ اگر موعد نگرفتید خالی بگذارید. مشخصات را در
            دفتر نوبت خودتان نگه دارید.
            <input name="daysUntil" inputMode="numeric" maxLength={3} />
          </label>
        )}
        {last.task === 'booking' && (
          <details>
            <summary>اتصال به پرونده مشتری، اختیاری</summary>
            <label>
              کد مشتری موجود
              <input name="customerCode" maxLength={70} />
            </label>
            <label>
              <input type="checkbox" name="consent" value="yes" />
              مشتری برای ثبت موعد در پرونده و پیگیری موافق است.
            </label>
            <small>بدون کد، یادآوری داخلی در صندوق و امروز نمایش داده می‌شود.</small>
          </details>
        )}
        {last.meetingId && observation(last.task) && (
          <label>
            <input type="checkbox" name="proof" value="yes" />
            {observation(last.task)}
          </label>
        )}
        <button className="btn" name="result" value="done">
          انجام دادم
        </button>
        <button className="btn" name="result" value="blocked">
          نشد، کمک می‌خواهم
        </button>
      </form>
    </aside>
  );
}

function Proof({ r }: { r: Road }) {
  const { last, f } = r;
  if (!last) return <p>تا وقتی کاری شروع نشده فروش را به آن نسبت نمی‌دهیم.</p>;
  return (
    <>
      <p>
        از {faDate(last.since)} · {work[last.task][0]} · {last.target === 'counter' ? 'صندوق' : 'پشتیبان'} ·{' '}
        {last.result === 'blocked'
          ? 'مانع داشت'
          : last.result === 'replace'
            ? 'متوقف شد'
            : last.result === 'done'
              ? 'انجام شد'
              : 'در دست اجرا'}
      </p>
      <p>
        {(last.meetingId && observation(last.task, f.session?.answers)) || work[last.task][2]} ·{' '}
        {n(r.evidence)} مورد
      </p>
      {last.appointment && <p>موعد اعلام‌شده در صندوق · {faDate(last.appointment)}</p>}
      {last.branchScope?<small>شعبه {last.branchScope} · {n(f.afterSales)} فروش متصل در بازه واگذاری. درخواست و پیگیری بدون شناسه شعبه قابل انتساب نیست.</small>:<small>
        در بازه {n(last.reviewDays ?? 7)} روزه پس از واگذاری، {n(f.afterRequests)} درخواست، {n(f.afterFollow)}{' '}
        پیگیری و {n(f.afterSales)} فروش ثبت شده. {n(f.afterMatch)} فاکتور مستقیماً به این درخواست‌ها یا
        پیگیری‌ها وصل است. این اعداد اثر قطعی کار را ثابت نمی‌کنند.
      </small>}
    </>
  );
}
export function TeamValue({ r }: { r: Road }) {
  return (
    <section className="card card-body">
      <h2>نتیجه کار تیم</h2>
      <p>
        ۳۰ روز اخیر · {n(r.f.orders)} فروش، {n(r.f.requests)} درخواست و {n(r.f.matched)} فاکتور متصل به
        درخواست
      </p>
      <Proof r={r} />
    </section>
  );
}
type Row = { id: string; name: string; r: Road };
function StoreRoad({ row, selected }: { row: Row; selected: boolean }) {
  const { id, r, name } = row;
  const { last, next, f } = r;
  const save = guide.bind(null, id, r.day, last?.id ?? '', f.session?.id ?? '');
  const assign = (task: Job) =>
    r.pendingDraft || (f.session?.answers.guided && task !== f.session.answers.action) ? null : f.session &&
      !guideOnly(task) &&
      (obstacle(f.session.answers, task) ||
        (f.session.answers.version93 && (r.decision || task !== next || f.session.conflict))) ? null : (
      <form action={save}>
        <input type="hidden" name="task" value={task} />
        <button className="btn btn-primary" name="op" value="assign">
          {guideOnly(task) ? 'شروع کار پشتیبان' : f.staff ? 'واگذاری به صندوق' : 'واگذاری به مالک در صندوق'}
        </button>
      </form>
    );
  return (
    <details className="card card-body" data-road={id} id={'work-' + id} open={selected || undefined}>
      <summary>
        <strong>{name}</strong> · {stages[r.stage]} · {work[next][0]}
      </summary>
      {r.active && (
        <small role="status">
          {last?.target === 'counter'
            ? 'در صندوق فروشگاه قرار گرفت. فقط یک نفر نتیجه را ثبت کند.'
            : 'کار پشتیبان در جریان است.'}
        </small>
      )}
      {automatic(r) && <Queue action={auto.bind(null, id, r.day)} />}
      {!!f.nextVisit && (
        <p>
          نزدیک‌ترین موعد صندوق · {faDate(f.nextVisit)} · {n(f.dueVisits ?? 0)} سررسید. ثبت نتیجه با مالک یا
          صندوق است.
        </p>
      )}
      {r.allowed && <Meeting route={r} store={id} />}
      {f.trial && <LaunchCard g={f.trial} store={id} day={r.day} edit={false} support />}
      {r.pendingDraft && !r.active && <p>پیش‌نویس هنوز به تیم واگذار نشده است. ابتدا جلسه را تکمیل کن.</p>}
      {!r.pendingDraft && !r.decision && next !== 'review' && <p>{r.reason}</p>}
      {!r.pendingDraft && !r.decision && (
        <p>
          <strong>{r.active ? 'کار فعلی' : r.rank === 3 ? 'برای فرصت بعد' : 'قدم پیشنهادی'}</strong> ·{' '}
          {r.decision || f.dueVisits || next === 'review' ? r.reason : work[next][1]}
        </p>
      )}
      {!r.edit ? (
        <small>دسترسی مشاهده داری. ثبت و واگذاری به اجازه ورود اطلاعات نیاز دارد.</small>
      ) : r.active ? (
        <form action={save} className="inline-form">
          {last?.target === 'support' && (
            <>
              {last.meetingId && observation(last.task, f.session?.answers) && (
                <label>
                  <input type="checkbox" name="proof" value="yes" />
                  {observation(last.task, f.session?.answers)}
                </label>
              )}
              <button className="btn" name="op" value="done">
                انجام دادم
              </button>
              <button className="btn" name="op" value="blocked">
                نشد
              </button>
            </>
          )}
          <button className="btn" name="op" value="replace">
            توقف برای تغییر کار
          </button>
        </form>
      ) : r.recent && last?.result === 'done' ? (
        <p>کار امروز تمام شد.</p>
      ) : (
        <>
          {!r.decision && r.rank !== 3 && assign(next)}
          {!r.pendingDraft && !r.decision && !f.session?.answers.guided && (
            <details>
              <summary>انتخاب راه دیگر</summary>
              {(Object.keys(work) as Job[])
                .filter(
                  (k) =>
                    (guideOnly(k) || (!f.session?.answers.version93 && (f.staff > 0 || !!f.owners))) &&
                    (k !== next || r.rank === 3),
                )
                .map((k) => (
                  <div key={k}>
                    <p>{work[k][1]}</p>
                    {assign(k)}
                  </div>
                ))}
            </details>
          )}
        </>
      )}
      <p>
        ۳۰ روز اخیر · {n(f.orders)} فروش، {n(f.requests)} درخواست، {n(f.matched)} فاکتور مرتبط
      </p>
      <small>
        مانع قیمت {n(f.price)} · ناموجود {n(f.lost)} · منتظر پاسخ {n(f.todo)}
      </small>
      {last && <Proof r={r} />}
      <details>
        <summary>مسیر فروشگاه و معیار قدم بعدی</summary>
        <ol>
          {stages.map((s, i) => (
            <li key={s} aria-current={r.stage === i ? 'step' : undefined}>
              {r.stage === i ? <strong>{s} · اینجا هستیم</strong> : s}
            </li>
          ))}
        </ol>
        <p>
          برای شروع، یک فروش یا درخواست واقعی ثبت کن. مانع تکراری را امتحان کن. نتیجه کار را با{' '}
          {(f.session && observation(next, f.session.answers)) || work[next][2]} بسنج و اگر شاهدی ندیدی، روش
          را عوض کن.
        </p>
        <Link href={'/support/classify?store=' + id}>بررسی صنف و الگوی خرید</Link>
      </details>
    </details>
  );
}
export function ShopRoads({ rows, selected }: { rows: Row[]; selected?: string }) {
  if (!rows.length) return null;
  return (
    <section aria-label="نقشه رشد فروشگاه‌ها">
      <h2>امروز به کدام فروشگاه سر بزنم؟</h2>
      {groups.map((label, rank) => {
        const list = rows
          .filter((x) => x.r.rank === rank)
          .sort((a, b) => b.r.f.todo - a.r.f.todo || b.r.f.age - a.r.f.age);
        if (!list.length) return null;
        return (
          <details
            key={label}
            className="home-more"
            open={
              list.some((item) => item.id === selected) ||
              (rank === Math.min(...rows.map((x) => x.r.rank)) && rank !== 3) ||
              undefined
            }
          >
            <summary>
              {label} · {n(list.length)}
            </summary>
            {list.map((row) => (
              <StoreRoad key={row.id} row={row} selected={row.id === selected} />
            ))}
          </details>
        );
      })}
    </section>
  );
}
