import {Focus} from '../focus';
import {focus} from '@/modules/acquisition/focus';
import { model, acquisitionFirst, approach, modes } from '@/modules/acquisition/adaptive';
import { FilterLink } from '../filter-link';
import Link from 'next/link';
import type { TenantClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday } from '@/lib/as-of';
import { faInt as n, faToman as money } from '@/lib/format';
import { daily, mainTrial } from '@/modules/acquisition/daily';
import { hosts, readyHost, kit } from '@/modules/hub/hosts';
import { context, opportunities, tailor, insight, offer } from '@/modules/hub/commerce';
import { exhausted, results, items, economics, assess } from '@/modules/hub/routes';
import { signals } from '@/modules/hub/signals';
import type { getActiveGoal } from '@/modules/goals';
import { save } from './outreach/actions';
import Share from './hub/share';
import css from './today.module.css';

export async function AcquisitionToday({
  claims,
  day,
  goal,
}: {
  claims: TenantClaims;
  day: string;
  goal: Awaited<ReturnType<typeof getActiveGoal>>;
}) {
  if (day !== businessToday() || claims.seller_role !== 'owner') return null;
  const info = await withTenant(claims, async (db) => {
    if (!(await db.query("select to_regclass('public.outreach_hosts') ok")).rows[0].ok) return null;
    const adaptive = await model(db, day);
    const rows = await results(db);
    const { b, report, p } = await daily(db, day, goal, rows);
    const places = await hosts(db),
      host = readyHost(places, rows);
    const due = places.find((x) => x.due && x.due <= day && ['candidate', 'asked'].includes(x.stage));
    const shop = (
      await db.query(
        'select s.name,f.code from public.sellers s left join public.storefront_settings f on s.id=f.seller_id and f.enabled where s.id=app.current_seller_id()',
      )
    ).rows[0];
    const primary = mainTrial(rows);
    const ready = !b.covered && !b.waiting && !b.hold && !report?.paused && !due && shop?.code && !primary;
    const needs = ready ? await opportunities(db) : [],
      list = ready ? await items(db) : [];
    const ctx = ready ? await context(db) : null;
    const pack = ctx
      ? tailor(kit(list, needs, (await signals(db)).issue, rows), ctx, list, needs, rows)
      : null;
    const suggestion = pack && ctx ? offer(pack.p, list, ctx.average, pack.kind) : null;
    return { priority:await focus(db,day,adaptive,b,report?.action??null),adaptive, rows, b, p, report, host, due, shop, primary, pack, suggestion, needs };
  }).catch((e) => {
    console.error('Acquisition overview unavailable', e.code);
    return undefined;
  });
  if (info === null) return null;
  if (!info)
    return (
      <p className="notice">
        گزارش جذب آماده نشد. <FilterLink href="/acquisition">بررسی گزارش فروشگاه</FilterLink>
      </p>
    );
  const { rows, b, p, report, host, due, shop, primary: t, pack, suggestion, needs } = info;
  const linked = rows.filter((x) => x.posted_at && (!p || x.cost_plan === p.id));
  const total = linked.reduce((a, x) => a + x.buyers, 0);
  const net =
    linked.length && linked.every((x) => economics(x).net != null)
      ? linked.reduce((a, x) => a + Number(economics(x).net), 0)
      : null;
  const visit = t ? '/acquisition/outreach?open=' + t.id + '#t' + t.id : '/acquisition/outreach';
  const decision = t ? assess(t) : null;
  const [action, href, cta] = b.waiting
    ? ['اول به ' + n(b.waiting) + ' مشتری که منتظرند جواب بده.', '/acquisition/hub#leads', 'دیدن صف پاسخ']
    : b.covered
      ? [
          acquisitionFirst(info.adaptive)
            ? 'فعلاً هزینه تازه نکن. هدف پوشش دارد. فرصت‌های واقعی را بررسی کن.'
            : 'فعلاً هزینه جذب تازه لازم به نظر نمی‌رسد. خریدهای مشتریان فعلی را بررسی کن.',
          acquisitionFirst(info.adaptive) ? '/acquisition/hub#leads' : '/customers',
          acquisitionFirst(info.adaptive) ? 'بررسی فرصت‌ها' : 'دیدن مشتریان',
        ]
      : report?.paused && !b.hold
        ? [report.action, '/acquisition/plan', 'مرور برنامه']
        : t && decision
          ? [exhausted(t, rows) ? b.hold : t.outlet + ' · ' + decision.message, visit, 'بررسی و اقدام']
          : due
            ? [
                'هماهنگی با ' + due.label + ' به موعد پیگیری رسیده است.',
                '/acquisition/outreach#hosts',
                'ثبت نتیجه تماس',
              ]
            : !shop?.code
              ? ['برای دریافت درخواست، ویترین را فعال کن.', '/inquiries#shop-h', 'بررسی ویترین']
              : pack
                ? [
                    (report?.action ?? 'بدون هزینه تازه شروع کن.') + ' ' + pack.p.name + ' · ' + pack.why,
                    host
                      ? '/acquisition/outreach?host=' +
                        host.id +
                        '&product=' +
                        pack.p.id +
                        '&issue=' +
                        pack.kind +
                        '#start'
                      : '/acquisition/outreach?product=' + pack.p.id + '&issue=' + pack.kind + '#start',
                    'بررسی و ویرایش پیشنهاد',
                  ]
                : [
                    report?.action ??
                      (!info.adaptive.orders
                        ? approach(info.adaptive)
                        : 'ابتدا موجودی و بهای کالا را بررسی کن.'),
                    '/acquisition/plan',
                    'بررسی برنامه',
                  ];
  return (
    <><Focus data={info.priority} next={['start','trial'].includes(info.priority.first?.key ?? '')?{href,cta}:undefined}/><details className="home-more"><summary>جزئیات جذب، انتشار و هزینه‌ها</summary>
    <section className={css.box} aria-label="اقدام جذب امروز">
      <h2>جذب مشتری امروز</h2>
      <small>
        {modes[info.adaptive.mode]} · <Link href="/acquisition/hub#model">تنظیم مسیر رشد</Link>
      </small>
      <strong>{action}</strong>
      {b.hasGoal && (
        <p>
          فاصله فروش پس از برآورد خرید مشتریان قبلی · {money(b.rest)}{' '}
          {b.net != null && ' · فاصله سود ' + money(b.net)}
        </p>
      )}
      {report && <small>سقف پیشنهادی هزینه تازه امروز · {money(report.daily)}</small>}
      {insight(needs) && <small>{insight(needs)}</small>}
      {pack && (
        <details open>
          <summary>پیشنهاد آماده · {pack.brief.title}</summary>
          <p>{suggestion?.text}</p>
          <p style={{ whiteSpace: 'pre-line' }}>{pack.brief.caption}</p>
          <details>
            <summary>سه قاب استوری</summary>
            {pack.brief.slides.map((s, i) => (
              <p key={i}>
                {n(i + 1)} · {s.headline} — {s.body} · {s.cta}
              </p>
            ))}
          </details>
          {host && (
            <form action={save}>
              {Object.entries({
                host: host.id,
                op: 'create',
                product: pack.p.id,
                issue: pack.kind,
                days: pack.days,
              }).map(([name, value]) => (
                <input key={name} type="hidden" name={name} value={value} />
              ))}
              <small>
                برای {host.label} · مهلت {n(pack.days)} روز · بدون هدیه یا انتشار خودکار
              </small>
              <button className="btn btn-primary">تأیید و ساخت لینک و کارت</button>
            </form>
          )}
        </details>
      )}
      {t && decision?.status === 'ready' && shop?.code && !b.covered && !b.waiting && (
        <Share
          path={'/join/' + shop.code + '?p=' + t.id}
          message={t.title}
          card={{ store: shop.name, title: t.title }}
        />
      )}
      <Link className="btn" href={href}>
        {cta}
      </Link>
      <div className={css.results}>
        <b>نتیجه مسیرهای منتشرشده {p ? 'برنامه جاری' : 'تا امروز'}</b>
        {linked.length ? (
          <p>
            {n(total)} خرید اول منتسب ·{' '}
            {net == null
              ? 'برای محاسبه مانده، هزینه‌ها را تکمیل کن.'
              : 'مانده برآوردی پس از هزینه‌ها ' + money(net)}
          </p>
        ) : (
          <p>هنوز انتشار ثبت نشده است.</p>
        )}
        <small>
          خریدهای منتسب اثر قطعی تبلیغ را ثابت نمی‌کنند. این مانده فقط هزینه‌های ثبت‌شده در مسیرها را پوشش
          می‌دهد.
        </small>
        <Link href="/acquisition/outreach">جزئیات هر محل</Link>
      </div>
    </section></details></>
  );
}
