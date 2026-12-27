import {
  model,
  modes,
  occasions,
  pipeline,
  advocates,
  acquisitionFirst,
} from '@/modules/acquisition/adaptive';
import { Adaptive } from '../adaptive';
import { barriers, reply } from '@/modules/hub/commerce';
import { capacityFor, storeGoal } from '@/modules/acquisition/daily';
import { Launch } from './launch';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { listTeam } from '@/modules/team';
import { currentPlan, progress } from '@/modules/acquisition/plan';
import { coach, targets } from '@/lib/acquisition-plan';
import { CHANNEL_FA, type Channel } from '@/modules/acquisition';
import { available, details } from '@/modules/hub/data';
import { tools, stages, response } from '@/modules/hub/guide';
import { change } from './actions';
import Share from './share';
import css from './hub.module.css';
const fa = (x: number) => Number(x).toLocaleString('fa-IR');
const price = (x: number) => fa(x) + ' تومان';
const results: Record<string, string> = {
  saved: 'تغییر ثبت شد.',
  closed: 'همکاری بسته شد.',
  active: 'همکاری فعال و پیوند ساخته شد.',
  stale: 'درخواست تغییر کرده یا دسترسی کافی نیست.',
  margin: 'ظرفیت دو طرف یا سود پس از هدیه و سهم معرف کافی نیست. پیشنهاد را با شرایط تازه بررسی کنید.',
  error: 'ثبت نشد. مقدارها، مجوز، تکراری نبودن درخواست و سود هدیه را بررسی کن.',
};
function Op({ op, id }: { op: string; id?: string }) {
  return (
    <>
      <input type="hidden" name="op" value={op} />
      <input type="hidden" name="id" value={id ?? ''} />
    </>
  );
}
export default async function Page({ searchParams }: { searchParams: Promise<{ result?: string }> }) {
  const c = await getSessionClaims('/acquisition/hub');
  if (c?.seller_role !== 'owner') redirect('/');
  const { result } = await searchParams,
    day = analyticsAsOf();
  const data = await withTenant(c, async (db) => {
    if (!(await available(db))) return null;
    const p = await currentPlan(db, day),
      goal = p ? targets(p.spec) : null;
    const stats = p ? (await progress(db, p.id)).facts : null;
    const adaptive = await model(db, day);
    const target = await storeGoal(db, day);
    const cap = await capacityFor(db, day, target);
    const report = p && stats ? coach(p.spec, stats, p.days, p.reach, p.spent, cap) : null;
    return {
      ...(await details(db, day, report?.liveNeed ?? null, acquisitionFirst(adaptive))),
      cap,
      adaptive,
      pipeline: await pipeline(db, day, target.month_end),
      advocates: await advocates(db, day),
      team: (await listTeam(db)).filter((t) => t.status === 'active' && t.role === 'staff' && !t.pos_only),
      p,
      goal,
      stats,
      report,
    };
  });
  if (!data) return <main className="shell">به‌روزرسانی پایگاه داده برای مرکز جذب لازم است.</main>;
  const {
    store: s,
    validation,
    tests,
    pages,
    other,
    trials,
    hint,
    team,
    mine,
    others,
    deals,
    leads,
    goal,
    stats,
    p,
    report,
    invited,
    categories,
  } = data;
  const safe = s.gate.ok && s.referral && s.kind === 'wallet' && s.gift > 0;
  const recommendation = Math.floor((s.gate.avg_profit ?? 0) * 0.2);
  return (
    <main className={'shell ' + css.hub}>
      <header>
        <Link href="/growth">مربی رشد</Link>
        <h1>از معرفی تا اولین خرید</h1>
        <p>
          {report?.action ??
            (data.cap.waiting
              ? hint.action
              : data.cap.covered
                ? 'با برآورد فعلی هدف پوشش دارد. تبلیغ تازه را متوقف کن.'
                : data.cap.hold || hint.action)}
        </p>
        <div className={css.metrics}>
          <span>
            <b>{fa(hint.due)}</b>پیگیری امروز در کل فروشگاه
          </span>
          <span>
            <b>{fa(hint.pages)}</b>صفحه فعال
          </span>
          <span>
            <b>{fa(hint.links)}</b>همکاری فعال
          </span>
        </div>
        {goal && stats && p && report ? (
          <>
            <p>
              خرید اول {fa(stats.buyers)} از {fa(goal.buyers)} · درآمد خرید اول {price(stats.sales)} از{' '}
              {price(p.spec.revenue)}
            </p>
            <p>
              {report.net === null
                ? 'برای محاسبه سود پس از جذب، بهای کالا و هزینه واقعی جذب لازم است.'
                : 'سود خرید اول پس از هزینه جذب و ذخیره ریسک ' +
                  price(report.net) +
                  ' از ' +
                  price(p.spec.profit)}
            </p>
            <p>{report.gaps}</p>
            <p>{report.forecast}</p>
          </>
        ) : (
          <p>با تعیین هدف، فاصله تا درآمد و سود مورد نظر اینجا نمایش داده می‌شود.</p>
        )}
        <Link href="/acquisition/outreach">یافتن مخاطب تازه و بررسی نتیجه هر محل</Link>
        <Link href="/acquisition/plan">برنامه جذب و سنجش نتیجه</Link>
      </header>
      {result && (
        <div role="status" className="notice">
          {/^invited\d+$/.test(result)
            ? fa(+result.slice(7)) + ' دعوت جدید آماده شد. ارسال تابع رضایت، بودجه و تنظیمات پیام است.'
            : Object.hasOwn(results, result)
              ? results[result]
              : ''}
        </div>
      )}
      <nav>
        {[
          ['invite', 'معرفی'],
          ['landing', 'صفحات'],
          ['leads', 'پیگیری'],
          ['partners', 'همکاری'],
          ['sms', 'پیامک'],
        ].map(([id, t]) => (
          <a key={id} href={'#' + id}>
            {t}
          </a>
        ))}
      </nav>
      <Launch p={p} day={day} f={stats} report={report} />
      <section id="model">
        <Adaptive m={data.adaptive} p={data.pipeline} hub />
        <form action={change}>
          <Op op="model" />
          <label>
            ماهیت فروش
            <select name="mode" defaultValue={data.adaptive.manual ?? ''}>
              <option value="">تشخیص خودکار</option>
              {Object.entries(modes)
                .filter(([k]) => k !== 'cold')
                .map(([k, v]) => (
                  <option key={k} value={k}>
                    {v}
                  </option>
                ))}
            </select>
          </label>
          <small>
            اگر هر قرارداد یا رویداد یک‌بار اتفاق می‌افتد، نوع فروش را مشخص کن. در حالت پروژه‌ای و یک‌باره
            پیشنهاد جدید برای بازگرداندن خریدار قبلی تولید نمی‌شود.
          </small>
          <button>ذخیره مسیر رشد</button>
        </form>
      </section>
      <section id="invite">
        {s.allow_single ? (
          <form action={change}>
            <Op op="single" />
            <p>معرف تک‌خرید با تأیید مالک فعال است.</p>
            <button>بازگشت به شرط خرید تکراری</button>
          </form>
        ) : data.adaptive.manual &&
          acquisitionFirst(data.adaptive) &&
          s.referral &&
          s.min_referrer_orders === 2 ? (
          <details>
            <summary>پذیرش معرف با یک خرید معتبر</summary>
            <form action={change}>
              <Op op="single" />
              <input type="hidden" name="single" value="yes" />
              <p>
                خرید باید حداقل {price(s.minimum)} باشد و مهلت {fa(Math.max(1, s.hold_days))} روزه گذشته باشد.
                شرایط رضایت و کنترل تقلب برقرار می‌ماند. تغییر این گزینه دعوت روزانه را تا تنظیم دوباره سهمیه
                خاموش می‌کند. ذخیره دوباره مسیر رشد این اجازه را لغو می‌کند.
              </p>
              <label>
                <input required name="agree" type="checkbox" />
                شرط یک خرید را برای معرفی و پاداش‌های فعلی تأیید می‌کنم.
              </label>
              <button>تأیید شرط یک خرید</button>
            </form>
          </details>
        ) : null}
        {data.advocates.length > 0 && (
          <details>
            <summary>ارزش معرف‌ها در ۳۶۵ روز اخیر</summary>
            {data.advocates.map((a) => (
              <p key={a.code}>
                {a.code} · {fa(a.n)} معرفی پاداش‌گرفته · {fa(a.repeat)} خریدار با خرید مجدد · سود خرید خود فرد{' '}
                {a.direct == null ? 'نامشخص' : price(a.direct)} · سود خرید معرفی‌شده‌ها{' '}
                {a.introduced == null ? 'نامشخص' : price(a.introduced)} · اعتبار صادرشده برای دو طرف{' '}
                {price(a.wallet)} · {fa(a.points)} امتیاز
              </p>
            ))}
            <small>
              تا ۱۰ معرف اول · سود فاکتورها و پاداش صادرشده جدا هستند. اعتبار مصرف‌شده را دوباره از سود کم
              نکن. این ارقام فروش افزوده را اثبات نمی‌کنند.
            </small>
          </details>
        )}
        <h2>۱ · دعوت دوستان</h2>
        <p>
          مشتری راضی با خرید تکراری و اجازه پیامک در اولویت است. شکایت حل‌نشده، نشانه تقلب، گروه شاهد و دعوت
          قبلی مانع انتخاب خودکارند.
        </p>
        <p>
          {s.gate.avg_profit != null
            ? 'میانگین سود مبنا ' + price(s.gate.avg_profit) + ' برای ' + fa(s.gate.orders) + ' خرید.'
            : 'برای ارزیابی، حداقل ۱۰ خرید معتبر در یک سال لازم است.'}
        </p>
        {s.reward != null && (
          <p>
            هدیه دوست {price(s.gift)} · پاداش معرف{' '}
            {s.kind === 'wallet' ? price(s.reward) : fa(s.reward) + ' امتیاز'} · حداقل سفارش{' '}
            {price(s.minimum)} · انتظار مرجوعی {fa(s.hold_days)} روز
          </p>
        )}
        {s.kind !== 'points' && (
          <details>
            <summary>تنظیم پاداش معرفی برای کل فروشگاه</summary>
            <p>
              پیشنهاد اولیه، حدود یک‌پنجم میانگین سود برای مجموع دو پاداش است. این انتخاب تضمین سود هر خرید
              نیست. تغییر مبلغ روی برنامه معرفی و پیوندهای جاری هم اثر دارد و دعوت خودکار را متوقف می‌کند.
            </p>
            <form action={change}>
              <Op op="rewards" />
              <label>
                هدیه دوست به تومان
                <input
                  name="gift"
                  inputMode="numeric"
                  required
                  defaultValue={s.gift ?? (recommendation ? Math.floor(recommendation / 2) : '')}
                />
              </label>
              <label>
                پاداش معرف به تومان
                <input
                  name="reward"
                  inputMode="numeric"
                  required
                  defaultValue={s.reward ?? (recommendation ? Math.ceil(recommendation / 2) : '')}
                />
              </label>
              <label>
                <input required name="agree" type="checkbox" />
                فعال‌سازی برنامه معرفی با این مبالغ را تأیید می‌کنم.
              </label>
              <button>ثبت پاداش‌ها</button>
            </form>
          </details>
        )}
        {!safe && (
          <p>برای دعوت خودکار، برنامه فعال با پاداش اعتباری و مجموع دو پاداش کمتر از میانگین سود لازم است.</p>
        )}
        {!s.messaging_enabled && (
          <p>
            پیام‌رسانی فروشگاه خاموش است. <Link href="/settings">بررسی تنظیمات</Link>
          </p>
        )}
        <p>
          اولویت با معرفی موفق قبلی، خرید اخیر و تکرار خرید در روزهای متفاوت است. سقف روزانه فعلی{' '}
          {fa(hint.quota)} نفر · {hint.quota ? 'فعال با بررسی روزانه' : 'خاموش'}
        </p>
        {safe && (
          <form action={change}>
            <Op op="quota" />
            <input type="hidden" name="cost" value={s.gift + s.reward} />
            <label>
              تعداد دعوت روزانه از ۱ تا ۲۰
              <input name="quota" type="number" min={1} max={20} defaultValue={hint.quota || 1} required />
            </label>
            <label>
              <input required name="agree" type="checkbox" />
              دعوت با متن ذخیره‌شده را هر روز تا این سقف تأیید می‌کنم.
            </label>
            <button>ذخیره و فعال‌سازی</button>
          </form>
        )}
        {hint.quota > 0 && (
          <div className={css.row}>
            <form action={change}>
              <Op op="invite" />
              <button>بررسی سهمیه امروز</button>
            </form>
            <form action={change}>
              <Op op="quota" />
              <input type="hidden" name="quota" value="0" />
              <button>توقف دعوت‌های بعدی</button>
            </form>
          </div>
        )}
        <Link href="/settings/coach-copy">ویرایش متن پیش از فعال‌سازی</Link>
        <details>
          <summary>۲۵ دعوت اخیر و نتیجه معرفی</summary>
          {!invited.length && <p>دعوت تازه‌ای ثبت نشده است.</p>}
          {invited.map((x) => (
            <article key={x.id}>
              {x.code} · {fa(x.referrals)} معرفی · {fa(x.rewarded)} پاداش قطعی
              {x.gift_code && (
                <>
                  <small>پیوند فقط برای همین معرف است. آن را عمومی نکن.</small>
                  <Share path={'/g/' + x.gift_code} />
                </>
              )}
            </article>
          ))}
        </details>
        <Link href="/gifts">گزارش هدیه و خرید معرفی‌شده‌ها</Link>
      </section>
      <section id="landing">
        <h2>۲ · صفحه جذب بساز</h2>
        {!s.enabled ? (
          <Link href="/inquiries#shop-h">ابتدا ویترین فروشگاه را فعال کن</Link>
        ) : (
          <details open={!pages.length}>
            <summary>صفحه جدید با قیمت و موجودی ویترین</summary>
            <form action={change}>
              <Op op="page" />
              <label>
                عنوان
                <input
                  name="title"
                  defaultValue={
                    p?.spec.launch ? p.spec.launch.city + ' · ' + p.spec.audience.slice(0, 25) : undefined
                  }
                  placeholder="با چه بودجه‌ای دنبال هدیه‌ای؟"
                  required
                  minLength={3}
                  maxLength={90}
                />
              </label>
              <label>
                عنوان دوم برای آزمایش اختیاری
                <input
                  name="alternate"
                  minLength={3}
                  maxLength={90}
                  placeholder="یک عنوان متفاوت برای همان پیشنهاد"
                />
              </label>
              <label>
                پیشنهاد به مشتری
                <textarea
                  name="detail"
                  defaultValue={p?.spec.launch ? p.spec.offer : undefined}
                  placeholder="مبلغی که در نظر داری رو بنویس تا انتخاب‌های مناسب رو ببینی."
                  required
                  minLength={3}
                  maxLength={300}
                />
              </label>
              <label>
                چند روز بعد از درخواست، خرید به این صفحه مرتبط باشد؟
                <input type="number" name="window_days" defaultValue={14} min={1} max={90} required />
              </label>
              <label>
                ابزار رایگان
                <select name="tool">
                  {Object.entries(tools).map(([v, t]) => (
                    <option key={v} value={v}>
                      {t}
                    </option>
                  ))}
                </select>
              </label>
              <label>
                دسته کالا
                <select name="category">
                  <option value="">کل ویترین</option>
                  {categories.map((x) => (
                    <option key={x.name}>{x.name}</option>
                  ))}
                </select>
              </label>
              <label>
                منبع انتشار
                <select name="channel" defaultValue={p?.spec.launch ? 'offline' : undefined}>
                  {Object.entries(CHANNEL_FA)
                    .filter(([k]) => k !== 'unknown')
                    .map(([v, t]) => (
                      <option key={v} value={v}>
                        {t}
                      </option>
                    ))}
                </select>
              </label>
              <label>
                رنگ صفحه
                <select name="theme">
                  <option value="jade">یشمی</option>
                  <option value="wine">آلبالویی</option>
                  <option value="indigo">لاجوردی</option>
                </select>
              </label>
              <button>ایجاد صفحه عمومی</button>
            </form>
          </details>
        )}
        <Link href="/content/studio">طراحی محتوای انتشار</Link>
        <p>
          هر نفر در هر صفحه یک بار شمرده می‌شود. از میان تماس‌های معتبر پیش از اولین فاکتور، مبلغ کامل به
          آخرین تماس می‌رسد. در روش سهم برابر، همان مبلغ بین مسیرهای متفاوت تقسیم می‌شود. این دو عدد را جمع
          نکنید. برای استعلام عادی و هدیه ۱۴ روز و برای پیام ارسالی، مهلت همان کارزار ملاک است. هم‌زمانی
          به‌تنهایی اثر تبلیغ را ثابت نمی‌کند.
        </p>
        <details>
          <summary>سایر مسیرهای خرید اول</summary>
          {!other.length && <p>خرید مرتبط دیگری ثبت نشده است.</p>}
          {other.map((x) => (
            <p key={x.source}>
              {x.source.startsWith('campaign:')
                ? 'کارزار ' + x.label
                : x.source.startsWith('gift:')
                  ? x.source === 'gift:friend'
                    ? 'معرفی دوست'
                    : 'هدیه ' + x.source.slice(5)
                  : (CHANNEL_FA[x.source as Channel] ??
                    (
                      {
                        website: 'ویترین',
                        phone: 'تلفن',
                        in_store: 'حضوری',
                        instagram_dm: 'پیام اینستاگرام',
                      } as Record<string, string>
                    )[x.source] ??
                    x.source)}{' '}
              · اولین تماس {fa(x.firsts)} · آخرین تماس {fa(x.buyers)} خرید به ارزش {price(x.sale)} · نقش کمکی{' '}
              {fa(x.assists)} · سهم برابر {price(Math.round(x.shared))}
            </p>
          ))}
        </details>
        <details>
          <summary>چند خرید اول احتمالاً به خاطر پیام بوده است؟</summary>
          <p>
            در ۲۰ کارزار اخیر دارای مشتری بدون خرید قبلی، کل گروه هدف را حتی اگر پیام نرسیده باشد با گروه بدون
            پیام مقایسه می‌کنیم. اختلاف نرخ‌ها یک برآورد است. هم‌پوشانی بازه‌های ۹۵ درصدی را نامطمئن در نظر
            می‌گیریم.
          </p>
          {!trials.length && <p>هنوز گروه قابل بررسی وجود ندارد.</p>}
          {trials.map((x, i) => (
            <p key={i}>
              {x.name} · هدف {fa(x.bt)} خرید از {fa(x.nt)} · شاهد {fa(x.bc)} از {fa(x.nc)} ·{' '}
              {!x.mature ? (
                'مهلت خرید تمام نشده است.'
              ) : !x.clean ? (
                'تخصیص یا ارسال قابل تأیید نیست.'
              ) : !x.effect ? (
                'حداقل ۳۰ نفر در هر گروه لازم است.'
              ) : (
                <>
                  نرخ پایه {fa(x.effect.baseline * 100)}٪ · اختلاف {fa(x.effect.delta * 100)} واحد درصد ·{' '}
                  {x.effect.clear
                    ? 'تفاوت برآوردی در گروه هدف ' + fa(Math.round(x.effect.delta * x.nt)) + ' خرید'
                    : 'تفاوت نامطمئن است.'}
                </>
              )}
            </p>
          ))}
        </details>
        <details>
          <summary>از بازدید تا خرید و آزمون عنوان‌ها</summary>
          <p>
            بازدید در هر زبانه تا ۲۴ ساعت یک بار شمرده می‌شود. خروج تقریبی یعنی فرم شروع نشده است. ارسال فقط
            درخواست جدید است. خرید به اولین درخواست ثبت‌شده در آزمایش‌ها تعلق می‌گیرد و فقط بازدیدهای با مهلت
            کامل بررسی می‌شوند. این آمار با گزارش آخرین تماس جمع نمی‌شود.
          </p>
          {!tests.length && <p>هنوز بازدید ثبت نشده است.</p>}
          {tests.map((t) => (
            <article key={t.id}>
              {t.arms.map((a) => (
                <p key={a.arm}>
                  <strong>{a.arm === 'a' ? a.title : a.alternate}</strong> · {fa(a.views)} بازدید،{' '}
                  {fa(a.views - a.forms)} خروج تقریبی، {fa(a.forms)} شروع فرم، {fa(a.sent)} درخواست جدید،{' '}
                  {fa(a.buyers)} خرید از {fa(a.mature)} بازدید کامل{' '}
                  {a.mature ? ' (' + fa(Math.round((1000 * a.buyers) / a.mature) / 10) + '٪)' : ''}
                </p>
              ))}
              <p>
                {t.headline
                  ? 'عنوان پیشنهادی برای آزمون بعدی «' + t.headline + '»'
                  : t.arms[0].alternate
                    ? 'هنوز برتری قابل اتکا نیست. دست‌کم ۵۰ بازدید کامل برای هر عنوان، ۱۰ خرید در مجموع و جدایی بازه‌های ۹۵ درصدی لازم است.'
                    : 'برای مقایسه، صفحه جدید با دو عنوان بساز.'}
              </p>
              <p>
                {t.arms.some((a) => a.views >= 30 && a.forms * 5 < a.views)
                  ? 'پیش از افزایش بودجه، تناسب عنوان و نیاز مخاطب را بازبینی کن.'
                  : t.arms.some((a) => a.forms >= 15 && a.sent * 2 < a.forms)
                    ? 'بسیاری فرم را نیمه‌کاره رها کرده‌اند. شرایط تماس و موجودی را واضح‌تر توضیح بده.'
                    : ''}
              </p>
            </article>
          ))}
        </details>
        {pages.map((x) => (
          <article key={x.id}>
            <strong>
              {x.title} · {CHANNEL_FA[x.channel as Channel]}
            </strong>
            <p>
              مهلت {fa(x.window_days)} روز · {fa(x.requests)} درخواست یکتا · اولین تماس {fa(x.firsts)} · آخرین
              تماس {fa(x.buyers)} خرید اول به ارزش {price(x.sale)} · نقش کمکی در {fa(x.assists)} خرید · سهم
              برابر {price(Math.round(x.shared))}
            </p>
            {s.enabled && x.active && <Share path={'/join/' + s.code + '?p=' + x.id} />}
            <form action={change}>
              <Op op="toggle" id={x.id} />
              <input type="hidden" name="on" value={x.active ? 'no' : 'yes'} />
              <button>{x.active ? 'توقف صفحه' : 'فعال کردن'}</button>
            </form>
          </article>
        ))}
      </section>
      <section id="leads">
        <h2>۳ · پیگیری تا خرید اول</h2>
        <p>
          هر نفر یک بار با آخرین درخواست باز می‌آید. آمادگی خرید، تأخیر، تکرار درخواست و مانع قیمت در اولویت
          اثر دارند. امتیاز، احتمال خرید نیست. با ثبت اولین فاکتور معتبر، نام خریدار از فهرست خارج می‌شود.
        </p>
        <Link href="/inquiries">ثبت استعلام، تأیید رضایت و نتیجه تماس</Link>
        <p>
          {validation
            ? 'در آزمون زمانی روی ' +
              fa(validation.n) +
              ' درخواست جدیدتر، میانگین خطای مربعی از ' +
              fa(validation.base) +
              ' به ' +
              fa(validation.error) +
              ' رسید. درصدها برآورد گروه‌های مشابه بر اساس راه تماس و نوع پرسش هستند.'
            : 'داده کافی یا برتری قابل تأیید نسبت به نرخ پایه نداریم. ترتیب فعلی بر اساس نشانه‌های پیگیری است.'}
        </p>
        <form action={change}>
          <Op op="contact" />
          <label>
            هزینه هر پیگیری به تومان
            <input name="cost" required inputMode="numeric" defaultValue={s.contact_cost} />
          </label>
          <button>ثبت هزینه پیگیری</button>
        </form>
        {!leads.length && <p>درخواست باز از مشتری جدید نداریم.</p>}
        {leads.map((x, i) => (
          <details key={x.id} open={i === 0 && x.active && acquisitionFirst(data.adaptive)}>
            <summary>
              {x.code} · {x.product} · {x.deal ? price(x.deal) + ' · ' : ''}
              {stages[x.stage as keyof typeof stages]} ·{' '}
              {x.stage === 'lost'
                ? 'انصراف'
                : !x.pending
                  ? 'پیگیری شد'
                  : x.next_day <= day
                    ? 'موعد پیگیری'
                    : x.next_day}
            </summary>
            <p>
              امتیاز اولویت {fa(x.score)} · {fa(x.interest)} درخواست ·{' '}
              {x.consent ? 'رضایت پیامک ثبت شده' : 'بدون اجازه بازاریابی پیامکی'}
            </p>
            {x.active && (
              <p>
                ساعت درخواست به وقت فروشگاه {fa(x.contact_hour)} ·{' '}
                {x.risk ? 'خطر از دست رفتن به دلیل تأخیر، قیمت یا موجودی' : 'پیگیری در موعد عادی'}
                {x.outcome === 'too_expensive' ? ' · حساس به قیمت' : ''}
              </p>
            )}
            {x.occasion && (
              <p>
                برای {occasions[x.occasion]}، زمان تحویل و بودجه را پیش از پیشنهاد هماهنگ کن. اطلاعات شخصی را
                به همکار نده.
              </p>
            )}
            {x.deal && x.budget && x.deal > x.budget ? (
              <p>
                پیشنهاد {price(x.deal - x.budget)} بالاتر از بودجه است.{' '}
                {x.alternative ?? 'گزینه ساده‌تر را بررسی کن.'}
              </p>
            ) : null}
            {x.prediction && x.deal && !acquisitionFirst(data.adaptive) ? (
              <p>
                برآورد مشروط هفت‌روزه با فرض فروش به مبلغ پیشنهاد ·{' '}
                {price(Math.round(x.prediction.p * x.deal))} · در فروش قطعی منظور نمی‌شود.
              </p>
            ) : null}
            {x.prediction && !acquisitionFirst(data.adaptive) && (
              <p>
                از {fa(x.prediction.size)} مورد مشابه · احتمال خرید تا هفت روز از درخواست{' '}
                {fa(Math.round(x.prediction.p * 100))}٪ · میانگین خرید {price(x.prediction.value)} · خرید
                دوباره میان خریداران در ۳۰ روز {fa(Math.round(100 * x.prediction.repeat))}٪ · سود مورد انتظار
                پس از هزینه تماس {x.prediction.expected == null ? 'نامشخص' : price(x.prediction.expected)}
              </p>
            )}
            {x.active && <p>{response(x.stage, x.outcome, x.stock !== false)}</p>}
            {x.active && reply(x, day) && <p>پیش‌نویس پاسخ به همین درخواست · {reply(x, day)}</p>}
            <Link href={'/customers/' + x.customer_id}>پرونده مشتری</Link>
            <form action={change}>
              <Op op="stage" id={x.id} />
              <details>
                <summary>ارزش معامله، زمان تصمیم و مناسبت</summary>
                <label>
                  بودجه اعلامی مشتری، تومان
                  <input inputMode="numeric" name="budget" defaultValue={x.budget ?? ''} />
                </label>
                <label>
                  ارزش پیشنهادی معامله، تومان
                  <input inputMode="numeric" name="deal" defaultValue={x.deal ?? ''} />
                </label>
                <label>
                  زمان احتمالی تصمیم، تا ۳۸۵ روز از درخواست
                  <input type="date" name="decision" defaultValue={x.decision ?? ''} />
                </label>
                <label>
                  پیشنهاد ارائه‌شده، بدون اطلاعات شخصی
                  <input name="proposal" maxLength={120} defaultValue={x.proposal ?? ''} />
                </label>
                <label>
                  مناسبت اختیاری
                  <select name="occasion" defaultValue={x.occasion ?? ''}>
                    <option value="">بدون مناسبت</option>
                    {Object.entries(occasions).map(([v, l]) => (
                      <option key={v} value={v}>
                        {l}
                      </option>
                    ))}
                  </select>
                </label>
                <label>
                  <input type="checkbox" name="voluntary" value="yes" defaultChecked={!!x.occasion} /> مشتری
                  مناسبت را داوطلبانه برای همین درخواست گفته است.
                </label>
              </details>
              <label>
                مرحله
                <select name="stage" defaultValue={x.stage}>
                  {Object.entries(stages).map(([v, t]) => (
                    <option key={v} value={v}>
                      {t}
                    </option>
                  ))}
                </select>
              </label>
              <label>
                مانع خرید
                <select name="barrier" defaultValue={x.barrier ?? ''}>
                  <option value="">براساس نتیجه تماس</option>
                  {Object.entries(barriers).map(([v, label]) => (
                    <option key={v} value={v}>
                      {label}
                    </option>
                  ))}
                </select>
              </label>
              <label>
                پیگیری بعدی
                <input type="date" defaultValue={x.next_day} name="due" />
              </label>
              <label>
                نتیجه تماس
                <select name="outcome" defaultValue={x.outcome}>
                  <option value="thinking">نیاز به زمان</option>
                  <option value="too_expensive">قیمت</option>
                  <option value="out_of_stock">موجودی</option>
                  <option value="other">سایر</option>
                </select>
              </label>
              <label>
                <input type="checkbox" name="done" />
                تماس انجام شد و نتیجه بالا ثبت شود.
              </label>
              <button>ثبت مرحله</button>
            </form>
          </details>
        ))}
      </section>
      <section id="partners">
        {acquisitionFirst(data.adaptive) && (
          <p>
            یک همکار مکمل برای معرفی با رضایت دو طرف انتخاب کن. به‌جای فرستادن شماره مشتری، پیوند معرفی را در
            اختیار خود مشتری بگذار.
          </p>
        )}
        <h2>۴ · همکاری با فروشگاه‌ها</h2>
        <form action={change}>
          <Op op="directory" />
          <label>
            مخاطب مشترک، با واژه‌های کوتاه
            <input
              name="audience"
              maxLength={90}
              defaultValue={mine?.audience ?? p?.spec.audience.slice(0, 90)}
            />
          </label>
          <label>
            ظرفیت ماهانه معرفی یا پذیرش مشتری
            <input type="number" min={0} max={100000} name="capacity" defaultValue={mine?.capacity ?? ''} />
          </label>
          <details>
            <summary>موقعیت تقریبی محل کسب، اختیاری</summary>
            <p>
              با فعال کردن نمایش، مشخصات، مخاطب، ظرفیت و هر دو مختصات با دقت دو رقم اعشار برای مالکان دیگر
              قابل مشاهده است. برای حذف موقعیت، هر دو را خالی بگذار.
            </p>
            <label>
              عرض جغرافیایی
              <input name="lat" type="number" step="any" min={-90} max={90} defaultValue={mine?.lat ?? ''} />
            </label>
            <label>
              طول جغرافیایی
              <input
                name="lng"
                type="number"
                step="any"
                min={-180}
                max={180}
                defaultValue={mine?.lng ?? ''}
              />
            </label>
          </details>
          <label>
            شهر
            <input
              name="city"
              minLength={2}
              maxLength={60}
              required
              defaultValue={mine?.city ?? p?.spec.launch?.city}
            />
          </label>
          <label>
            صنف خودت
            <input
              name="trade"
              minLength={2}
              maxLength={50}
              required
              defaultValue={mine?.trade}
              placeholder="طلافروشی"
            />
          </label>
          <label>
            صنف مکمل
            <input
              name="wanted"
              minLength={2}
              maxLength={60}
              required
              defaultValue={mine?.wanted ?? p?.spec.launch?.complement}
              placeholder="مزون عروس"
            />
          </label>
          <label>
            <input name="visible" type="checkbox" defaultChecked={mine?.visible} />
            نام فروشگاه، شهر و دو صنف بالا به مالکان دیگر نمایش داده شود. اطلاعات مشتری مشترک نمی‌شود.
          </label>
          <button>ذخیره وضعیت حضور</button>
        </form>
        <p>
          پنهان کردن مشخصات، همکاری قبلی را لغو نمی‌کند. برای توقف پیوند، فروشگاه صادرکننده باید همکاری را
          ببندد.
        </p>
        {deals.map((x) => (
          <article key={x.id}>
            <strong>
              {x.label ?? 'فروشگاه پنهان'} · {x.incoming ? 'درخواست دریافتی' : 'پیشنهاد من'}
            </strong>
            <p>
              سهم معرف {fa(x.pct)}٪ سود برای ۹۰ روز · هدیه خرید اول {price(x.amount)} با اعتبار ۱۴ روز
            </p>
            {x.gift_limit == null && <p>همکاری قدیمی، بدون سقف تعداد هدیه.</p>}
            {x.placement && <p>روش معرفی پیشنهادی · {x.placement}</p>}
            {x.gift_limit != null && (
              <p>
                هدیه صادرشده {fa(x.issued)} از {fa(x.gift_limit)} · حداکثر اعتبار هدیه‌ها{' '}
                {price(Number(x.amount) * x.gift_limit)}، جدا از سهم معرف. بعد از تکمیل ظرفیت، هدیه جدید صادر
                نمی‌شود.
              </p>
            )}
            {x.incoming && x.state === 'pending' && x.gift_limit != null && (
              <p>
                با فرض میانگین سود قبلی فروشگاه، پس از سهم معرف و کل هدیه هر خرید حدود{' '}
                {x.basis == null ? 'نامشخص' : price(Math.floor((x.basis * (100 - x.pct)) / 100 - x.amount))}{' '}
                باقی می‌ماند. این تخمین تضمین فروش نیست.
              </p>
            )}
            {x.incoming && x.link && x.people != null && (
              <details>
                <summary>
                  نتیجه همکاری · {fa(x.buyers)} خریدار از {fa(x.people)} معرفی
                </summary>
                سود ثبت‌شده پس از سهم معرف {price(x.net_profit - x.commission)} · پرداخت ثبت‌شده{' '}
                {price(x.paid)} · مانده سهم {price(Math.max(0, x.commission - x.paid))}
                <p>
                  {x.commission > x.paid
                    ? 'ابتدا مانده سهم را بررسی کن.'
                    : x.buyers > 0 && x.net_profit <= x.commission
                      ? 'همکاری را پیش از پذیرش مشتری بیشتر بازبینی کن.'
                      : x.people === 0
                        ? 'از معرف بخواه پیوند اختصاصی را در محل توافق‌شده قرار دهد.'
                        : 'پیش از تکرار، هزینه هدیه‌های مصرف‌شده و هزینه اجرا را با سود مقایسه کن.'}
                </p>
                <Link href="/gifts#partners-h">مشاهده حساب و ثبت پرداخت</Link>
              </details>
            )}
            {!x.incoming && x.link && (
              <form action={change}>
                <Op op="settlement" id={x.id} />
                <label>
                  وضعیت دریافت سهم من
                  <select name="settlement" defaultValue={x.settlement ?? 'pending'}>
                    <option value="pending">در انتظار بررسی</option>
                    <option value="paid">دریافت شد</option>
                    <option value="late">سررسید گذشته و دریافت نشده</option>
                  </select>
                </label>
                <button>ثبت تجربه تسویه</button>
              </form>
            )}
            {x.state === 'closed' ? (
              'همکاری پایان یافته'
            ) : x.state === 'active' ? (
              x.live === false || (x.gift_limit != null && x.issued >= x.gift_limit) ? (
                'پیوند متوقف شده'
              ) : (
                <Share
                  path={'/g/' + x.code}
                  message={
                    'اگه اولین باره از ' +
                    (x.incoming ? s.name : (x.label ?? 'این فروشگاه')) +
                    ' خرید می‌کنی، می‌تونی شرایط هدیه ' +
                    fa(x.amount) +
                    ' تومانی رو اینجا ببینی. قبل از خرید، فعال بودن هدیه رو بررسی کن.'
                  }
                />
              )
            ) : x.incoming ? (
              <form action={change}>
                <Op op="accept" id={x.id} />
                <button>پذیرش هزینه و ساخت پیوند برای معرف</button>
              </form>
            ) : (
              'در انتظار پذیرش'
            )}
            {x.state !== 'closed' && (x.incoming || x.state === 'pending') && (
              <form action={change}>
                <Op op="close" id={x.id} />
                <button>{x.state === 'active' ? 'پایان همکاری و توقف پیوند' : 'رد یا پس گرفتن'}</button>
              </form>
            )}
          </article>
        ))}
        <Link href="/gifts#partners-h">گزارش فروش و ثبت پرداخت سهم معرف</Link>
        <p>
          رتبه بر اساس شهر، صنف مکمل، واژه‌های مشترک مخاطب، ظرفیت اعلامی، فاصله تقریبی و تجربه همین فروشگاه
          است. سابقه فروش از ده معرفی به بعد در رتبه اثر دارد. وضعیت تسویه را خودتان گزارش می‌کنید.
        </p>
        {mine?.visible && !others.length && <p>هنوز فروشگاه دیگری خودش را معرفی نکرده است.</p>}
        {others
          .filter((o) => !deals.some((d) => d.state !== 'closed' && d.partner === o.seller_id))
          .map((x) => (
            <details key={x.seller_id}>
              <summary>
                {x.label} · {x.trade} · {x.city} · امتیاز {fa(x.score)}
              </summary>
              <p>
                مخاطب {x.audience || 'نامشخص'} · ظرفیت مشترک ماهانه{' '}
                {x.capacityJoint == null ? 'نامشخص' : fa(x.capacityJoint)} · فاصله{' '}
                {x.distance == null ? 'نامشخص' : fa(x.distance) + ' کیلومتر'}
              </p>
              <p>
                {x.people
                  ? fa(x.buyers) +
                    ' خرید از ' +
                    fa(x.people) +
                    ' معرفی قبلی به شما · سود ثبت‌شده پس از سهم معرف ' +
                    price(x.profit)
                  : 'سابقه فروش مشترک در این فروشگاه نداریم.'}
              </p>
              <p>
                {x.unsettled
                  ? 'هشدار، ' + fa(x.unsettled) + ' تسویه عقب‌افتاده را پیش از پیشنهاد بررسی کن.'
                  : x.settled
                    ? fa(x.settled) + ' دریافت سهم ثبت‌شده'
                    : 'هنوز سابقه تسویه نداریم.'}
              </p>
              <p>
                دنبال همکاری با {x.wanted} است. شما مشتری معرفی می‌کنی. فروشگاه مقابل بعد از پذیرش، هدیه و سهم
                شما را می‌پردازد.
              </p>
              {x.overlap.length > 0 && <p>نیاز مشترک · {x.overlap.join('، ')}</p>}
              {x.capacityJoint === 0 || x.capacity === 0 || mine?.capacity === 0 || x.unsettled > 0 ? (
                <p>پیشنهاد تازه را تا بررسی ظرفیت یا تسویه متوقف کن.</p>
              ) : (
                <form action={change}>
                  <label>
                    برنامه مشترک قابل ویرایش، برای طرف مقابل نمایش داده می‌شود
                    <textarea
                      name="placement"
                      minLength={3}
                      maxLength={140}
                      required
                      defaultValue={(
                        'معرفی ' +
                        x.trade +
                        ' به مشتریان ' +
                        (mine?.trade ?? 'ما') +
                        ' در ' +
                        x.city +
                        ' با نمایش رمزینه در محل؛ پس از یک هفته، تعداد معرفی و خرید را بررسی کنیم.'
                      ).slice(0, 140)}
                    />
                  </label>
                  <label>
                    سقف تعداد هدیه آزمایشی
                    <input
                      type="number"
                      name="limit"
                      min={1}
                      max={Math.min(100, x.capacity ?? 100, mine?.capacity ?? 100)}
                      required
                      defaultValue={Math.min(5, x.capacity ?? 5, mine?.capacity ?? 5)}
                    />
                  </label>
                  <Op op="propose" id={x.seller_id} />
                  <label>
                    درصد پیشنهادی از سود
                    <input name="pct" type="number" required min={1} max={50} />
                  </label>
                  <label>
                    هدیه مشتری به تومان
                    <input inputMode="numeric" name="amount" required />
                  </label>
                  <button>پیشنهاد همکاری</button>
                </form>
              )}
            </details>
          ))}
        <Link href="/gifts">سنجش عملکرد و ثبت تسویه با معرف</Link>
      </section>
      <section id="sms">
        <h2>۵ · متن پیامک و اختیار مربی</h2>
        <Link href="/settings/coach-copy">بازنویسی و ویرایش پیامک جذب</Link>
        <form action={change}>
          <label>
            مربی انسانی از اعضای فعال تیم
            <select name="id" defaultValue={s.coach ?? ''}>
              <option value="">بدون دسترسی</option>
              {team.map((x) => (
                <option key={x.user_id} value={x.user_id}>
                  {x.display_name || x.email || x.user_id}
                </option>
              ))}
            </select>
          </label>
          <input type="hidden" name="op" value="coach" />
          <small>
            این مجوز فقط ویرایش سه متن جذب را اضافه می‌کند. پشتیبان به اجازه ورود داده و دسترسی تنظیمات و
            بازاریابی نیاز دارد.
          </small>
          <button>ذخیره دسترسی</button>
        </form>
      </section>
    </main>
  );
}
