import { hosts, kit } from '@/modules/hub/hosts';
import { context, opportunities, insight, tailor } from '@/modules/hub/commerce';
import { capacityFor, storeGoal } from '@/modules/acquisition/daily';
import { economics, value90, exhausted } from '@/modules/hub/routes';
import { Directory } from './hosts';
import { mainTrial } from '@/modules/acquisition/daily';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { signals } from '@/modules/hub/signals';
import { items, outlets, retry, recommend, results, verdict, type Trial } from '@/modules/hub/routes';
import { partners } from '@/modules/hub/partners';
import { strategies, type Issue } from '@/modules/studio/brief';
import { save } from './actions';
import Share from '../hub/share';
import { Start } from './start';
import css from '../hub/hub.module.css';
const n = (x: number) => Number(x).toLocaleString('fa-IR');
export default async function Outreach({
  searchParams,
}: {
  searchParams: Promise<{ host?: string; product?: string; issue?: string; result?: string; open?: string }>;
}) {
  const c = await getSessionClaims('/acquisition/outreach');
  if (c?.seller_role !== 'owner') redirect('/');
  const search = await searchParams;
  const { data, store, list, signal, network, places, ctx, needs } = await withTenant(c, async (db) => ({
    store: (
      await db.query(
        'select s.name,f.enabled,f.code from public.sellers s left join public.storefront_settings f on f.seller_id=s.id where s.id=app.current_seller_id()',
      )
    ).rows[0],
    ctx: await context(db),
    needs: await opportunities(db),
    places: await hosts(db),
    data: await results(db),
    list: await items(db),
    signal: await signals(db),
    network: await partners(db, c.seller_id),
  }));
  const prospect = network.others.find(
    (x) =>
      x.score > 0 &&
      !x.unsettled &&
      x.capacityJoint !== 0 &&
      x.capacity !== 0 &&
      network.mine?.capacity !== 0,
  );
  const host = places.find((x) => x.id === search.host && x.stage === 'agreed');
  const pack = tailor(kit(list, needs, signal.issue, data), ctx, list, needs, data);
  const cap = await withTenant(c, async (db) =>
    capacityFor(db, businessToday(), await storeGoal(db, businessToday()), data),
  );
  const next = recommend(data, !!prospect, ctx.peer?.route ?? ctx.route);
  const primary = mainTrial(data),
    readOnly = analyticsAsOf() !== businessToday();
  const product =
    list.find((x) => x.id === search.product) ??
    pack?.p ??
    list.find((x) => x.category === signal.category) ??
    list[0];
  const issue =
    search.issue && Object.hasOwn(strategies, search.issue)
      ? (search.issue as Issue)
      : (pack?.kind ?? signal.issue);
  return (
    <main className={'shell ' + css.hub}>
      <header>
        <Link href="/acquisition/hub">مرکز جذب</Link>
        <h1>مخاطب تازه از کجا پیدا کنم؟</h1>
        <p>
          {!store.enabled
            ? 'برای نمایش کالا و دریافت درخواست، اول ویترین را فعال کن.'
            : primary
              ? exhausted(primary, data)
                ? cap.hold
                : verdict(primary)
              : !product
                ? 'ابتدا موجودی، قیمت فروش و بهای کالا را بررسی کن.'
                : signal.reason}
        </p>
        {primary && <a href={'#t' + primary.id}>بررسی آخرین مسیر فعال · {primary.outlet}</a>}
      </header>
      {search.result && (
        <p role="status" className="notice">
          {search.result === 'margin'
            ? 'هدیه و سهم از حاشیه کالا یا سود معمول بیشتر است یا سابقه کافی نیست. مبلغ را کم کن یا بدون هدیه شروع کن.'
            : search.result === 'terms'
              ? 'مبلغ هدیه، سقف و تأیید توافق را بررسی کن.'
              : search.result === 'created'
                ? 'صفحه ساخته شد. هنوز منتشر نکرده‌ای.'
                : search.result === 'saved'
                  ? 'گزارش به‌روز شد.'
                  : readOnly
                    ? 'در تاریخ آزمایشی فقط مشاهده فعال است.'
                    : 'ثبت نشد. تکراری نبودن محل، موجودی، هزینه و فعال بودن ویترین را بررسی کن.'}
        </p>
      )}
      {insight(needs) && <p>{insight(needs)}</p>}
      <details id="learn">
        <summary>تجربه هم‌صنف‌ها · {ctx.participating ? 'فعال' : 'غیرفعال'}</summary>
        <p>
          با رضایت مالک، برای ۹۰ روز فقط صنف و روش دارای مانده مثبت با حداقل پنج پرونده تازه در ۱۸۰ روز اخیر
          ثبت می‌شود. در نبود نتیجه، فقط عضویت ثبت می‌شود. برای به‌روزرسانی دوباره تأیید کن. سایر فروشگاه‌ها
          به مبلغ، هویت یا فهرست مشتریان دسترسی ندارند.
        </p>
        {ctx.participating && (
          <p>
            {ctx.shared ? 'روش ثبت شده است.' : 'هنوز روش واجد شرایط ندارید.'}{' '}
            {ctx.peer
              ? 'حداقل پنج فروشگاه دیگر این روش را ثبت کرده‌اند · ' +
                outlets[ctx.peer.route][0] +
                (ctx.peer.approach === 'gift' ? ' با هدیه' : ' بدون هدیه') +
                ' · فقط برای آزمون محدود'
              : 'هنوز پنج گزارش همسو از هم‌صنف‌ها نداریم.'}
          </p>
        )}
        {!readOnly && (
          <>
            {ctx.trade !== 'other' ? (
              <form action={save}>
                <label>
                  <input type="checkbox" name="consent" value="yes" required /> با مشارکت موافقم
                </label>
                <button name="op" value="contribute">
                  ثبت یا به‌روزرسانی مشارکت
                </button>
              </form>
            ) : (
              <p>ابتدا صنف را در مشخصات کسب‌وکار تعیین کن.</p>
            )}
            <form action={save}>
              <button name="op" value="withdraw">
                لغو و حذف مشارکت
              </button>
            </form>
          </>
        )}
      </details>
      <Directory list={places} history={data} day={businessToday()} readOnly={readOnly} />
      <section id="start">
        <h2>معرفی در یک محل یا صفحه</h2>
        <p>
          برای کارت یا انتشار یک‌طرفه اینجا شروع کن. برای همکاری دوطرفه با فروشگاه عضو کیمیا،{' '}
          <Link href="/acquisition/hub#partners">پیشنهاد مشترک</Link> بفرست. برای هر محل فقط یک مسیر فعال نگه
          دار.
        </p>
        {!store.enabled ? (
          <Link href="/inquiries#shop-h">فعال کردن ویترین</Link>
        ) : !product ? (
          <Link href="/inquiries#shop-h">بررسی ویترین و کالاهای قابل عرضه</Link>
        ) : (
          !readOnly && (
            <details open={!primary || !!search.product || !!host}>
              <summary>
                {!pack
                  ? 'بازبینی دستی کالا پس از توقف پیشنهاد خودکار'
                  : next.weight < 0
                    ? 'مسیرهای قبلی نیاز به بازبینی دارند'
                    : 'پیشنهاد · ' + outlets[host?.route ?? next.route][0]}
              </summary>
              <p>
                {!pack
                  ? 'مسیرهای قبلی ناموفق بوده‌اند. تا تغییر شرایط، پیشنهاد تکراری نساز.'
                  : next.weight === 2
                    ? 'در آزمون‌های دارای مهلت کامل، ' +
                      n(next.fresh) +
                      ' خریدار با پرونده تازه و مانده مثبت ثبت شده. تکرار را محدود نگه دار.'
                    : next.weight < 0
                      ? 'بدون هزینه تازه پیشنهاد را تغییر بده.'
                      : 'این انتخاب برای شناخت بازار است. تا ثبت نتیجه، بودجه تبلیغ تازه اضافه نکن.'}
              </p>
              {signal.city && (
                <p>
                  {n(signal.interested)} متقاضی از {signal.city} درباره {signal.category} پرسیدند و در {n(signal.windowDays)} روز
                  اول خرید نکردند. این نشانه علاقه است، علت نخریدن را بررسی کن.
                </p>
              )}
              <Start
                products={list}
                product={product.id}
                initial={issue}
                channel={host?.route ?? next.route}
                host={host}
                average={!pack || cap.covered || cap.hold || cap.waiting || next.weight < 0 ? 0 : ctx.average}
                focus={ctx.focus}
                days={tailor(kit([product], needs, issue, data), ctx, list, needs, data)?.days ?? ctx.days}
                city={signal.city ?? network.mine?.city ?? ''}
                peer={prospect?.label ?? ''}
              />
            </details>
          )
        )}
        <Link href="/acquisition/hub#partners">پیشنهاد همکاری با سهم فروش و سقف هدیه</Link>
      </section>
      {data.length > 0 && (
        <section>
          <h2>نتیجه هر محل</h2>
          <small>
            بازدید بر اساس زبانه مرورگر است. فقط آخرین تماس معتبر پیش از اولین فاکتور اعتبار می‌گیرد. پرونده
            تازه یعنی مشتری پس از ساخت این صفحه ثبت شده است. این تعداد اثر قطعی تبلیغ را ثابت نمی‌کند.
          </small>
          {data.map((t) => (
            <Report
              key={t.id}
              t={t}
              blocked={exhausted(t, data)}
              previous={data.find((r) => r.id === t.prior_route)}
              code={store.enabled ? store.code : null}
              store={store.name}
              open={search.open ? search.open === t.id : t.id === primary?.id}
              readOnly={readOnly}
            />
          ))}
        </section>
      )}
    </main>
  );
}
function Report({
  blocked,
  previous,
  t,
  code,
  store,
  open,
  readOnly,
}: {
  t: Trial;
  blocked: boolean;
  previous?: Trial;
  code: string | null;
  store: string;
  open: boolean;
  readOnly: boolean;
}) {
  const fix = retry(t),
    ledger = economics(t);
  const message =
    store +
    (t.occasion ? ' · برای ' + t.occasion : '') +
    (t.incentive ? ' · امکان بررسی اعتبار خرید اول تا تکمیل ظرفیت' : '') +
    ' · راهنمای انتخاب و قیمت‌ها رو اینجا ببین. اگه خواستی، می‌تونی درخواست راهنمایی ثبت کنی.';
  return (
    <details id={'t' + t.id} open={open}>
      <summary>
        {t.outlet} · {outlets[t.route][0]} ·{' '}
        {t.active ? (t.posted_at ? 'منتشر شده' : 'آماده معرفی') : 'متوقف'} · {n(t.buyers)} خرید اول
      </summary>
      <p>
        <b>
          {blocked
            ? 'دو تلاش اخیر این کالا در این کانال ناموفق بود. مسیر را متوقف کن و کانال را تغییر بده.'
            : verdict(t)}
        </b>
        {t.buyers > 0 && (
          <small>
            {' '}
            · خرید مجدد در ۹۰ روز · {n(t.repeats ?? 0)} از {n(t.mature90 ?? 0)} خریدار با دوره کامل ·{' '}
            {value90(t) == null
              ? 'مانده دوره هنوز قابل محاسبه نیست'
              : 'مانده برآوردی با خرید مجدد و پس از ذخیره تعهدات ' + n(Number(value90(t))) + ' تومان'}
          </small>
        )}
      </p>
      {previous && (
        <p>
          نسخه قبلی در همین محل · {n(previous.views)} بازدید، {n(previous.requests)} متقاضی و{' '}
          {n(previous.buyers)} خرید اول. اختلاف دو دوره به‌تنهایی اثر تغییر متن را ثابت نمی‌کند.
        </p>
      )}
      {t.incentive && (
        <p>
          اعتبار هر نفر {n(Number(t.reward))} تومان · دریافت {n(Number(t.issued))} از{' '}
          {n(Number(t.max_rewards))} · سهم همکار {n(Number(t.pct ?? 0))}٪ ·{' '}
          <Link href="/gifts#partners-h">صورت‌حساب و تسویه</Link>
          <br />
          ارزش اعتبارهای صادرشده {n(Number(t.issued) * Number(t.reward))} تومان · سهم محاسبه‌شده همکار در دوره
          قرارداد {n(Number(t.commission ?? 0))} تومان. این ارقام ممکن است مربوط به خریدهای بعدی هم باشند.
        </p>
      )}
      {t.active && t.stock && code && (
        <>
          <p>{outlets[t.route][2]}</p>
          <Share
            path={'/join/' + code + '?p=' + t.id}
            message={message}
            card={{
              store,
              title: t.occasion ? 'راهنمای انتخاب برای ' + t.occasion : 'راهنمای انتخاب و قیمت امروز',
            }}
          />
          {fix && (
            <p>
              فقط متن را تغییر بده و محل را ثابت نگه دار.{' '}
              <Link href={'/content/studio?page=' + t.id + '&revision=' + fix}>
                ساخت نسخه اصلاحی · {strategies[fix][0]}
              </Link>
            </p>
          )}
          <Link href={'/content/studio?page=' + t.id}>ساخت طرح و متن برای همین مسیر</Link>
          <details>
            <summary>متن پیشنهادی مذاکره با میزبان</summary>
            <p>
              سلام، از {store} پیام می‌دم. یه راهنمای کوتاه برای انتخاب و مقایسه قیمت آماده کردیم. موافقید یک
              هفته پیوندش رو به مراجعان علاقه‌مندتون نشون بدید؟ اطلاعات تماس کسی رو نمی‌خوایم. بعدش تعداد
              درخواست و خرید رو با هم مرور کنیم.
            </p>
          </details>
          {!t.posted_at && !readOnly && (
            <form action={save}>
              <input name="id" type="hidden" value={t.id} />
              <button name="op" value="posted">
                پیوند را در این محل منتشر کردم
              </button>
            </form>
          )}
        </>
      )}
      <p>
        {t.exposure != null ? n(t.exposure) + ' مخاطب گزارش‌شده · ' : ''}
        {n(t.views)} بازدید · {n(t.forms)} شروع فرم · {n(t.requests)} متقاضی بدون خرید قبلی · {n(t.pending)}{' '}
        در مهلت خرید
      </p>
      <p>
        {n(t.buyers)} خرید اول به ارزش {n(t.sales)} تومان · {n(t.newcomers)} خریدار با پرونده تازه
      </p>
      <p>
        {t.gain == null || t.spend == null
          ? 'برای محاسبه مانده، هزینه و بهای کالا لازم است.'
          : 'سود فاکتورهای اول منهای تبلیغ، پیش از تطبیق هدیه و سهم همکار ' +
            n(t.gain - t.spend) +
            ' تومان' +
            (t.buyers ? ' · هزینه به ازای خریدار اول ' + n(Math.round(t.spend / t.buyers)) + ' تومان' : '')}
      </p>
      <details>
        <summary>مانده و تعهدهای این مسیر</summary>
        <p>
          اعتبار مصرف‌شده {n(t.used ?? 0)} · منقضی {n(t.expired ?? 0)} · باز {n(ledger.reserved)} تومان.
          اعتبار مصرف‌شده روی فاکتور، قبلاً از سود کسر شده است.
        </p>
        <p>
          سهم محاسبه‌شده {n(t.commission ?? 0)} · پرداخت‌شده {n(t.paid ?? 0)} · مانده تسویه{' '}
          {n((t.commission ?? 0) - (t.paid ?? 0))} تومان
        </p>
        <p>
          {n(t.returns ?? 0)} مرجوعی مرتبط · برآورد هزینه بازگشت و ارسال {n(t.returnCost ?? 0)} تومان
        </p>
        <p>
          {ledger.net == null
            ? 'اطلاعات برای محاسبه مانده کافی نیست.'
            : 'مانده محافظه‌کارانه خرید اول پس از هزینه‌ها و بزرگ‌تر از سهم محاسبه‌شده یا پرداختی، ' +
              n(ledger.net) +
              ' تومان. با فرض مصرف همه اعتبارهای باز ' +
              n(ledger.safe!) +
              ' تومان.'}
        </p>
        <small>
          این برآورد ممکن است سهم خریدهای بعدی را هم منظور کند. هزینه‌های محلی و سهم همکار را دوباره در هزینه
          تبلیغ وارد نکن.
        </small>
      </details>
      {fix && !blocked && !readOnly && (
        <form action={save}>
          <input name="id" type="hidden" value={t.id} />
          <small>
            صفحه قبلی و صدور هدیه جدید از آن متوقف می‌شود. اعتبارهای صادرشده و تسویه قبلی حفظ می‌شوند. پیوند
            جدید بدون هدیه است و باید جایگزین شود.
          </small>
          <button name="op" value="revise">
            توقف نسخه قبلی و ساخت نسخه اصلاحی
          </button>
        </form>
      )}
      {t.posted_at && !readOnly && (
        <form action={save}>
          <input name="id" type="hidden" value={t.id} />
          <label>
            فقط هزینه انتشار تا امروز، تومان
            <input inputMode="numeric" name="spend" required defaultValue={t.spend ?? ''} />
          </label>
          <label>
            هزینه تولید محتوا، تومان
            <input inputMode="numeric" name="creative" defaultValue={t.creative ?? 0} />
          </label>
          <label>
            هزینه تأمین مالی خارج از فاکتور، بدون ریسک منظورشده در برنامه
            <input inputMode="numeric" name="credit" defaultValue={t.credit ?? 0} />
          </label>
          <label>
            مخاطبان این محل، در صورت اطلاع
            <input inputMode="numeric" name="exposure" defaultValue={t.exposure ?? ''} />
          </label>
          <small>
            {' '}
            {t.linked_cost ? 'در گزارش کانال منظور می‌شود. ' : 'مسیر قدیمی با گزارش جداگانه. '}
            {t.cost_plan
              ? 'به برنامه زمان انتشار متصل است. دوباره در هزینه‌های دیگر برنامه وارد نکن.'
              : 'به برنامه‌ای متصل نیست. در صورت نیاز در گزارش برنامه لحاظ کن.'}
          </small>
          <button name="op" value="cost">
            ثبت و بررسی نتیجه
          </button>
        </form>
      )}
      {t.requests > 0 && <Link href="/acquisition/hub#leads">پیگیری درخواست‌ها</Link>}
      {t.active && !readOnly && (
        <form action={save}>
          <input name="id" type="hidden" value={t.id} />
          <button name="op" value="pause">
            توقف صفحه این محل
          </button>
        </form>
      )}
    </details>
  );
}
