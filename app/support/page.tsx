import { permitted } from '@/lib/support-policy';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { toFaDigits } from '@/lib/digits.mjs';
import { faDate, faInt } from '@/lib/format';
import { claimsFor, mySupportStores, supportTasks, supportWeekSummary, type SupportTask } from '@/modules/support';
import { activateSubscriptionAction, switchStoreAction, taskDoneAction } from './actions';

export const dynamic = 'force-dynamic';

/**
 * «میز پشتیبان» (0187): every store of the signed-in supporter, with today's tasks (only when something calls for
 * them) and the week's, each with the numbers behind it; done with minutes and a note. Each store is read with that
 * store's own claims (the database checks the membership). Supporters only.
 */
export default async function SupportDesk({ searchParams }: { searchParams: Promise<{ done?: string;denied?:string }> }) {
  const claims = await getSessionClaims('/support');
  if (!claims) redirect('/');
  if (claims.seller_role !== 'support') redirect('/');
  const { done, denied } = await searchParams;
  const asOf = analyticsAsOf();
  const { stores, activationReady } = await withTenant(claims, async db => ({
    stores: await mySupportStores(db),
    activationReady: (await db.query("SELECT to_regprocedure('public.support_pending_subscriptions()') IS NOT NULL AS ready")).rows[0].ready === true,
  }));
  const desk = await Promise.all(stores.map(async (s) => withTenant(claimsFor(claims, s.seller_id), async (db) => {
    const access=(await db.query("SELECT to_jsonb(m)->'support_blocks' AS blocked,m.support_data FROM public.seller_members m WHERE m.user_id=$1 AND m.seller_id=$2 AND role='support' AND status='active'",[claims.sub,s.seller_id])).rows[0];
    const blocked:string[]=access?.blocked??[];
    const tasks=await supportTasks(db,asOf);
    tasks.tasks=tasks.tasks.filter(t=>!blocked.includes('tasks') && permitted(blocked,t.link)
      && !(t.key==='renewal' && blocked.includes('activation')) && !(t.key==='data_entry'&&!access?.support_data));
    return {blocked,
    purchases: !activationReady ? [] : (await db.query<{payment_id:string;months:number;paid_at:string}>('SELECT * FROM public.support_pending_subscriptions()')).rows,
    store: s, tasks, week: await supportWeekSummary(db, asOf),
    period: (await db.query(`SELECT b.contract,t.* FROM public.service_review_period() b
      CROSS JOIN LATERAL (SELECT count(*) AS tasks, count(minutes) AS timed, sum(minutes) AS minutes FROM public.support_task_log
      WHERE done_at>=b.lo AND done_at<b.hi) t`)).rows[0],
  };})));
  const rate = Number(process.env.SUPPORT_HOURLY_COST_TOMAN);
  const open = desk.reduce((n, d) => n + d.tasks.tasks.filter((t) => !t.done).length, 0);

  return (
    <main className="shell">
      <header className="topbar">
        <div><h1>میز پشتیبان</h1><div className="muted">{faInt(desk.length)} فروشگاه · {faInt(open)} کار باز · کارهای روزانه فقط وقتی لازم است می‌آیند</div></div>
      </header>
      {denied && <p role="alert" className="notice">مالک فروشگاه دسترسی به این بخش یا یکی از اطلاعات مورد نیاز آن را بسته است.</p>}
      {done && <p className="notice" role="status">ثبت شد.</p>}
      {desk.length === 0 && <p className="notice">هنوز پشتیبان هیچ فروشگاهی نیستید. مالک فروشگاه باید شما را در «تیم» با نقش «پشتیبان» اضافه کند.</p>}
      {desk.map(({ store, tasks, week, period, purchases, blocked }) => {
        const daily = tasks.tasks.filter((t) => t.kind === 'daily');
        const weekly = tasks.tasks.filter((t) => t.kind === 'weekly');
        return (
          <section key={store.seller_id} id={`s-${store.seller_id}`} className="section" aria-labelledby={`h-${store.seller_id}`}>
            <div className="section-head">
              <h2 id={`h-${store.seller_id}`}>{store.name}</h2>
              <span className="badge neutral">{blocked.length?'دسترسی سفارشی':'پشتیبان فروشگاه'}</span>
              {store.current ? <span className="badge success">فروشگاه فعلی</span> : (
                <form action={switchStoreAction} className="inline-form"><input type="hidden" name="seller" value={store.seller_id} /><button type="submit" className="btn">ورود به این فروشگاه</button></form>
              )}
            </div>
            {purchases.map(p => <form key={p.payment_id} action={activateSubscriptionAction} className="inline-form">
              <input type="hidden" name="seller" value={store.seller_id} />
              <input type="hidden" name="payment" value={p.payment_id} />
              <span>اشتراک {faInt(p.months)} ماهه · پرداخت‌شده در {faDate(p.paid_at)}</span>
              <button className="btn btn-primary">فعال‌سازی اشتراک</button>
            </form>)}
            {blocked.includes('tasks')?<p>دسترسی به کارهای این فروشگاه بسته است.</p>:<>
            <p className="muted">این هفته: {faInt(week.tasks)} کار انجام شد، {faInt(week.minutes)} دقیقه.</p>
            <p>{period.contract ? 'دوره قرارداد' : '۹۰ روز اخیر'}: زمان {faInt(Number(period.timed))} از {faInt(Number(period.tasks))} کار ثبت شد. هزینه زمان ثبت‌شده: {Number.isFinite(rate) && rate > 0 && period.minutes != null ? faInt(Math.round(Number(period.minutes) * rate / 60)) + ' تومان' : 'برای محاسبه به زمان ثبت‌شده و نرخ ساعتی پشتیبانی نیاز است'}.</p>
            <h3 style={{ marginBlock: 8 }}>امروز</h3>
            {daily.length === 0 ? <p className="muted">امروز کار فوری‌ای نیست.</p> : daily.map((t) => <Task key={t.key} t={t} seller={store.seller_id} current={store.current} />)}
            <h3 style={{ marginBlock: 8 }}>این هفته (از {faDate(tasks.week)})</h3>
            {weekly.map((t) => <Task key={t.key} t={t} seller={store.seller_id} current={store.current} />)}
            </>}
          </section>
        );
      })}
    </main>
  );
}

