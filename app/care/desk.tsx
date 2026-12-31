import {checks,Supervision} from '../support/supervision';
import {VisitHistory} from '../oversight/store/visit-history';
import {visitHistory} from '@/modules/monitor/visits';
import { FilterLink } from "../filter-link";
import Link from 'next/link';
import { notFound, redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDateTime, faInt } from '@/lib/format';
import { capabilities, type Area } from '@/lib/support-policy';
import { manage } from './actions';
import { Watch } from './watch';
import { readPortfolio } from '@/modules/support/portfolio';
import { analyticsAsOf } from '@/lib/as-of';
import { MonitorPortfolio } from '../support/portfolio/monitor';
import styles from './desk.module.css';

type Agent = {
  pending: number;
  executed: number;
  recent: number;
  prior: number;
  id: string;
  seller: string;
  name: string;
  store: string;
  tasks: number;
  minutes: number;
  last: string | null;
  idle: boolean;
  open: number;
  rating: number | null;
  rated: number;
  target: number | null;
  actual: number | null;
  pace: number;
  end: string;
  entry: boolean;
  blocked: Area[];
  notes: { key: string; time: string; minutes: number | null; note: string }[] | null;
};
const states = { open: 'منتظر پاسخ', review: 'در حال بررسی', resolved: 'رسیدگی شد' };
type Ticket = {
  id: string;
  store: string;
  message: string;
  state: keyof typeof states;
  created: string;
  late: boolean;
  stuck: boolean;
  agent: string | null;
  score: number | null;
  hours: number | null;
  history: { role: string; message: string; time: string; state: keyof typeof states }[];
};
type Overview = {
  scan: string | null;
  trend: { bucket: string; unanswered: number; overdue: number; idle: number }[] | null;
  role: string;
  phone: string | null;
  agents: Agent[] | null;
  cases: Ticket[] | null;
  leads: string[] | null;
};
const labels: Record<string, string> = {
  no_sales: 'وقفه فروش',
  recording_gap: 'کسری ثبت فروش',
  goal_behind: 'عقب‌ماندگی هدف',
  waiting: 'تصمیم‌های منتظر',
  system: 'سامانه',
  followups: 'پیگیری مشتریان',
  renewal: 'تمدید',
  goal_report: 'گزارش هدف',
  tools_review: 'بازبینی ابزارها',
  data_quality: 'کیفیت داده',
  data_entry: 'ورود اطلاعات',
  campaign_draft: 'پیشنهاد کمپین',
  review_call: 'تماس هفتگی',
};
const pct = (a: Agent) => (a.target ? (100 * Number(a.actual)) / a.target : null);
const behind = (a: Agent) => a.target != null && (pct(a) ?? 100) + 10 < a.pace;
function TicketCard({ c, monitor }: { c: Ticket; monitor: boolean }) {
  return (
    <article className="card card-body" id={'case-' + c.id}>
      <div className="inline-form">
        <strong>
          {monitor ? c.store : 'پرونده'} · <bdi>{c.id.slice(0, 8)}</bdi>
        </strong>
        <span className="badge neutral">{states[c.state]}</span>
        {c.late && <span className="badge warning">بیش از ۲۴ ساعت بدون پاسخ</span>}
        {c.stuck && <span className="badge warning">بیش از ۷۲ ساعت باز</span>}
      </div>
      <small>
        {faDateTime(c.created)} · {c.agent ?? 'موضوع عمومی'}{' '}
        {c.hours != null && ' · اولین پاسخ پس از ' + c.hours.toLocaleString('fa-IR') + ' ساعت'}
      </small>
      <p className={styles.message}>{c.message}</p>
      {c.history.map((h, i) => (
        <div key={i} className={styles.reply}>
          <small>
            {h.role === 'owner' ? 'مالک' : h.role === 'lead' ? 'سرپرست' : 'مدیر اپ'} · {faDateTime(h.time)} ·{' '}
            {states[h.state]}
          </small>
          <p className={styles.message}>{h.message}</p>
        </div>
      ))}
      {c.score != null && <strong>رضایت از رسیدگی · {faInt(c.score)} از ۵</strong>}
      {monitor && c.state !== 'resolved' && (
        <form action={manage}>
          <input type="hidden" name="id" value={c.id} />
          <label>
            پاسخ به مالک
            <textarea name="message" minLength={3} maxLength={1500} required />
          </label>
          <button className="btn" name="op" value="review">
            پاسخ و ادامه بررسی
          </button>{' '}
          <button className="btn btn-primary" name="op" value="resolved">
            پاسخ و پایان رسیدگی
          </button>
        </form>
      )}
      {!monitor && c.state === 'resolved' && (
        <>
          {c.score == null && (
            <form action={manage} className="inline-form">
              <input type="hidden" name="id" value={c.id} />
              <label>
                رضایت شما از رسیدگی{' '}
                <select name="score" required defaultValue="">
                  <option disabled value="">
                    انتخاب کنید
                  </option>
                  {[1, 2, 3, 4, 5].map((n) => (
                    <option key={n} value={n}>
                      {faInt(n)} از ۵
                    </option>
                  ))}
                </select>
              </label>
              <button className="btn" name="op" value="rate">
                ثبت امتیاز
              </button>
            </form>
          )}
          <details>
            <summary>هنوز حل نشده است</summary>
            <form action={manage}>
              <input type="hidden" name="id" value={c.id} />
              <label>
                دلیل بازگشایی
                <textarea name="message" minLength={3} maxLength={1500} required />
              </label>
              <button name="op" value="reopen" className="btn">
                بازگشایی پرونده
              </button>
            </form>
          </details>
        </>
      )}
    </article>
  );
}
export async function Desk({ monitor, saved }: { monitor: boolean; saved: boolean }) {
  const claims = await getSessionClaims(monitor ? '/oversight' : '/care');
  if (!claims) redirect('/login');
  const data: Overview | null | 'restricted' = await withTenant(claims, async (db) => {
    if (!(await db.query("SELECT to_regprocedure('public.support_role_live()') IS NOT NULL AS ready")).rows[0].ready)
      return null;
    const level = (await db.query('SELECT public.support_role_live() AS level')).rows[0].level;
    if (monitor && !['admin', 'lead'].includes(level)) return 'restricted' as const;
    if (!monitor && claims.seller_role !== 'owner') notFound();
    return (await db.query('SELECT public.support_overview($1) AS data', [monitor])).rows[0].data;
  });
  if (data === 'restricted')
    return (
      <main className="shell">
        <h1>پایش تیم مربیان</h1>
        <section className="card">
          <div className="card-body">
            <h2>این حساب دسترسی پایش ندارد</h2>
            <p>پایش همهٔ فروشگاه‌ها فقط برای مدیر اپ و سرپرست مربیان فعال است.</p>
            <p>اگر سرپرست هستید، شناسهٔ زیر را برای مدیر اپ بفرستید تا در «مدیریت سرپرستان و شماره تماس» ثبت کند.</p>
            <p>شناسهٔ حساب فعلی <bdi dir="ltr">{claims.sub}</bdi></p>
            {claims.seller_role === 'owner' && (
              <FilterLink className="btn btn-primary" href="/care">عملکرد مربی فروشگاه من و ثبت شکایت</FilterLink>
            )}{' '}
            <Link className="btn" href="/">بازگشت به امروز</Link>
          </div>
        </section>
      </main>
    );
  if (!data)
    return (
      <main className="shell">
        <p className="notice">برای راه‌اندازی این بخش، به‌روزرسانی پایگاه دادهٔ مربیان لازم است.</p>
      </main>
    );
  const portfolio = monitor ? await withTenant(claims, async db=>{
    const stores=await readPortfolio(db,analyticsAsOf());
    const board=stores===null?null:(await db.query('SELECT public.kimia_team_board() AS board')).rows[0].board;
    return {stores,checks:stores?await checks(db):[],people:board?.people??[],leads:board?.leads??[],visits:claims.session_family?await visitHistory(db):null};
  }):null;
  const agents = data.agents ?? [],
    cases = data.cases ?? [],
    active = cases.filter((c) => c.state !== 'resolved');
  const stats = [
    ['پرونده باز', active.length],
    ['بی‌پاسخ بیش از ۲۴ ساعت', cases.filter((c) => c.late).length],
    ['تخصیص‌های بدون فعالیت ۷ روزه', agents.filter((a) => a.idle).length],
    ['فروشگاه عقب از هدف', new Set(agents.filter(behind).map((a) => a.seller)).size],
  ] as const;
  return (
    <main className={'shell ' + styles.desk + (monitor?' portfolio-shell':'')}>
      <header className="topbar">
        <h1>{monitor ? 'پایش تیم مربیان' : 'ارتباط با سرپرست مربیان'}</h1>
        {monitor ? (
          <><Link className="btn" href="/kimia-team">مدیریت تیم کیمیا</Link><Watch /></>
        ) : (
          <Link className="btn" href="/team">
            دسترسی مربیان
          </Link>
        )}
      </header>
      {saved && (
        <p role="status" className="notice">
          تغییرات ثبت شد.
        </p>
      )}
      {monitor ? (
        <>
          {portfolio?.stores&&<details><summary>جزئیات ارزیابی تیم</summary><Supervision stores={portfolio.stores} rows={portfolio.checks}/></details> }
          {portfolio?.stores!=null?<MonitorPortfolio stores={portfolio.stores} role={data.role} uid={claims.sub} people={portfolio.people} leads={portfolio.leads}/>:<p className="notice">برای نمایش داشبورد جامع، Migration جدید را نصب کنید. پایش قبلی همچنان فعال است.</p>}
          <details className="card card-body"><summary>تاریخچه بازدیدها و شاخص‌های تیم</summary><VisitHistory visits={portfolio?.visits??null}/>
          <h2>عددهای رسیدگی و عملکرد مربیان</h2>
          <div className={styles.stats}>
            {stats.map(([k, n]) => (
              <div key={k} className="card card-body">
                <strong>{faInt(n)}</strong>
                {k}
              </div>
            ))}
          </div>
          <p className="muted">
            پایش هر دقیقه هنگام باز بودن صفحه و خارج از فرم‌ها به‌روز می‌شود. عقب‌ماندگی یعنی درصد تحقق درآمد بیش از ۱۰
            واحد درصد از سهم زمان سپری‌شده کمتر است. در فروش فصلی، روند واقعی را هم بررسی کنید.
          </p>
          </details>
          <details className="card card-body">
            <summary>
              روند هفت روز اخیر ·{' '}
              {data.scan ? 'آخرین پایش خودکار ' + faDateTime(data.scan) : 'هنوز پایش پس‌زمینه ثبت نشده است'}
            </summary>
            {(!data.scan || Date.now() - Date.parse(data.scan) > 7200000) && (
              <p className="notice">
                در دو ساعت اخیر گزارشی از پردازشگر پس‌زمینه نرسیده است. وضعیت اجرای آن را بررسی کنید.
              </p>
            )}
            <p>آخرین نمونه روزانه از کل سامانه. هر ساعت یک نمونه برای ۹۰ روز نگهداری می‌شود.</p>
            {data.trend?.map((d) => (
              <p key={d.bucket}>
                {faDateTime(d.bucket)} · بی‌پاسخ {faInt(d.unanswered)} · باز بیش از ۷۲ ساعت {faInt(d.overdue)} · بدون
                ثبت کار {faInt(d.idle)}
              </p>
            ))}
          </details>
          {data.role === 'admin' && (
            <details className="card card-body">
              <summary>مدیریت سرپرستان و شماره تماس</summary>
              <form action={manage} className="inline-form">
                <label>
                  شماره تماس عمومی سرپرست{' '}
                  <input name="message" type="tel" dir="ltr" defaultValue={data.phone ?? ''} required />
                </label>
                <button name="op" value="phone" className="btn">
                  ذخیره شماره
                </button>
              </form>
              <p>
                سرپرست به سوابق عملکرد و شکایات همه فروشگاه‌ها دسترسی دارد. فقط شناسه حساب فعال و مورد اعتماد را وارد
                کنید.
              </p>
              <form action={manage} className="inline-form">
                <label>
                  شناسه کاربر (UUID) <input name="person" dir="ltr" required pattern="[0-9a-fA-F-]{36}" />
                </label>
                <button className="btn" name="op" value="appoint">
                  تعیین سرپرست
                </button>
              </form>
              {data.leads?.map((id) => (
                <form action={manage} key={id}>
                  <bdi>{id}</bdi> <input type="hidden" name="person" value={id} />
                  <button className="btn" name="op" value="remove">
                    لغو سرپرستی
                  </button>
                </form>
              ))}
            </details>
          )}
        </>
      ) : (
        <section className="card card-body">
          <h2>تماس یا ثبت شکایت</h2>
          {data.phone ? (
            <a href={'tel:' + data.phone} className="btn btn-primary">
              تماس با سرپرست · <bdi>{data.phone}</bdi>
            </a>
          ) : (
            <p>شماره تماس هنوز ثبت نشده است. همین‌جا درخواست خود را ثبت کنید.</p>
          )}
          <p>مربی عادی به پرونده دسترسی ندارد. پاسخ سرپرست یا مدیر اپ را در همین صفحه می‌بینید.</p>
          <form action={manage}>
            <label>
              موضوع مربوط به{' '}
              <select name="person">
                <option value="">همهٔ خدمات مربیگری</option>
                {agents.map((a) => (
                  <option key={a.id} value={a.id}>
                    {a.name}
                  </option>
                ))}
              </select>
            </label>
            <label>
              <input type="checkbox" name="replacement"/> درخواست تغییر مربی
            </label>
            <label>
              شرح مسئله و نتیجه مورد انتظار
              <textarea
                name="message"
                required
                minLength={5}
                maxLength={2000}
                placeholder="چه اتفاقی افتاده و چه زمانی؟ رمز یا کد ورود را ننویسید."
              />
            </label>
            <button className="btn btn-primary" name="op" value="file">
              ثبت و دریافت کد پیگیری
            </button>
          </form>
        </section>
      )}
      <h2 id="support-cases">پرونده‌های رسیدگی</h2>
      {!cases.length && <p className="muted">هنوز پرونده‌ای ثبت نشده است.</p>}
      {cases.map((c) => (
        <TicketCard key={c.id} c={c} monitor={monitor} />
      ))}
      <h2>عملکرد مربیان</h2>
      <p className="muted">
        فروش نتیجه مشترک فروشگاه و تیم است. امتیاز، رضایت از رسیدگی به پرونده را نشان می‌دهد. تعداد کار و زمان بر اساس
        گزارش خود مربی است.
      </p>
      {!agents.length && <p>مربی فعالی ثبت نشده است.</p>}
      {agents.map((a) => (
        <article key={a.seller + a.id} className="card card-body">
          <details><summary>{a.store} · {a.name} {a.idle || behind(a) ? " · نیازمند پیگیری" : ""}</summary>
          {a.idle && <span className="badge warning">۷ روز بدون ثبت کار</span>}{' '}
          {behind(a) && <span className="badge warning">نیاز به بررسی برنامه فروش</span>}
          <p>
            {a.target
              ? 'تحقق درآمد ' +
                faInt(Math.round(pct(a)!)) +
                '٪ · مانده ' +
                faInt(Math.max(0, a.target - Number(a.actual))) +
                ' تومان · زمان سپری‌شده ' +
                faInt(Math.round(a.pace)) +
                '٪'
              : 'هدف درآمد فعال ندارد'}
          </p>
          <p>
            درآمد ۷ روز کامل گذشته · {faInt(a.recent)} تومان ·{' '}
            {a.prior > 0
              ? faInt(Math.round((100 * (a.recent - a.prior)) / a.prior)) + '٪ تغییر نسبت به ۷ روز قبل'
              : 'دوره قبل فروش ثبت‌شده ندارد'}
          </p>
          <p>
            پیشنهادهای فروشگاه · {faInt(a.pending)} منتظر تأیید · {faInt(a.executed)} اجراشده از میان پیشنهادهای
            ایجادشده در ۳۰ روز اخیر
          </p>
          <p>
            ۷ روز اخیر · {faInt(a.tasks)} کار · {faInt(a.minutes)} دقیقه · آخرین ثبت{' '}
            {a.last ? faDateTime(a.last) : 'ندارد'}
          </p>
          <p>
            {faInt(a.open)} پرونده باز ·{' '}
            {a.rated
              ? 'رضایت از رسیدگی ' + a.rating?.toLocaleString('fa-IR') + ' از ۵ در ' + faInt(a.rated) + ' پرونده'
              : 'بدون امتیاز'}
          </p>
          <details>
            <summary>جزئیات ۳۰ روز و مجوزها</summary>
            {monitor && (
              <p>
                شناسه مربی <bdi>{a.id}</bdi>
              </p>
            )}
            <p>
              مجوزهای بسته ·{' '}
              {[...a.blocked.map((k) => capabilities[k]), ...(a.entry ? [] : ['ثبت داده'])].join('، ') || 'ندارد'}
            </p>
            {a.notes?.map((t, i) => (
              <div className={styles.reply} key={i}>
                <strong>{labels[t.key] ?? t.key}</strong> · {faDateTime(t.time)} ·{' '}
                {t.minutes == null ? 'زمان ثبت نشده' : faInt(t.minutes) + ' دقیقه'}
                <p>{t.note}</p>
              </div>
            ))}
          </details></details>
        </article>
      ))}
    </main>
  );
}
