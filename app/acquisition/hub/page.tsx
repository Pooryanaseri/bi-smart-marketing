import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { listTeam } from '@/modules/team';
import { currentPlan, progress } from '@/modules/acquisition/plan';
import { targets } from '@/lib/acquisition-plan';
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
  margin: 'این هدیه از کنترل سود عبور نکرد.',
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
    const left = goal && stats ? Math.max(0, goal.buyers - stats.buyers) : null;
    return {
      ...(await details(db, day, left)),
      team: (await listTeam(db)).filter((t) => t.status === 'active' && t.role === 'staff' && !t.pos_only),
      p,
      goal,
      stats,
      left,
    };
  });
  if (!data) return <main className="shell">به‌روزرسانی پایگاه داده برای مرکز جذب لازم است.</main>;
  const {
    store: s,
    pages,
    hint,
    team,
    mine,
    others,
    deals,
    leads,
    goal,
    stats,
    p,
    left,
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
        <p>{hint.action}</p>
        <div className={css.metrics}>
          <span>
            <b>{fa(hint.due)}</b>پیگیری امروز
          </span>
          <span>
            <b>{fa(hint.pages)}</b>صفحه فعال
          </span>
          <span>
            <b>{fa(hint.links)}</b>همکاری فعال
          </span>
        </div>
        {goal && stats && p ? (
          <>
            <p>
              خرید اول {fa(stats.buyers)} از {fa(goal.buyers)} · مانده {fa(left ?? 0)} نفر · درآمد خرید اول{' '}
              {price(stats.sales)} از {price(p.spec.revenue)}
            </p>
            <p>
              {stats.gain === null || p.spent === null
                ? 'برای محاسبه سود پس از جذب، بهای کالا و هزینه واقعی جذب لازم است.'
                : 'سود خرید اول پس از هزینه ثبت‌شده ' +
                  price(stats.gain - p.spent) +
                  ' از ' +
                  price(p.spec.profit)}
            </p>
          </>
        ) : (
          <p>با تعیین هدف، فاصله تا درآمد و سود مورد نظر اینجا نمایش داده می‌شود.</p>
        )}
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
      <section id="invite">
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
          سقف روزانه فعلی {fa(hint.quota)} نفر · {hint.quota ? 'فعال با بررسی روزانه' : 'خاموش'}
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
                  placeholder="با چه بودجه‌ای دنبال هدیه‌ای؟"
                  required
                  minLength={3}
                  maxLength={90}
                />
              </label>
              <label>
                پیشنهاد به مشتری
                <textarea
                  name="detail"
                  placeholder="مبلغی که در نظر داری رو بنویس تا انتخاب‌های مناسب رو ببینی."
                  required
                  minLength={3}
                  maxLength={300}
                />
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
                <select name="channel">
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
          هر نفر فقط به اولین درخواست ویترینش نسبت داده می‌شود. خرید، اولین فاکتور معتبر پس از آن درخواست است.
          جمع این اعداد را به آمار کل اضافه نکن.
        </p>
        {pages.map((x) => (
          <article key={x.id}>
            <strong>
              {x.title} · {CHANNEL_FA[x.channel as Channel]}
            </strong>
            <p>
              {fa(x.requests)} درخواست یکتا · {fa(x.buyers)} خرید اول · {price(x.sale)}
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
        {!leads.length && <p>درخواست باز از مشتری جدید نداریم.</p>}
        {leads.map((x) => (
          <details key={x.id}>
            <summary>
              {x.code} · {x.product} · {stages[x.stage as keyof typeof stages]} ·{' '}
              {x.stage === 'lost' ? 'انصراف' : x.next_day <= day ? 'موعد پیگیری' : x.next_day}
            </summary>
            <p>
              امتیاز اولویت {fa(x.score)} · {fa(x.interest)} درخواست ·{' '}
              {x.consent ? 'رضایت پیامک ثبت شده' : 'بدون اجازه بازاریابی پیامکی'}
            </p>
            {x.stage !== 'lost' && <p>{response(x.stage, x.outcome, x.stock)}</p>}
            <Link href={'/customers/' + x.customer_id}>پرونده مشتری</Link>
            <form action={change}>
              <Op op="stage" id={x.id} />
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
        <h2>۴ · همکاری با فروشگاه‌ها</h2>
        <form action={change}>
          <Op op="directory" />
          <label>
            شهر
            <input name="city" minLength={2} maxLength={60} required defaultValue={mine?.city} />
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
              defaultValue={mine?.wanted}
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
            {x.state === 'active' ? (
              x.live === false ? (
                'پیوند متوقف شده'
              ) : (
                <Share path={'/g/' + x.code} />
              )
            ) : x.incoming ? (
              <form action={change}>
                <Op op="accept" id={x.id} />
                <button>پذیرش هزینه و ساخت پیوند برای معرف</button>
              </form>
            ) : (
              'در انتظار پذیرش'
            )}
            {(x.incoming || x.state === 'pending') && (
              <form action={change}>
                <Op op="close" id={x.id} />
                <button>{x.state === 'active' ? 'پایان همکاری و توقف پیوند' : 'رد یا پس گرفتن'}</button>
              </form>
            )}
          </article>
        ))}
        {mine?.visible && !others.length && <p>هنوز فروشگاه دیگری خودش را معرفی نکرده است.</p>}
        {others
          .filter((o) => !deals.some((d) => d.partner === o.seller_id))
          .map((x) => (
            <details key={x.seller_id}>
              <summary>
                {x.label} · {x.trade} · {x.city}
              </summary>
              <p>
                دنبال همکاری با {x.wanted} است. شما مشتری معرفی می‌کنی. فروشگاه مقابل بعد از پذیرش، هدیه و سهم
                شما را می‌پردازد.
              </p>
              <form action={change}>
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