function Task({ t, seller, current }: { t: SupportTask; seller: string; current: boolean }) {
  return (
    <div className="card" style={{ marginBlockEnd: 8 }}><div className="card-body" style={{ display: 'grid', gap: 6 }}>
      <div className="inline-form">
        <strong>{t.title}</strong>
        {t.done ? <span className="badge success">انجام شد{t.done.minutes != null ? ` · ${faInt(t.done.minutes)} دقیقه` : ''}</span>
          : t.priority === 1 ? <span className="badge warning">مهم</span> : null}
      </div>
      <p style={{ margin: 0 }}>{toFaDigits(t.why)}</p>
      <p className="muted" style={{ margin: 0 }}>{t.action}{current && <> · <Link href={t.link}>رفتن به صفحه</Link></>}</p>
      {t.done?.note && <p className="muted" style={{ margin: 0 }}>یادداشت: {t.done.note}</p>}
      {!t.done && (
        <form action={taskDoneAction} className="inline-form">
          <input type="hidden" name="seller" value={seller} />
          <input type="hidden" name="key" value={t.key} />
          <input type="hidden" name="period" value={t.period} />
          <input name="minutes" inputMode="numeric" placeholder="دقیقه" aria-label="چند دقیقه طول کشید" style={{ inlineSize: 80, flex: 'none' }} />
          <input name="note" maxLength={500} placeholder="یادداشت کوتاه (اختیاری)" aria-label="یادداشت" />
          <button type="submit" className="btn">انجام شد</button>
        </form>
      )}
    </div></div>
  );
}
