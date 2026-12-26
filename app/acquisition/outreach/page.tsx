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
  searchParams: Promise<{ product?: string; issue?: string; result?: string; open?: string }>;
}) {
  const c = await getSessionClaims('/acquisition/outreach');
  if (c?.seller_role !== 'owner') redirect('/');
  const search = await searchParams;
  const { data, store, list, signal, network } = await withTenant(c, async (db) => ({
    store: (
      await db.query(
        'select s.name,f.enabled,f.code from public.sellers s left join public.storefront_settings f on f.seller_id=s.id where s.id=app.current_seller_id()',
      )
    ).rows[0],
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
  const next = recommend(data, !!prospect);
  const primary = data.find((t) => t.active),
    readOnly = analyticsAsOf() !== businessToday();
  const product =
    list.find((x) => x.id === search.product) ?? list.find((x) => x.category === signal.category) ?? list[0];
  const issue =
    search.issue && Object.hasOwn(strategies, search.issue) ? (search.issue as Issue) : signal.issue;
  return (
    <main className={'shell ' + css.hub}>
      <header>
        <Link href="/acquisition/hub">مرکز جذب</Link>
        <h1>مخاطب تازه از کجا پیدا کنم؟</h1>
        <p>
          {!store.enabled
            ? 'برای نمایش کالا و دریافت درخواست، اول ویترین را فعال کن.'
            : primary
              ? verdict(primary)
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
      <section>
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
            <details open={!primary || !!search.product}>
              <summary>
                {next.weight < 0
                  ? 'مسیرهای قبلی نیاز به بازبینی دارند'
                  : 'پیشنهاد · ' + outlets[next.route][0]}
              </summary>
              <p>
                {next.weight === 2
                  ? 'در آزمون‌های دارای مهلت کامل، ' +
                    n(next.fresh) +
                    ' خریدار با پرونده تازه و مانده مثبت ثبت شده. تکرار را محدود نگه دار.'
                  : next.weight < 0
                    ? 'بدون هزینه تازه پیشنهاد را تغییر بده.'
                    : 'این انتخاب برای شناخت بازار است. تا ثبت نتیجه، بودجه تبلیغ تازه اضافه نکن.'}
              </p>
              {signal.city && (
                <p>
                  {n(signal.interested)} متقاضی از {signal.city} درباره {signal.category} پرسیدند و در هفت روز
                  اول خرید نکردند. این نشانه علاقه است، علت نخریدن را بررسی کن.
                </p>
              )}
              <Start
                products={list}
                product={product.id}
                initial={issue}
                channel={next.route}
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
  t,
  code,
  store,
  open,
  readOnly,
}: {
  t: Trial;
  code: string | null;
  store: string;
  open: boolean;
  readOnly: boolean;
}) {
  const fix = retry(t);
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
        <b>{verdict(t)}</b>
      </p>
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
      {t.posted_at && !readOnly && (
        <form action={save}>
          <input name="id" type="hidden" value={t.id} />
          <label>
            کل هزینه این محل تا امروز، تومان
            <input inputMode="numeric" name="spend" required defaultValue={t.spend ?? ''} />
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
