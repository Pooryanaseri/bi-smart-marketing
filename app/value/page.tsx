import {Plan} from "../support/plan";
import {LaunchCard} from '../launch';
import {TeamValue} from '../support/shop-road';
import {road} from '@/modules/support/road';
import Observed from './observed';
import { feeFor, valueReport } from '@/modules/acquisition/value';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faInt, faDate, faToman } from '@/lib/format';
import { getHoldoutEffect, describeMarketingEffect } from '@/modules/uplift';
import { results, economics } from '@/modules/hub/routes';
import Estimate from './estimate';
export default async function Value({ searchParams }: { searchParams: Promise<{ state?: string }> }) {
  const c = await getSessionClaims('/value');
  if (c?.seller_role !== 'owner') redirect('/');
  const day = analyticsAsOf();
  const {
    teamRoad,report,
    fee,
    effect: e,
    rows,
    missing,
    activity,
  } = await withTenant(c, async (db) => {
    const effect = (await getHoldoutEffect(db, day, 30)) as Awaited<ReturnType<typeof getHoldoutEffect>> & {
      from?: string;
      to?: string;
    };
    const missing =
      !effect.from ||
      !effect.to ||
      (
        await db.query(
          "select exists(select from public.v_valid_invoices where status='completed' and purchased_at>=$1 and purchased_at<$2 and (net_profit is null or not exists(select from public.invoice_items it where it.invoice_id=v_valid_invoices.id) or exists(select from public.invoice_items it where it.invoice_id=v_valid_invoices.id and coalesce(it.cost_price,0)<=0))) m",
          [effect.from, effect.to],
        )
      ).rows[0].m;
    const activity = (
      await db.query(
        "select count(*) n,count(*) filter(where result='helpful') useful,count(distinct day) days from public.growth_steps where seller_id=app.current_seller_id() and day between $1::date-29 and $1::date",
        [day],
      )
    ).rows[0];
    return {
      fee: effect.from && effect.to ? await feeFor(db, effect.from, effect.to) : null,
      teamRoad:await road(db,day),report: await valueReport(db, day),
      effect,
      rows: (await results(db)).filter((t) => t.posted_at),
      missing,
      activity,
    };
  });
  return (
    <main className="shell">
      <h1>ارزش اقتصادی برای فروشگاه</h1>
      <Link href="/">امروز</Link>
      {teamRoad?.f.session&&<section className="card card-body"><h2>از جلسه {faDate(teamRoad.f.session.day)} تا امروز</h2>
      {teamRoad.f.session.answers.branchScope ? <p>شعبه {teamRoad.f.session.answers.branchScope} · {faInt(teamRoad.f.session.orders)} فاکتور متصل از زمان جلسه. درخواست و پیگیری بدون شناسه شعبه قابل انتساب نیست.</p> : <><p>{teamRoad.f.session.answers.product} · {faInt(teamRoad.f.session.requests)} درخواست و {faInt(teamRoad.f.session.followed)} پیگیری</p>
      <p>{faInt(teamRoad.f.session.matched)} فاکتور متصل به درخواست به ارزش {faToman(teamRoad.f.session.linked)}</p></> }
      <Plan owner r={teamRoad}/>
      <small>این اعداد در محدوده جلسه‌اند. هر فاکتور فقط یک بار شمارش شده و فروش افزایشی قطعی نیست. هزینه و سود را در گزارش چهار هفته‌ای پایین ببین.</small>
      </section>}
      {teamRoad?.f.trial&&<LaunchCard g={teamRoad.f.trial} day={day} store={c.seller_id} edit={false}/>}
      {teamRoad?.last&&<TeamValue r={teamRoad}/>}
      <Observed report={report} day={day} state={(await searchParams).state} />
      <details className="card card-body">
        <summary>نتایج تبلیغ، معرفی و مقایسه با مشتریان دیگر</summary>
        <section className="card card-body">
          <h2>اثر بازاریابی بر مشتریان قبلی</h2>
          {e.from && e.to && (
            <p>
              از {faDate(e.from)} تا پیش از {faDate(e.to)}
            </p>
          )}
          {e.status === 'measured' && missing ? (
            <p>سود بعضی فاکتورها کامل نیست. ابتدا بهای تمام‌شده را بررسی کن.</p>
          ) : (
            <p>{describeMarketingEffect(e)}</p>
          )}
          {!missing &&
            e.status === 'measured' &&
            e.marketed &&
            e.total_incremental_net != null &&
            e.net_lo != null &&
            e.net_hi != null && (
              <Estimate
                knownFee={fee}
                mid={e.total_incremental_net}
                lo={e.net_lo * e.marketed}
                hi={e.net_hi * e.marketed}
              />
            )}
          <Link href="/uplift">تنظیم و بررسی گروه مقایسه</Link>
        </section>
        <section className="card card-body">
          <h2>خرید اول منتسب به معرفی‌ها</h2>
          <p>
            از زمان انتشار هر مسیر تا امروز با مهلت همان پیوند. مانده پس از هزینه‌های ثبت‌شده است. این خریدها
            ممکن بود بدون معرفی هم رخ دهند و به برآورد بالا اضافه نمی‌شوند.
          </p>
          {!rows.length && <p>هنوز معرفی منتشرشده‌ای ثبت نشده است.</p>}
          {rows.map((t) => (
            <p key={t.id}>
              {t.title} · {faInt(t.buyers)} خرید ·{' '}
              {economics(t).net == null ? 'هزینه یا انتساب ناقص' : 'مانده ' + faToman(economics(t).net)}
            </p>
          ))}
          <Link href="/acquisition/outreach">بررسی هزینه و منبع</Link>
        </section>
        <p>
          نظر مالک در ۳۰ روز · {faInt(activity.days)} روز مشارکت و {faInt(activity.useful)} گزارش مفید از{' '}
          {faInt(activity.n)} ثبت
        </p>
      </details>
    </main>
  );
}
