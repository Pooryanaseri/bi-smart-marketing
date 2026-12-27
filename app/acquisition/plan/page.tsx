import { Focus } from '../../focus';
import { focus } from '@/modules/acquisition/focus';
import Priority from '../priority';
import { Adaptive } from '../adaptive';
import { model, pipeline } from '@/modules/acquisition/adaptive';
import { capacityFor, storeGoal } from '@/modules/acquisition/daily';
import { getStorefront } from '@/modules/storefront';
import { Publish } from './publish';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { analyticsAsOf, businessToday } from '@/lib/as-of';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt as n, faPct as pct, faToman as money } from '@/lib/format';
import { CHANNELS, CHANNEL_FA as titles, getAcquisitionReport } from '@/modules/acquisition';
import { ASKED_FA } from '@/modules/inquiries';
import {
  trackingPlans,
  currentPlan,
  installed,
  archive,
  progress,
  discovery,
  type Plan,
} from '@/modules/acquisition/plan';

import { coach, allocation, compare, targets } from '@/lib/acquisition-plan';
import { Setup } from './setup';
import { planAction } from './actions';
import css from './plan.module.css';
export const dynamic = 'force-dynamic';
const notices: Record<string, string> = {
  started: 'برنامه شروع شد. اولین اقدام را ببینید.',
  saved: 'اعداد دوره به‌روز شدند.',
  closed: 'نتیجه در سوابق ثبت شد.',
  answered: 'پاسخ انجام‌شده ثبت شد.',
  invalid: 'عددها و متن را بررسی کنید. دو پاسخ باید متفاوت باشند.',
  stale: 'برنامه یا تاریخ تغییر کرده است. قبل از ثبت دوباره، وضعیت تازه را ببینید.',
};
const decisions: Record<string, string> = { stop: 'توقف', repeat: 'تکرار محدود', adapt: 'تغییر روش' };
function Hidden({ p, day }: { p: Plan; day: string }) {
  return (
    <>
      <input type="hidden" name="id" value={p.id} />
      <input type="hidden" name="revision" value={p.revision} />
      <input type="hidden" name="day" value={day} />
    </>
  );
}
function Running({
  p,
  data,
  day,
  capacity,
}: {
  capacity: import('@/lib/acquisition-plan').Capacity;
  p: Plan;
  data: Awaited<ReturnType<typeof progress>>;
  day: string;
}) {
  const { spec: s, reach, spent, days } = p;
  const { facts: f, queue, mix } = data;
  const t = targets(s)!;
  const c = coach(s, f, days, reach, spent, capacity);
  const result = compare(f.a, f.b, p.ready);
  return (
    <>
      <section className={css.hero}>
        <span>
          از {faDate(p.first)} تا {faDate(p.ends)} · فرصت خرید هر نفر {n(p.windowDays)} روز · مربی جذب ·{' '}
          {titles[s.channel]} · {n(days)} روز برای جذب
        </span>
        <h2>{c.action}</h2>
        {!!days && !c.paused && (
          <span>
            نیاز روزانه با فرض‌های برنامه · {n(c.views)} مخاطب و {n(c.today)} استعلام تازه · {n(f.waiting)}{' '}
            پاسخ در صف
          </span>
        )}
        <span>
          {c.cash == null
            ? 'هزینه هنوز ثبت نشده'
            : 'مانده بودجه ' + money(c.cash) + ' · حداکثر سهم امروز ' + money(c.daily)}
        </span>
        <progress aria-label="پیشرفت تعداد خریداران" value={Math.min(f.buyers, t.buyers)} max={t.buyers} />
        <span>
          {n(f.buyers)} از {n(t.buyers)} خریدار · {c.gaps}
        </span>
        {c.action !== c.forecast && <span>{c.forecast}</span>}
        <div className={css.links}>
          <a href={f.waiting ? '#responses' : '#record'}>{f.waiting ? 'مشاهده صف پاسخ' : 'ثبت عملکرد'}</a>
          <Link href="/inquiries#new-h">ثبت استعلام</Link>
          <Link href="/inquiries#shop-h">انتشار ویترین</Link>
        </div>
      </section>
      <section className="card card-body">
        <h2>از دیده شدن تا خرید دوم</h2>
        <p>
          {faDate(p.first)} تا {faDate(p.ends)} · {s.audience}
        </p>
        <div className={css.grid}>
          {[
            ['مخاطب گزارش‌شده', (reach == null ? 'نامشخص' : n(reach)) + ' از ' + n(t.reach)],
            ['استعلام‌کننده جدید و شناخته‌شده', n(f.people) + ' از ' + n(t.leads)],
            ['خرید تا ' + n(p.windowDays) + ' روز پس از استعلام', n(f.converted) + ' از ' + n(f.people)],
            ['نرخ خرید با فرصت کامل خرید', f.mature ? pct(f.matureBuyers / f.mature) : 'هنوز زود است'],
            ['درخواست باز در انتظار خرید', n(f.pipeline)],
            ['خرید اول کل فروشگاه در دوره اجرا', n(f.storeBuyers) + ' · ' + money(f.storeSales)],
            ['خرید دیرهنگام در مهلت برنامه', n(f.late)],
            ['خرید با پیوند برنامه یا منبع همسان', n(f.matched)],
            ['مانده این خریدها پس از هزینه برنامه', money(c.sourceNet)],
            ['خریداران گروه استعلام برنامه', n(f.buyers) + ' از ' + n(t.buyers)],
            ['فروش فاکتورهای اول', money(f.sales) + ' از ' + money(s.revenue)],
            ['خرید دوم در دوره', n(f.second)],
            ['سود برآوردی پس از هزینه‌ها', money(c.net) + ' از ' + money(s.profit)],
            [
              'هزینه ثبت‌شده به ازای خریدار جدید',
              spent == null || !f.buyers ? '—' : money(Math.round(spent / f.buyers)),
            ],
          ].map(([label, v]) => (
            <div className={css.tile} key={label}>
              {label}
              <br />
              <b>{v}</b>
            </div>
          ))}
        </div>
        <p>
          فروش کل فروشگاه جداست. فقط اولین خرید در مهلت نخستین استعلام واجد شرایط به یک برنامه می‌رسد. خرید
          دیرهنگام را دوباره جمع نکنید. تطابق منبع به‌تنهایی اثبات اثر نیست. اعداد فروش و سود، اثر قطعی تبلیغ
          را نشان نمی‌دهند. {n(f.anonymous)} استعلام بدون شناسه از مقایسه کنار گذاشته شد.
        </p>
        {f.costMissing > 0 && <p>بهای کالا در {n(f.costMissing)} خرید اول ناقص است. سود فعلاً نامشخص است.</p>}
        <details>
          <summary>منبع آشنایی اولیه خریداران و فرض‌های آغاز</summary>
          {mix.map((x) => (
            <p key={x.channel}>
              {titles[x.channel]} · {n(x.buyers)} خرید اول به ارزش {money(x.sales)} · {n(x.repeat)} خرید دوم
            </p>
          ))}
          <p>
            بودجه {money(s.budget)} · خرید اول {money(s.ticket)} · سود هر نفر {money(s.unit)} · اعتبار و ریسک{' '}
            {money(s.risk)} · تبدیل مخاطب به استعلام {n(s.contact)}٪ و استعلام به خرید {n(s.convert)}٪
          </p>
          <p>متن الف · {s.offer}</p>
          <p>متن ب · {s.alternative}</p>
        </details>
      </section>
      <section id="record" className="card card-body">
        <h2>هزینه و دسترسی برنامه</h2>
        <p>
          هزینه محل‌های متصل {money(p.linked)} · {n(p.missing)} محل بدون مبلغ. برای مسیر رایگان، صفر ثبت کن.{' '}
          <Link href="/acquisition/outreach">بررسی محل‌ها</Link>
        </p>
        <form action={planAction}>
          <Hidden p={p} day={day} />
          <input type="hidden" name="op" value="metrics" />
          <div className={css.grid}>
            <label>
              مجموع مخاطبان از شروع
              <input
                placeholder="اگر نامعلوم است خالی بگذارید"
                name="reach"
                inputMode="numeric"
                defaultValue={reach ?? ''}
              />
            </label>
            <label>
              سایر هزینه‌ها تا امروز، بدون محل‌های متصل، به تومان
              <input required name="spent" inputMode="numeric" defaultValue={p.manual ?? ''} />
            </label>
          </div>
          <small>
            جمع سایر هزینه‌ها را جایگزین کنید. اگر ندارید صفر بزنید. هر هزینه را فقط یک بار حساب کنید. این عدد
            به هزینه ماهانه کانال اضافه نمی‌شود. هزینه ریسک و تخفیف ثبت‌شده روی فاکتور را دوباره وارد نکنید.
          </small>
          <button className="btn btn-primary">ذخیره و محاسبه دوباره</button>
        </form>
      </section>
      <section className="card card-body" id="responses">
        <h2 id="reply">مشتری‌های منتظر جواب · {n(f.waiting)}</h2>
        <p>
          اولین استعلام هر شخص بدون سابقه خرید در طول برنامه، با قرعه ثابت به یکی از دو پاسخ می‌رسد. این
          آزمایش شیوه پاسخ را می‌سنجد. فقط در مسیر مجاز و با رعایت رضایت مشتری پاسخ دهید. اینجا فقط اجرای
          واقعی را ثبت کنید.
        </p>
        {!queue.length && <p>در این برنامه درخواست تازه یا زمان‌بندی‌شده برای امروز ندارید.</p>}
        {queue.map((q) => (
          <form key={q.id} className={css.tile} action={planAction}>
            <Hidden p={p} day={day} />
            <input type="hidden" name="op" value="answer" />
            <input type="hidden" name="inquiry" value={q.inquiry} />
            <input type="hidden" name="person" value={q.id} />
            <Link href={'/customers/' + q.id}>
              پرونده {q.code} · {q.product} · {ASKED_FA[q.asked as keyof typeof ASKED_FA]}
            </Link>
            <p>{q.arm === 'a' ? 'الف · ' + s.offer : 'ب · ' + s.alternative}</p>
            <button className="btn">این پاسخ را دادم</button>
          </form>
        ))}
        {f.waiting > 20 && <small>۲۰ نفر اول به ترتیب زمان درخواست نمایش داده می‌شوند.</small>}
      </section>
      <section className="card card-body">
        <h2>مقایسه دو پاسخ</h2>
        <div className={css.grid}>
          {[f.a, f.b].map((v, i) => (
            <div key={i} className={css.tile}>
              <b>گروه {i ? 'ب' : 'الف'}</b>
              <p>
                {n(v.people)} نفر · {n(v.answered)} پاسخ ثبت‌شده · {n(v.buyers)} خرید
              </p>
              <p>
                نرخ خرید {v.people ? pct(v.buyers / v.people) : '—'} · سود فاکتور اول {money(v.gain)}
              </p>
            </div>
          ))}
        </div>
        <p>{result}</p>
        <small>
          مقایسه دو پاسخ، اثر پیام نسبت به ندادن پیام را نمی‌سنجد. همه افراد تخصیص‌یافته، حتی بدون پاسخ، شمرده
          می‌شوند. تا {n(p.windowDays)} روز پس از پایان جذب برای تکمیل خریدها صبر کنید. اختلاف نرخ خرید با
          بازه‌های ۹۵٪ و سود قبل از هزینه تبلیغ بررسی می‌شود.
        </small>
        <details>
          <summary>جمع‌بندی و بستن برنامه</summary>
          <form action={planAction}>
            <Hidden p={p} day={day} />
            <input type="hidden" name="op" value="finish" />
            <label>
              تصمیم
              <select name="decision">
                {Object.entries(decisions).map(([v, label]) => (
                  <option
                    key={v}
                    value={v}
                    disabled={
                      (v !== 'stop' && (!p.ready || spent == null)) ||
                      (v === 'repeat' &&
                        (!f.matched ||
                          c.sourceNet == null ||
                          c.sourceNet <= 0 ||
                          c.net == null ||
                          (spent ?? 0) > s.budget))
                    }
                  >
                    {label}
                  </option>
                ))}
              </select>
            </label>
            <label>
              چه آموختید و چه چیزی را تغییر می‌دهید؟
              <textarea name="comment" minLength={3} maxLength={240} required />
            </label>
            <p>
              توقف زودهنگام نتیجه را با داده‌های فعلی می‌بندد. برای تکرار یا تغییر روش، بازه مقایسه باید تمام
              شده و هزینه ثبت شده باشد. برای تکرار محدود، مانده کل گروه و خریدهای با منبع همسان باید مثبت
              باشند و هزینه از بودجه فراتر نرود.
            </p>
            <button className="btn">ثبت نهایی و بستن برنامه</button>
          </form>
        </details>
      </section>
    </>
  );
}
export default async function PlanPage({
  searchParams,
}: {
  searchParams: Promise<{ result?: string; plan?: string }>;
}) {
  const claims = await getSessionClaims('/acquisition/plan');
  if (claims?.seller_role !== 'owner') redirect('/');
  const day = analyticsAsOf(),
    { result, plan: selected } = await searchParams;
  const info = await withTenant(claims, async (db) => {
    if (!(await installed(db))) return null;
    const pending = await trackingPlans(db, day);
    const p = await currentPlan(db, day, false, pending.find((x) => x.id === selected)?.id ?? null),
      goal = await storeGoal(db, day);
    const adaptive = await model(db, day),
      balance = await capacityFor(db, day, goal),
      live = p ? await progress(db, p.id) : null;
    return {
      priority: await focus(
        db,
        day,
        adaptive,
        balance,
        p && live ? coach(p.spec, live.facts, p.days, p.reach, p.spent, balance).action : null,
      ),
      pending,
      p,
      live,
      history: await archive(db),
      goal,
      adaptive,
      pipeline: await pipeline(db, day, goal.month_end),
      balance,
      shop: await getStorefront(db),
      market: await discovery(db, day),
      rows: await getAcquisitionReport(db, day, 90),
    };
  });
  if (!info)
    return (
      <main className="shell">
        <h1>برنامه جذب</h1>
        <p>پس از به‌روزرسانی پایگاه داده فعال می‌شود.</p>
        <Link href="/acquisition">تحلیل کانال‌ها</Link>
      </main>
    );
  const { goal: g, market: m, p, history, rows } = info;
  const sales = g.revenue.target ? Math.max(0, g.revenue.target - g.revenue.actual) : null;
  const profit = g.goal ? Math.max(0, g.goal.target - g.profit_so_far) : null;
  const blocked = history
    .filter(
      (h, i) =>
        history.findIndex((k) => k.spec.channel === h.spec.channel) === i &&
        (h.decision === 'stop' || (h.review.net != null && h.review.net < 0)),
    )
    .map((h) => h.spec.channel);
  const eligible = rows.map((r) => (blocked.some((ch) => ch === r.channel) ? { ...r, payback: null } : r));
  const { known, split } = allocation(eligible, 0);
  const primary = m.audience.find((a) => a.profit != null && a.profit > 0);
  const anchor = [g.month_start, g.month_end, g.revenue.target, g.goal?.target].join('/');
  const capacity = info.balance;
  const decision = p && info.live ? coach(p.spec, info.live.facts, p.days, p.reach, p.spent, capacity) : null;
  return (
    <main className={'shell ' + css.wrap}>
      <header>
        <h1>برنامه جذب مشتری و توسعه بازار</h1>
        <Link href="/acquisition/hub">مرکز جذب تا خرید اول</Link>
        <nav className={css.links}>
          <Link href="/acquisition">تحلیل کانال‌ها</Link>
          <Link href="/growth">مربی رشد</Link>
          <Link href="/inquiries">استعلام‌ها</Link>
          <Link href="/goal">هدف فروشگاه</Link>
        </nav>
      </header>
      {info.pending.length > 0 && (
        <section className="card card-body">
          <h2>پیگیری برنامه‌های قبلی</h2>
          <p>
            تا پایان فرصت خرید، فاکتورهای جدید خودکار بررسی می‌شوند. برای شروع برنامه بعدی لازم نیست قبلی را
            ببندید.
          </p>
          <form>
            <label>
              انتخاب برنامه
              <select name="plan" defaultValue={selected ?? ''}>
                <option value="">برنامه جاری یا شروع برنامه جدید</option>
                {info.pending.map((x) => (
                  <option key={x.id} value={x.id}>
                    {titles[x.channel]} · {faDate(x.first)} · {x.ready ? 'آماده ارزیابی' : 'در انتظار خرید'}
                  </option>
                ))}
              </select>
            </label>
            <button className="btn">نمایش برنامه</button>
          </form>
        </section>
      )}
      {(!p || p.days > 0) && <Focus data={info.priority} />}
      {result && Object.hasOwn(notices, result) && (
        <p role="status" className="notice">
          {notices[result]}
        </p>
      )}
      <div className={css.tile}>
        مانده هدف فروش {money(sales)} · مانده هدف سود {money(profit)} · تا {faDate(g.month_end)}
        {p && p.spec.anchor !== anchor && (
          <p>
            هدف یا دوره فروشگاه تغییر کرده است. برنامه قبلی خودکار تغییر نمی‌کند. قبل از هزینه بیشتر آن را
            مرور کنید.
          </p>
        )}
      </div>
      <Adaptive m={info.adaptive} p={info.pipeline} gap={sales} />
      {!p && (
        <details>
          <summary>ظرفیت مشتریان و شواهد برنامه</summary>
          <Priority info={info.balance} />
        </details>
      )}
      {day !== businessToday() ? (
        <p>در تاریخ آزمایشی فقط مرور اطلاعات فعال است.</p>
      ) : p && info.live ? (
        <Running capacity={capacity} p={p} data={info.live} day={day} />
      ) : null}
      {p && p.days > 0 && decision && !decision.paused && (
        <Publish
          audience={p.spec.audience}
          channel={p.spec.channel}
          code={info.shop.enabled ? info.shop.code : null}
          labels={titles}
          channels={CHANNELS}
          split={
            allocation(eligible, Math.max(0, decision.daily ? p.spec.budget - (p.spent ?? p.spec.budget) : 0))
              .split
          }
        />
      )}
      {blocked.length > 0 && (
        <p>
          با توجه به توقف یا زیان آخرین برنامه، این کانال‌ها از تقسیم پیشنهادی کنار گذاشته شدند. پیش از
          استفاده علت را بررسی کنید · {blocked.map((k) => titles[k]).join('، ')}
        </p>
      )}
      <details className="card card-body"><summary>کدام مشتری‌ها دنبال کالا هستند؟</summary>
        <p>
          ۹۰ روز کامل اخیر · {n(m.buyers)} خریدار تازه · منبع شناخته‌شده {pct(known)}
        </p>
        {primary ? (
          <p>
            برای شروع، خریداران «{primary.category}» از {titles[primary.channel]} را بررسی کنید. میانگین سود
            خرید اول این گروه {money(primary.profit)} بوده است.
          </p>
        ) : (
          <p>
            هنوز گروهی با دست‌کم پنج مشتری و سود مثبت مستند ندارید. یک نیاز مشخص را از استعلام‌ها انتخاب و
            منبع آشنایی را ثبت کنید.
          </p>
        )}
        <details>
          <summary>گروه‌های خرید و تقاضای پاسخ‌نگرفته</summary>
          <p>
            هر نفر با دسته گران‌ترین ردیف اولین فاکتور شناخته می‌شود. سود قبل از تبلیغات است. برای مقایسه خرید
            دوم، مشتریان قدیمی‌تر زمان بیشتری داشته‌اند.
          </p>
          {m.audience.map((a, i) => (
            <div className={css.tile} key={i}>
              {a.category} · {titles[a.channel]} · {n(a.people)} نفر · متوسط خرید {money(a.avg)} · سود{' '}
              {money(a.profit)} · {n(a.repeat)} خرید مجدد
            </div>
          ))}
          <h3>فرصت‌های محلی</h3>
          {m.cities.length === 0 && (
            <p>
              هنوز شهری با پنج متقاضی جدید دارای شهر ثبت‌شده و {n(info.balance.windowDays)} روز فرصت خرید
              نداریم.
            </p>
          )}
          {m.cities.map((x) => (
            <p key={x.city}>
              {x.city} · از {n(x.people)} متقاضی تازه، {n(x.buyers)} نفر طی {n(info.balance.windowDays)} روز
              خرید کردند.{' '}
              {x.people > x.buyers ? 'هزینه ارسال و امکان تحویل را در یک پیشنهاد محلی بررسی کنید.' : ''}
            </p>
          ))}
          <small>این داده فقط درباره متقاضیان ثبت‌شده فروشگاه است. اندازه بازار شهر را نشان نمی‌دهد.</small>
          <h3>درخواست بدون خرید</h3>
          {m.demand.length === 0 && <p>هنوز محصولی با سه درخواست بدون خرید ثبت نشده است.</p>}
          {m.demand.map((d, i) => (
            <div key={i} className={css.tile}>
              {d.product} · {n(d.lost)} از {n(d.people)} درخواست بی‌نتیجه ·{' '}
              {d.stock > d.price
                ? 'ابتدا امکان تأمین را بسنجید'
                : d.price
                  ? 'ارزش خرید را در کنار قیمت توضیح دهید'
                  : 'یک دعوت مشخص به مشاوره را امتحان کنید'}
            </div>
          ))}
          <Link href="/inquiries#lost-h">بررسی تقاضای ازدست‌رفته</Link>
        </details>
      </details>
      {!p && day === businessToday() && (
        <>
          <details><summary>کیمیا چطور این پیشنهاد را انتخاب کرد؟</summary><p>
            مبلغ و سود خرید اول از سابقه فروش پیشنهاد می‌شوند. برای نمونه‌های کوچک یا هزینه ناقص، عدد را
            خودتان وارد کنید. کانال پیشنهادی به حداقل ۱۰ مشتری، پوشش منبع ۶۰٪، بازگشت هزینه ثبت‌شده و ارزش
            برآوردی حداقل سه برابر هزینه نیاز دارد.
          </p>
          <p>
            ۹۰ روز · {n(info.balance.rates.sent)} درخواست از {n(info.balance.rates.views)} بازدید صفحه و{' '}
            {n(info.balance.rates.won)} خرید اول از {n(info.balance.rates.leads)} متقاضی شناسایی‌شده با فرصت
            {n(info.balance.windowDays)} روزه. این دو نرخ مربوط به دو جامعه متفاوت‌اند. بازدید معادل مخاطب
            یکتا نیست.
          </p>
          <p>
            درصدها نمونه فروشگاه‌اند. اگر خالی‌اند، برای جمع‌آوری اطلاعات{' '}
            <Link href="/acquisition/outreach">از یک محل بدون هدیه شروع کنید</Link>. هیچ نرخی را حدس نزنید.
          </p>
          </details><details
            open={
              (!info.balance.covered && info.balance.contact > 0 && info.balance.convert > 0) || undefined
            }
          >
            <summary>تنظیم برنامه جذب با اختیار مالک</summary>
            <Setup
              sales={sales}
              profit={profit}
              day={day}
              anchor={anchor}
              rows={eligible}
              labels={titles}
              channels={CHANNELS}
              initial={split[0]?.channel ?? 'direct'}
              defaultAudience={
                primary && primary.category !== 'بدون دسته' ? 'خریداران ' + primary.category : ''
              }
              base={{
                revenue: sales == null ? 0 : (info.balance.rest ?? -1),
                profit: info.balance.net ?? -1,
                ticket: m.buyers >= 10 ? (m.ticket ?? -1) : -1,
                unit: m.buyers >= 10 && m.unit && m.unit > 0 ? m.unit : -1,
                risk: -1,
                budget: 0,
                duration: Math.min(90, info.balance.days),
                contact: info.balance.contact,
                convert: info.balance.convert,
              }}
            />
          </details>
        </>
      )}
      {!!history.length && (
        <section className="card card-body">
          <h2>یادگیری از ده برنامه اخیر</h2>
          {history.map((h, i) => (
            <details key={i}>
              <summary>
                {faDate(h.first)} · {titles[h.spec.channel]} · {decisions[h.decision]} · {n(h.review.buyers)}{' '}
                خریدار
              </summary>
              <p>
                {h.spec.audience} · فروش {money(h.review.sales)} · سود پس از هزینه‌ها {money(h.review.net)}
              </p>
              <p>{h.review.result}</p>
              <p>{h.review.comment}</p>
            </details>
          ))}
        </section>
      )}
    </main>
  );
}
